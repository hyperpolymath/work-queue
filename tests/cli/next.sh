#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# `q next`: the lane to start next, through the real binary.
# Usage: tests/cli/next.sh [path/to/q]   (default zig-out/bin/q; needs jq)
set -euo pipefail
cd "$(dirname "$0")/../.."
q=${1:-$PWD/zig-out/bin/q}
[[ -x $q ]] || { echo "next: build q first (zig build)" >&2; exit 2; }
command -v jq >/dev/null || { echo "next: jq is required" >&2; exit 2; }
lanes=$PWD/tests/cli/fixtures/lanes.json
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
export WQ_HOME=$tmp/home
fail=0
# want <name> <exit> <stdout> <text in stderr> args...
want() {
  local name=$1 code=$2 out=$3 err=$4 rc=0; shift 4
  "$q" next "$@" >"$tmp/out" 2>"$tmp/err" || rc=$?
  # No text wanted means nothing at all on stderr.
  local said=1
  if [[ -n $err ]]; then grep -qF -- "$err" "$tmp/err" || said=0; else [[ ! -s $tmp/err ]] || said=0; fi
  if [[ $rc = "$code" && $(cat "$tmp/out") = "$out" && $said = 1 ]]; then echo "ok       $name"
  else echo "FAIL     $name: exit $rc (want $code), out '$(cat "$tmp/out")' (want '$out'), err: $(cat "$tmp/err")"; fail=1; fi
}
with() { local edit=$1; jq -c "$edit" "$lanes" >"$tmp/v.json"; }

want "the lane furthest below its share" 0 finishing "" "$lanes"
want "a lane with no work is passed over" 0 proofs "" "$lanes" --idle finishing
want "two lanes with no work" 0 upkeep "" "$lanes" --idle finishing --idle proofs
want "only a zero share has work" 3 "" "no lane to start" "$lanes" --idle finishing --idle proofs --idle upkeep
with 'map(.spent = 0)';                            want "nothing used yet: the first by order" 0 proofs "" "$tmp/v.json"
with 'map(.spent = .share)';                       want "a tie goes by order" 0 proofs "" "$tmp/v.json"
with 'map(if .id == "upkeep" then .share = 60 else . end)'; want "a share raised mid-week" 0 upkeep "" "$tmp/v.json"
with 'map(if .id == "finishing" then .share = 0 else . end)'; want "a share lowered to zero mid-week" 0 proofs "" "$tmp/v.json"
with '[]';                                         want "no lanes" 3 "" "no lane to start" "$tmp/v.json"
want "an idle id that names no lane" 2 "" "no such lane" "$lanes" --idle finshing
want "--idle without an id" 2 "" "next <lanes.json" "$lanes" --idle
want "an unknown option" 2 "" "next <lanes.json" "$lanes" --busy proofs
want "no file named" 2 "" "next <lanes.json"
want "a file that is not there" 2 "" "cannot read" "$tmp/absent.json"
with 'map(del(.spent))';                           want "a lane without spent" 2 "" "exactly id, name" "$tmp/v.json"

rc=0; out=$("$q" next - <"$lanes") || rc=$?
if [[ $rc = 0 && $out = finishing ]]; then echo "ok       reads stdin"; else echo "FAIL     stdin: exit $rc, '$out'"; fail=1; fi
[[ ! -e $WQ_HOME ]] && echo "ok       no store is made" || { echo "FAIL     next touched \$WQ_HOME"; fail=1; }

# A week: take the answer, add one unit to that lane, repeat.
with 'map(.spent = 0)'; cp "$tmp/v.json" "$tmp/week.json"
for _ in $(seq 100); do
  id=$("$q" next "$tmp/week.json")
  jq -c --arg id "$id" 'map(if .id == $id then .spent += 1 else . end)' "$tmp/week.json" >"$tmp/w2" && mv "$tmp/w2" "$tmp/week.json"
done
got=$(jq -c 'map(.spent)' "$tmp/week.json")
if [[ $got = '[50,30,20,0]' ]]; then echo "ok       100 starts follow the shares 50/30/20/0"; else echo "FAIL     100 starts gave $got"; fail=1; fi

[[ $fail = 0 ]] && echo "next.sh: all checks pass" || { echo "next.sh: FAILED"; exit 1; }
