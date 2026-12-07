#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# Model-check the work-queue spec and rebuild the conformance oracles.
#   1. TLC on Safety, SafetyWithFix, LiveWithFix, SharesSafety, SharesLive
#      (all must pass)
#   2. TLC on LiveAsDrafted (must FAIL: it is the recorded counterexample)
#   3. Dump the three safety state graphs and convert them with oracle.awk
# Output: .oracle/oracle-{drafted,fix,shares}.txt (gitignored).
set -euo pipefail
cd "$(dirname "$0")/.."
spec=verification/proofs/tlaplus/workqueue
root=$PWD
out=$root/.oracle
jar=$out/tla2tools.jar
# TLC from upstream tlaplus/tlaplus commit bc1b506 (built 2026-11-15), mirrored
# unmodified on this repository's toolchain release: upstream only publishes it
# under the rolling v1.8.0 tag, which is rebuilt, so no pin on that URL holds.
# WQ_TLA2TOOLS=<path> uses a local copy instead; it must match the same SHA-256.
url=https://github.com/hyperpolymath/work-queue/releases/download/toolchain-tla2tools-bc1b506/tla2tools.jar
sha=7e53aa636dac8a3cb0533f343115c0548e03fc0ce5edc7739becf58d3d0fb84f
mkdir -p "$out"
if [ -n "${WQ_TLA2TOOLS:-}" ]; then cp "$WQ_TLA2TOOLS" "$jar"
elif [ ! -f "$jar" ]; then curl -fsSL -o "$jar" "$url"; fi
echo "$sha  $jar" | sha256sum -c --quiet || { echo "tla2tools.jar checksum mismatch" >&2; exit 1; }
meta=$(mktemp -d); trap 'rm -rf "$meta"' EXIT
tlc() { java -XX:+UseParallelGC -jar "$jar" -workers auto -deadlock -noGenerateSpecTE -metadir "$meta/$1" -config "$1.cfg" "${@:2}" MC.tla; }

cd "$spec"
for c in Safety SafetyWithFix LiveWithFix SharesSafety SharesLive; do
  tlc "$c" > "$meta/$c.log" 2>&1 || { tail -40 "$meta/$c.log"; echo "TLC FAILED: $c" >&2; exit 1; }
  echo "pass  $c: $(grep -E '^[0-9]+ states generated' "$meta/$c.log" | tail -1)"
done
if tlc LiveAsDrafted > "$meta/lad.log" 2>&1; then
  echo "LiveAsDrafted unexpectedly passed: the recorded counterexample is gone" >&2; exit 1
fi
# TLC names the properties its one reported lasso violates. The finding is the
# endless reject loop, which always breaks Terminates; NoStarvation may or may
# not be named, depending on which lasso TLC reports.
grep -qE 'Temporal propert(y|ies) (.* )?Terminates( .*)? (was|were) violated' "$meta/lad.log" \
  || { tail -40 "$meta/lad.log"; echo "LiveAsDrafted failed for an unexpected reason" >&2; exit 1; }
echo "fail  LiveAsDrafted (expected): $(grep -E 'Temporal propert(y|ies) .* violated' "$meta/lad.log")"

tlc Safety -dump dot,actionlabels "$meta/drafted.dot" > /dev/null 2>&1
tlc SafetyWithFix -dump dot,actionlabels "$meta/fix.dot" > /dev/null 2>&1
awk -f oracle.awk "$meta/drafted.dot" > "$out/oracle-drafted.txt"
awk -f oracle.awk "$meta/fix.dot" > "$out/oracle-fix.txt"
tlc SharesSafety -dump dot,actionlabels "$meta/shares.dot" > /dev/null 2>&1
awk -v NJ=4 -f oracle.awk "$meta/shares.dot" > "$out/oracle-shares.txt"

# The oracles must be the reviewed graphs. TLC's parallel workers number states
# in no fixed order, so compare digests of the id-free form (canon.awk), not
# bytes. A new TLC build passes only if it yields the same three graphs; a spec
# change updates oracle.sha256 with WQ_ORACLE_UPDATE=1, and the diff shows it.
digests=$root/$spec/oracle.sha256
actual=$(for x in drafted fix shares; do
  d=$(awk -f canon.awk "$out/oracle-$x.txt" | LC_ALL=C sort | sha256sum | cut -d' ' -f1)
  echo "$d  oracle-$x"
done)
if [ "${WQ_ORACLE_UPDATE:-0}" = 1 ]; then
  printf '%s\n' "$actual" > "$digests"; echo "wrote $digests"
elif [ "$actual" != "$(cat "$digests")" ]; then
  echo "oracle graphs differ from $digests:" >&2
  diff <(cat "$digests") <(printf '%s\n' "$actual") >&2 || true
  exit 1
else
  echo "pass  oracle graphs match $spec/oracle.sha256"
fi
