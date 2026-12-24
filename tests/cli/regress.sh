#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# Regression checks for the review of PR #3, one per finding, each on its own
# scratch $WQ_HOME. Usage: tests/cli/regress.sh [path/to/q]   (default zig-out/bin/q)
set -uo pipefail
cd "$(dirname "$0")/../.."
q=${1:-$PWD/zig-out/bin/q}
fx=$PWD/tests/cli/fixtures
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail=0
pass() { echo "pass  $1"; }
bad() { echo "FAIL  $1"; fail=1; }
home() { export WQ_HOME=$tmp/$1; rm -rf "$WQ_HOME"; }
run() { WQ_NOW=${NOW:-2026-11-18T09:00:00Z} "$q" "$@" >"$tmp/out" 2>&1; echo $?; }
hostfile() { # name ttl weight-a weight-b
  sed -e "s/^lease_ttl    = .*/lease_ttl    = \"$2\"/" -e "s/^proofing = 2/proofing = $3/" -e "s/^debt     = 1/debt     = $4/" \
    "$fx/host.toml" >"$tmp/$1"
}

# 1. A share below 1e-6 is written in JCS exponent form, not an abort.
home f1; hostfile h1 15m 1000000 1
[ "$(run host amend "$tmp/h1")" = 0 ] && [ "$(run add "$fx/proof-a.toml")" = 0 ] && [ "$(run board --json)" = 0 ] \
  && grep -q '"share_target":9.99999000001e-7' "$tmp/out" \
  && pass "1 share 1/1000001 is written as 9.99999000001e-7" || bad "1 tiny share ($(cat "$tmp/out" | head -2))"

# 2. A TTL that would overflow the timestamp is refused, and so is a lease
#    whose deadline would pass 9999-12-31T23:59:59Z.
home f2; hostfile h2 999999999h 2 1
rc=$(run host amend "$tmp/h2"); [ "$rc" = 2 ] && pass "2a lease_ttl 999999999h refused (exit 2)" || bad "2a huge ttl exit $rc"
hostfile h2b 15m 2 1; run host amend "$tmp/h2b" >/dev/null; run add "$fx/tidy-e.toml" >/dev/null
NOW=9999-12-31T23:50:00Z run record tidy-e >/dev/null; NOW=9999-12-31T23:50:00Z run admit tidy-e >/dev/null
rc=$(NOW=9999-12-31T23:50:00Z run start tidy-e --worker w1)
[ "$rc" = 3 ] && grep -q "9999-12-31T23:59:59Z" "$tmp/out" && pass "2b start whose lease ends after 9999 refused (exit 3)" \
  || bad "2b far deadline exit $rc: $(cat "$tmp/out")"
rc=$(NOW=9999-12-31T23:50:00Z run board --json); [ "$rc" = 0 ] && pass "2c board still prints" || bad "2c board exit $rc"

# 3. A revision write that fails part-way leaves no partial revision behind:
#    a retry succeeds. Records are capped at 1 KiB per file, so a padded
#    record cannot be written whole while the cap holds.
home f3; hostfile h3 15m 2 1; run host amend "$tmp/h3" >/dev/null
{ cat "$fx/proof-a.toml"; for i in $(seq 1 40); do echo "# padding line $i to push the record past one KiB"; done; } >"$tmp/big.toml"
rc=$( (trap '' XFSZ; ulimit -f 1; WQ_NOW=2026-11-18T09:00:00Z "$q" add "$tmp/big.toml" >/dev/null 2>&1; echo $?) )
[ ! -e "$WQ_HOME/jobs/proof-a/1.toml" ] && pass "3a write cut short at 1 KiB (exit $rc): no revision left at the final path" \
  || bad "3a a partial revision was left at the final path ($(stat -c %s "$WQ_HOME/jobs/proof-a/1.toml") bytes)"
rc=$(run add "$tmp/big.toml"); cmp -s "$WQ_HOME/jobs/proof-a/1.toml" "$tmp/big.toml" && [ "$rc" = 0 ] \
  && pass "3b retry after the failure succeeds; revision installed whole" || bad "3b retry exit $rc: $(cat "$tmp/out")"
mkdir -p "$WQ_HOME/jobs/proof-b"; cp "$fx/proof-b.toml" "$WQ_HOME/jobs/proof-b/1.toml"
rc=$(run add "$fx/proof-b.toml"); [ "$rc" = 0 ] && pass "3c identical leftover revision (append failed after install) reused" || bad "3c reuse exit $rc"
mkdir -p "$WQ_HOME/jobs/debt-c"; echo "other" >"$WQ_HOME/jobs/debt-c/1.toml"
rc=$(run add "$fx/debt-c.toml"); [ "$rc" = 1 ] && pass "3d different leftover revision refused (exit 1)" || bad "3d exit $rc"

