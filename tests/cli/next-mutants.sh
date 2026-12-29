#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# Mutation check for `q next`: break one rule or guard at a time and require the
# tests to FAIL. Same rule as tests/conformance/mutants.sh: the unmodified
# source must pass first, and a mutant that does not compile is INVALID
# (exit 2), never a kill. Works on a copy; the tree is not touched.
#   unit   src/core/balance.zig against its own tests
#   read   src/cli/lanes.zig against its own tests
#   shell  src/cli/main.zig, built, against tests/cli/next.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
cp -r src tests build.zig "$w/"; cd "$w"
cp -r src orig
pass_re='All [0-9]+ tests passed'
unit() { timeout 300 zig test src/core/balance.zig 2>&1 || true; }
read_() { timeout 120 zig test --dep balance -Mroot=src/cli/lanes.zig -Mbalance=src/core/balance.zig 2>&1 || true; }
shell() { timeout 300 zig build 2>&1 && ./tests/cli/next.sh 2>&1 || true; }
grep -qE "$pass_re" <<<"$(unit)" || { echo "baseline: balance.zig does not pass its tests" >&2; exit 2; }
grep -qE "$pass_re" <<<"$(read_)" || { echo "baseline: lanes.zig does not pass its tests" >&2; exit 2; }
grep -q 'next.sh: all checks pass' <<<"$(shell)" || { echo "baseline: next.sh does not pass" >&2; exit 2; }
echo "baseline     unmodified source passes"
mutants=( # kind|name|file|perl expression
  "unit|a zero share is started|core/balance.zig|s/l\.has_work and l\.share > 0/l.has_work/"
  "unit|a lane with no work is started|core/balance.zig|s/l\.has_work and l\.share > 0/l.share > 0/"
  "unit|share is ignored|core/balance.zig|s/if \(x != y\) return x < y;/if (x != y and a.spent != b.spent) return a.spent < b.spent;/"
  "unit|the most over share goes first|core/balance.zig|s/return x < y;/return x > y;/"
  "unit|ratios are compared after rounding|core/balance.zig|s/if \(x != y\) return x < y;/if (\@as(f64, \@floatCast(x)) != \@as(f64, \@floatCast(y))) return x < y;/"
  "unit|a tie ignores order|core/balance.zig|s/if \(a\.order != b\.order\) return a\.order < b\.order;//"
  "unit|a tie goes by listing|core/balance.zig|s/return std\.mem\.lessThan\(u8, a\.id, b\.id\);/return false;/"
  "read|an extra key is accepted|cli/lanes.zig|s/if \(o\.count\(\) != 5\)/if (o.count() < 5)/"
  "read|an empty id is accepted|cli/lanes.zig|s/if \(id\.len == 0\)/if (false)/"
  "read|a control character is accepted|cli/lanes.zig|s/if \(ch < 0x20 or ch == 0x7f\)/if (ch == 0x7f)/"
  "read|a repeated id is accepted|cli/lanes.zig|s/if \(std\.mem\.eql\(u8, p\.id, id\)\)/if (p.id.len == 0)/"
  "read|a negative share is accepted|cli/lanes.zig|s/if \(l\.share < 0\)/if (false)/"
  "read|a negative spent is accepted|cli/lanes.zig|s/if \(l\.spent < 0\)/if (false)/"
  "read|an infinite number is accepted|cli/lanes.zig|s/if \(!std\.math\.isFinite\(f\)\)/if (false)/"
  "shell|--idle does nothing|cli/main.zig|s/l\.has_work = false;/l.has_work = true;/"
  "shell|an unknown idle id is ignored|cli/main.zig|s/\} else return c\.usage\(\"--idle \{s\}: no such lane\", \.\{rest\[k \+ 1\]\}\);/}/"
  "shell|any option means idle|cli/main.zig|s/if \(!std\.mem\.eql\(u8, rest\[k\], \"--idle\"\)\) return c\.usage\(shape, \.\{\}\);//"
  "shell|nothing to start exits 0|cli/main.zig|s/orelse return c\.refuse\(\"no lane to start[^;]*;/orelse return;/"
)
killed=0 survived=0 invalid=0
for m in "${mutants[@]}"; do
  IFS='|' read -r kind name file _ <<<"$m"
  expr=${m#"$kind|$name|$file|"}
  rm -rf src; cp -r orig src; perl -0pi -e "$expr" "src/$file"
  if cmp -s "src/$file" "orig/$file"; then echo "INVALID      $name (the edit did not apply)"; invalid=$((invalid + 1)); continue; fi
  fn=$kind; [[ $kind = read ]] && fn=read_
  out=$($fn)
  if grep -qE "$pass_re|next.sh: all checks pass" <<<"$out"; then echo "SURVIVED     $name"; survived=$((survived + 1))
  elif grep -qE '^[^ ]+\.zig:[0-9]+:[0-9]+: error:' <<<"$out"; then echo "INVALID      $name (does not compile)"; invalid=$((invalid + 1))
  elif grep -qE 'failed|panic|next.sh: FAILED' <<<"$out"; then echo "killed       $name"; killed=$((killed + 1))
  else echo "INVALID      $name (no clear result)"; invalid=$((invalid + 1)); fi
done
echo "next mutants: ${#mutants[@]}, killed: $killed, survived: $survived, invalid: $invalid"
[[ $survived = 0 && $invalid = 0 ]]
