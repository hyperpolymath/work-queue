#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# `q observe`: session snapshots in thread-steward-flat/1 against a real store.
# fixtures/sessions/*.flat are the output of thread-steward's own adapter
# (scripts/adapters/claude-code/session-to-flat.sh at 12f9e27, NOW=1797364800)
# on its two committed fixtures, so this also pins the format q reads.
# Usage: tests/cli/observe.sh [path/to/q]   (default zig-out/bin/q)
set -euo pipefail
cd "$(dirname "$0")/../.."
q=${1:-$PWD/zig-out/bin/q}
[[ -x $q ]] || { echo "observe: build q first (zig build)" >&2; exit 2; }
fx=$PWD/tests/cli/fixtures
work=$fx/sessions/working.flat ended=$fx/sessions/completed.flat
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export WQ_HOME=$tmp/home
fail=0
# run <HH:MM> args...: q at that time on 2026-12-15; output in $tmp/out, exit code in $rc
run() { local at=$1; shift; rc=0; WQ_NOW=2026-12-15T$at:00Z "$q" "$@" >"$tmp/out" 2>&1 || rc=$?; }
events() { grep -c '' "$WQ_HOME/events.jsonl"; }
last() { tail -n 1 "$WQ_HOME/events.jsonl"; }
# want <name> <exit> <events appended> <text in the output>
want() {
  local name=$1 code=$2 added=$3 text=$4 now; now=$(events)
  if [[ $rc = "$code" && $((now - n)) = "$added" ]] && grep -qF -- "$text" "$tmp/out"; then echo "ok       $name"
  else echo "FAIL     $name: exit $rc (want $code), $((now - n)) events (want $added): $(cat "$tmp/out")"; fail=1; fi
  n=$now
}
job() { # id, session id
  local id=$1 sid=$2
  sed -e "s/^id .*/id = \"$id\"/" -e "s/^owner .*/owner = \"session:$sid\"/" -e "s/ram_gib = 6/ram_gib = 1/" \
    -e "s/^category.*/&\nheavy = false/" "$fx/proof-a.toml" >"$tmp/$id.toml"
}
vary() { local file=$1 edit=$2; sed "$edit" "$file" >"$tmp/v.flat"; } # a snapshot with one field changed

job alive bbb44d1b80b6; job ends 1adbbbbfadc6
"$q" host amend "$fx/host.toml" >/dev/null
for j in alive ends; do run 20:00 add "$tmp/$j.toml"; run 20:00 record "$j"; done
n=$(events)

run 20:00 observe alive "$work";           want "work without a lease is refused" 3 0 "holds no lease"
run 20:00 observe ends "$ended";           want "an ended session of a job not running records nothing" 0 0 "no beat, no checkpoint"
for j in alive ends; do run 20:00 admit "$j"; done
run 20:00 start alive --worker w1; run 20:00 start ends --worker w2; n=$(events)

run 20:10 observe alive "$work";           want "working beats" 0 1 "beat alive"
[[ $(last) == *'"action":"beat"'*'"job":"alive"'* ]] || { echo "FAIL     the log's last event is not the beat: $(last)"; fail=1; }
run 20:11 board --json
if jq -e '.jobs[] | select(.id == "alive") | .lease.expires_at == "2026-12-15T20:25:00Z"' "$tmp/out" >/dev/null
then echo "ok       the lease runs to the beat plus the TTL"; else echo "FAIL     lease not extended"; fail=1; fi
rc=0; WQ_NOW=2026-12-15T20:12:00Z "$q" observe alive - <"$work" >"$tmp/out" 2>&1 || rc=$?
want "a snapshot on stdin (file)" 0 1 "beat alive"
rc=0; cat "$work" | WQ_NOW=2026-12-15T20:12:00Z "$q" observe alive - >"$tmp/out" 2>&1 || rc=$?
want "a snapshot on stdin (pipe)" 0 1 "beat alive"

run 20:12 observe alive "$ended";          want "another session's snapshot is refused" 3 0 "owned by session:bbb44d1b80b6"
run 20:12 observe nosuch "$work";          want "no such job" 3 0 "no such job"
vary "$work" 's/^state=.*/state=Idle/';    run 20:12 observe alive "$tmp/v.flat"; want "idle does not beat" 0 0 "not extended"
vary "$work" 's/^state=.*/state=ReviewReady/'; run 20:12 observe alive "$tmp/v.flat"; want "ready for review is left to the owner" 0 0 "q checkpoint it if you agree"
vary "$work" 's/^idle_minutes=.*/idle_minutes=15/'; run 20:12 observe alive "$tmp/v.flat"; want "silent for a whole TTL does not beat" 3 0 "older than the lease TTL"
vary "$work" 's/^idle_minutes=.*/idle_minutes=/';   run 20:12 observe alive "$tmp/v.flat"; want "unknown last activity does not beat" 3 0 "does not say when"
vary "$work" 's/^state=.*/state=Napping/'; run 20:12 observe alive "$tmp/v.flat"; want "an unknown state is a usage error" 2 0 "unknown state"
vary "$work" 's/^format=.*/format=x/';     run 20:12 observe alive "$tmp/v.flat"; want "an unknown format is a usage error" 2 0 "thread-steward-flat/1"
run 20:12 observe alive "$tmp/absent";     want "an unreadable file is a usage error" 2 0 "cannot read"
run 20:12 observe alive;                   want "a missing argument is a usage error" 2 0 "observe <id>"