# 4. Directory entries are made durable before the log names them: the
#    revision's directories are fsynced before events.jsonl is written.
home f4; hostfile h4 15m 2 1; run host amend "$tmp/h4" >/dev/null
if command -v strace >/dev/null; then
  WQ_NOW=2026-11-18T09:00:00Z strace -f -e trace=openat,fdatasync,fsync,pwrite64,pwritev,pwritev2 -o "$tmp/st" "$q" add "$fx/proof-a.toml" >/dev/null 2>&1
  # fd of each opened directory, then whether it was fdatasync'd before the log's pwrite
  awk '
    /openat\(.*events\.jsonl"/ { split($0, r, "= "); logfd = r[2] + 0 }
    /openat\(.*O_DIRECTORY/ { if (match($0, /"[^"]*"/)) p = substr($0, RSTART+1, RLENGTH-2); split($0, r, "= "); fd = r[2]+0; dirfd[fd] = p }
    /fdatasync\(/ { match($0, /fdatasync\([0-9]+/); fd = substr($0, RSTART+10, RLENGTH-10)+0; if (fd in dirfd) synced[dirfd[fd]] = 1 }
    /pwrite(64|v|v2)?\(/ && !logw && match($0, /\([0-9]+,/) && substr($0, RSTART+1, RLENGTH-2)+0 == logfd { logw = 1; for (d in synced) n++ }
    END { print n+0 }' "$tmp/st" >"$tmp/n"
  n=$(cat "$tmp/n")
  [ "$n" -ge 3 ] && pass "4 $n directories fsynced before the log append (jobs/proof-a, jobs, \$WQ_HOME)" \
    || bad "4 only $n directories fsynced before the log append"
else
  echo "skip  4 strace not installed: directory fsync not observed" ; fail=1
fi

# 5. An append that fails part-way leaves the log as it was.
home f5; hostfile h5 15m 2 1; run host amend "$tmp/h5" >/dev/null
log=$WQ_HOME/events.jsonl
for i in $(seq 1 200); do # pad until the next append would cross a 1 KiB boundary
  len=$(stat -c %s "$log"); gap=$(( (len / 1024 + 1) * 1024 - len ))
  [ "$gap" -gt 5 ] && [ "$gap" -lt 40 ] && break
  run host hold >/dev/null; run host release >/dev/null
done
before=$(sha256sum <"$log"); len=$(stat -c %s "$log")
rc=$( (trap '' XFSZ; ulimit -f $(( len / 1024 + 1 )); WQ_NOW=2026-11-18T09:00:00Z "$q" host hold >/dev/null 2>"$tmp/err"; echo $?) )
after=$(sha256sum <"$log")
[ "$rc" = 1 ] && [ "$before" = "$after" ] && [ "$(run host hold)" = 0 ] \
  && pass "5 failed append cut back; log unchanged and usable (gap was $gap bytes)" \
  || bad "5 partial append: exit $rc, unchanged=$([ "$before" = "$after" ] && echo yes || echo no), $(cat "$tmp/err")"

# 6. A usage error changes nothing, even when a lease has expired.
home f6; hostfile h6 15m 2 1; run host amend "$tmp/h6" >/dev/null; run add "$fx/tidy-e.toml" >/dev/null
run record tidy-e >/dev/null; run admit tidy-e >/dev/null; run start tidy-e --worker w1 >/dev/null
before=$(sha256sum <"$WQ_HOME/events.jsonl")
r1=$(NOW=2026-11-18T10:00:00Z run tick extra); r2=$(NOW=2026-11-18T10:00:00Z run frobnicate)
r3=$(NOW=2026-11-18T10:00:00Z run add /nonexistent.toml)
after=$(sha256sum <"$WQ_HOME/events.jsonl")
[ "$r1$r2$r3" = 222 ] && [ "$before" = "$after" ] && pass "6 usage errors exit 2 and append nothing" \
  || bad "6 exits $r1 $r2 $r3, unchanged=$([ "$before" = "$after" ] && echo yes || echo no)"


# 7. Output redirected to a file that other commands also write to is added
#    after what is there, not written over it (stdout and stderr).
home f7; run host amend "$fx/host.toml" >/dev/null
( echo first; WQ_NOW=2026-11-18T09:00:00Z "$q" board; WQ_NOW=2026-11-18T09:00:00Z "$q" gate nosuch; echo last ) >"$tmp/shared" 2>&1
[[ $(sed -n 1p "$tmp/shared") = first && $(sed -n '$p' "$tmp/shared") = last ]] && grep -q '^host rev 1' "$tmp/shared" && grep -q '^q: refused: no such job' "$tmp/shared" \
  && pass "7 output to a shared file keeps every line" || bad "7 shared output file: $(tr '\n' '|' <"$tmp/shared")"
[ "$fail" = 0 ] && echo "regress: all checks pass" || { echo "regress: FAILED" >&2; exit 1; }
