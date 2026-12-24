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
[ -x "$q" ] || { echo "observe: build q first (zig build)" >&2; exit 2; }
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
  local now; now=$(events)
  if [ "$rc" = "$2" ] && [ $((now - n)) = "$3" ] && grep -qF -- "$4" "$tmp/out"; then echo "ok       $1"
  else echo "FAIL     $1: exit $rc (want $2), $((now - n)) events (want $3): $(cat "$tmp/out")"; fail=1; fi
  n=$now
}
job() { # id, session id
  sed -e "s/^id .*/id = \"$1\"/" -e "s/^owner .*/owner = \"session:$2\"/" -e "s/ram_gib = 6/ram_gib = 1/" \
    -e "s/^category.*/&\nheavy = false/" "$fx/proof-a.toml" >"$tmp/$1.toml"
}
vary() { sed "$2" "$1" >"$tmp/v.flat"; } # a snapshot with one field changed

job alive bbb44d1b80b6; job ends 1adbbbbfadc6
"$q" host amend "$fx/host.toml" >/dev/null
for j in alive ends; do run 20:00 add "$tmp/$j.toml"; run 20:00 record "$j"; done
n=$(events)

run 20:00 observe alive "$work";           want "work without a lease is refused" 3 0 "holds no lease"
run 20:00 observe ends "$ended";           want "an ended session of a job not running records nothing" 0 0 "nothing recorded"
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
run 20:12 observe ends "$ended";           want "observing it again records nothing" 0 0 "nothing recorded"
run 20:12 accept ends; n=$(events)

vary "$work" 's/^state=.*/state=Failed/;s/^unpushed=.*/unpushed=/'; run 20:13 observe alive "$tmp/v.flat"
want "a failed session checkpoints and asks for the owner (exit 4)" 4 1 "the session failed"
grep -q "does not say whether everything is pushed" "$tmp/out" || { echo "FAIL     unknown unpushed is not mentioned"; fail=1; }
run 20:13 reject alive; run 20:13 admit alive; run 20:13 start alive --worker w1; n=$(events)
run 20:28 observe alive "$work";           want "too late: the tick lapses the lease first, and the beat is refused" 3 1 "holds no lease"
[[ $(last) == *'"action":"lease_lapse"'* ]] || { echo "FAIL     the last event is not the lapse: $(last)"; fail=1; }

if [ "$fail" = 0 ]; then echo "observe.sh: all checks pass"; else echo "observe.sh: FAILED" >&2; exit 1; fi