vary "$ended" 's/^unpushed=.*/unpushed=true/'; run 20:12 observe ends "$tmp/v.flat"; want "unpushed work is not checkpointed" 3 0 "push it before"
run 20:12 observe ends "$ended";           want "an ended session checkpoints" 0 1 "checkpoint ends"
run 20:12 observe ends "$ended";           want "observing it again records nothing" 0 0 "no beat, no checkpoint"
run 20:12 accept ends; n=$(events)

vary "$work" 's/^state=.*/state=Failed/;s/^unpushed=.*/unpushed=/'; run 20:13 observe alive "$tmp/v.flat"
want "a failed session checkpoints and asks for the owner (exit 4)" 4 1 "the session failed"
grep -q "does not say whether everything is pushed" "$tmp/out" || { echo "FAIL     unknown unpushed is not mentioned"; fail=1; }
run 20:13 reject alive; run 20:13 admit alive; run 20:13 start alive --worker w1; n=$(events)
run 20:28 observe alive "$work";           want "too late: the tick lapses the lease first, and the beat is refused" 3 1 "holds no lease"
[[ $(last) == *'"action":"lease_lapse"'* ]] || { echo "FAIL     the last event is not the lapse: $(last)"; fail=1; }
run 20:29 release alive; run 20:29 admit alive; run 20:29 start alive --worker w1; n=$(events)
vary "$work" 's/^state=.*/state=Failed/;s/^unpushed=.*/unpushed=true/'; run 20:30 observe alive "$tmp/v.flat"
want "a failed session with unpushed work is not checkpointed" 3 0 "push it before"

# After the lease ended (20:44): a bad snapshot must not even lapse it, and a
# late round must still report a failure and unpushed work.
vary "$work" 's/^format=.*/format=x/';     run 20:50 observe alive "$tmp/v.flat"; want "a bad snapshot changes nothing, not even an expired lease" 2 0 "thread-steward-flat/1"
vary "$work" 's/^state=.*/state=Failed/';  run 20:50 observe alive "$tmp/v.flat"; want "a failure seen after the lease lapsed exits 4" 4 1 "the session failed"
vary "$ended" "s/^id=.*/id=bbb44d1b80b6/;s/^unpushed=.*/unpushed=true/"; run 20:50 observe alive "$tmp/v.flat"; want "unpushed work is still reported after a lapse" 3 0 "push it before"

# A second store: another TTL than the first, and an owner that is not a session.
export WQ_HOME=$tmp/home2
sed 's/^lease_ttl .*/lease_ttl = "45m"/' "$fx/host.toml" >"$tmp/host2.toml"
run 20:00 host amend "$tmp/host2.toml"
job alive bbb44d1b80b6; job other bbb44d1b80b6
sed -i 's/^owner .*/owner = "chat:xyzbbb44d1b80b6"/' "$tmp/other.toml"
w=1; for j in alive other; do run 20:00 add "$tmp/$j.toml"; run 20:00 record "$j"; run 20:00 admit "$j"; run 20:00 start "$j" --worker "w$w"; w=2; done
n=$(events)
vary "$work" 's/^idle_minutes=.*/idle_minutes=44/'; run 20:10 observe alive "$tmp/v.flat"; want "the host's own TTL is the limit: 44 of 45 minutes beats" 0 1 "beat alive"
vary "$work" 's/^idle_minutes=.*/idle_minutes=45/'; run 20:10 observe alive "$tmp/v.flat"; want "45 of 45 minutes does not" 3 0 "older than the lease TTL"
run 20:10 observe other "$work";           want "an owner that is not a session is refused" 3 0 "owned by chat:xyzbbb44d1b80b6"
# Every way a half-written snapshot can end, up to the last line, is refused.
sed 's/^idle_minutes=.*/idle_minutes=600/' "$work" >"$tmp/whole.flat"
size=$(($(wc -c <"$tmp/whole.flat") - 1)); accepted=0 # all but the final "=" and newline
for ((c = 0; c < size; c++)); do
  head -c "$c" "$tmp/whole.flat" >"$tmp/cut.flat"; run 20:10 observe alive "$tmp/cut.flat"; [[ $rc = 2 ]] || accepted=$((accepted + 1))
done
echo "$size cuts, $accepted accepted" >"$tmp/out"; rc=0; want "a snapshot cut short anywhere is a usage error" 0 0 "$size cuts, 0 accepted"


if [[ $fail = 0 ]]; then echo "observe.sh: all checks pass"; else echo "observe.sh: FAILED" >&2; exit 1; fi
