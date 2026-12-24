#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# Mutation check for `q observe`: break one guard at a time and require the
# tests to FAIL. Same rule as tests/conformance/mutants.sh: the unmodified
# source must pass first, and a mutant that does not compile is INVALID
# (exit 2), never a kill. Works on a copy; the tree is not touched.
#   unit   src/cli/observe.zig against its own tests
#   shell  src/cli/main.zig, built, against tests/cli/observe.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
cp -r src tests build.zig "$w/"; cd "$w"
cp -r src orig
pass_re='All [0-9]+ tests passed'
unit() { timeout 120 zig test --dep queue -Mroot=src/cli/observe.zig -Mqueue=src/core/queue.zig 2>&1 || true; }
shell() { timeout 300 zig build 2>&1 && ./tests/cli/observe.sh 2>&1 || true; }
grep -qE "$pass_re" <<<"$(unit)" || { echo "baseline: observe.zig does not pass its tests" >&2; exit 2; }
grep -q 'observe.sh: all checks pass' <<<"$(shell)" || { echo "baseline: observe.sh does not pass" >&2; exit 2; }
echo "baseline     unmodified source passes"
mutants=( # kind|name|file|perl expression
  "unit|an unknown format is accepted|observe.zig|s/if \(!std.mem.eql\(u8, f.get\(&got, \"format\"\), format_line\)\)/if (false)/"
  "unit|a repeated key is accepted|observe.zig|s/if \(got\[i\] != null\) return/if (false) return/"
  "unit|an empty id is accepted|observe.zig|s/if \(id.len == 0\)/if (false)/"
  "unit|a sign or separator in a number is accepted|observe.zig|s/if \(!std.ascii.isDigit\(c\)\) return null;/if (c == 0) return null;/"
  "unit|unknown idle time reads as 0|observe.zig|s/if \(idle.len == 0\) null else/if (idle.len == 0) 0 else/"
  "unit|unknown unpushed reads as false|observe.zig|s/if \(unp.len == 0\) null else/if (unp.len == 0) false else/"
  "unit|a stale session beats|observe.zig|s/idle\) \* 60 >= lease_ttl_s/idle) * 60 > lease_ttl_s/"
  "unit|unpushed work is checkpointed|observe.zig|s/if \(ended and o.unpushed == true\)/if (ended and o.unpushed == true and st == .dropped)/"
  "unit|work without a lease is not reported|observe.zig|s/(\.Working, \.Blocked => )\.\{ \.refuse = [^}]*\}/\$1.{ .nothing = \"\" }/"
  "unit|an idle session beats|observe.zig|s/\.Idle => return \.\{ \.nothing = [^}]*\}/.Idle => return .beat/"
  "unit|a session ready for review is checkpointed|observe.zig|s/\.ReviewReady => return \.\{ \.nothing = [^}]*\}/.ReviewReady => return .checkpoint/"
  "unit|a failed session is ignored|observe.zig|s/\.Completed, \.Failed => return \.checkpoint,/.Failed => return .{ .nothing = \"\" },\n        .Completed => return .checkpoint,/"
  "unit|a snapshot cut short is accepted|observe.zig|s/if \(got\[keys.len - 1\] == null\)/if (false)/"
  "unit|a missing idle_minutes or unpushed line is accepted|observe.zig|s/if \(got\[keys.len - 2\] == null or got\[keys.len - 3\] == null\)/if (false)/"
  "unit|a failure is not reported once the job stopped running|observe.zig|s/\.Failed => \.\{ \.attention = [^}]*\}/.Failed => .{ .nothing = \"\" }/"
  "shell|the owner need not be a session|main.zig|s/!std.mem.startsWith\(u8, r.owner, prefix\) or/r.owner.len < prefix.len or/"
  "shell|the TTL is not the host's|main.zig|s/s\.l\.host\.\?\.ttl, o\)/900, o)/"
  "shell|the store opens before the snapshot is read|main.zig|s/(fn observeJob.*?const id = rest\[0\];\n)(.*?)(    var s = try open\(c, true\);\n    defer close\(c, &s\);\n    try tick\(c, &s\);\n)/\$1\$3\$2/s"
  "shell|any session may drive the job|main.zig|s/if \(!std.mem.startsWith\(u8, r.owner, prefix\).*\n/if (prefix.len == 0)\n/"
  "shell|a failed session exits 0|main.zig|s/if \(o.state == .Failed\)/if (false)/"
  "shell|the lease is not lapsed first|main.zig|s/(fn observeJob.*?)    try tick\(c, &s\);\n/\$1/s"
)
killed=0 survived=0 invalid=0
for m in "${mutants[@]}"; do
  IFS='|' read -r kind name file _ <<<"$m"
  expr=${m#"$kind|$name|$file|"}
  rm -rf src; cp -r orig src; perl -0pi -e "$expr" "src/cli/$file"
  if cmp -s "src/cli/$file" "orig/cli/$file"; then echo "INVALID      $name (the edit did not apply)"; invalid=$((invalid + 1)); continue; fi
  out=$($kind)
  if grep -qE "$pass_re|observe.sh: all checks pass" <<<"$out"; then echo "SURVIVED     $name"; survived=$((survived + 1))
  elif grep -qE '^[^ ]+\.zig:[0-9]+:[0-9]+: error:' <<<"$out"; then echo "INVALID      $name (does not compile)"; invalid=$((invalid + 1))
  elif grep -qE 'failed|panic|observe.sh: FAILED' <<<"$out"; then echo "killed       $name"; killed=$((killed + 1))
  else echo "INVALID      $name (no clear result)"; invalid=$((invalid + 1)); fi
done
echo "observe mutants: ${#mutants[@]}, killed: $killed, survived: $survived, invalid: $invalid"
[[ $survived = 0 && $invalid = 0 ]]
