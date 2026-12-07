# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# Canonical form of an oracle (format v1, see README.adoc): every state id is
# replaced by the state's contents, so two oracles are equal here exactly when
# they describe the same graph, whatever ids TLC's workers happened to assign.
# Pipe the output through `LC_ALL=C sort` before hashing.
$1 == "S" { id = $2; $1 = ""; $2 = ""; sub(/^  /, ""); st[id] = $0; next }
$1 == "I" { init[$2] = 1; next }
$1 == "E" { e[++n] = $0; next }
END {
  for (i in init) print "I [" st[i] "]"
  for (k = 1; k <= n; k++) {
    m = split(e[k], f, " ")
    if (!(f[2] in st) || !(f[3] in st)) { print "canon.awk: edge to an undeclared state: " e[k] > "/dev/stderr"; bad = 1 }
    line = "E [" st[f[2]] "] [" st[f[3]] "]"
    for (j = 4; j <= m; j++) line = line " " f[j]
    print line
  }
  for (id in st) print "S [" st[id] "]"
  if (bad) exit 1
}
