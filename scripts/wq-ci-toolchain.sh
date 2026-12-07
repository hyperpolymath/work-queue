#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# SPDX-FileCopyrightText: 2026 Jonathan D.A. Jewell (hyperpolymath) <j.d.a.jewell@open.ac.uk>
# Toolchain for .github/workflows/work-queue.yml on a GitHub ubuntu-24.04 runner.
# Zig and Just are fetched and checked by SHA-256; TLC is built from a pinned commit by
# scripts/wq-oracle.sh itself (needs ant and git). Java is the runner image's JDK 17.
# strace is for tests/cli/regress.sh (directory fsync check).
set -euo pipefail
: "${RUNNER_TEMP:?run on a GitHub Actions runner}"
: "${GITHUB_PATH:?run on a GitHub Actions runner}"

fetch() { # url sha256 out
  curl --proto '=https' --proto-redir '=https' --tlsv1.2 --fail --silent --show-error --location "$1" --output "$3"
  echo "$2  $3" | sha256sum --check --strict
}

fetch https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz \
  3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a "$RUNNER_TEMP/zig.tar.xz"
mkdir -p "$RUNNER_TEMP/zig"
tar -xJf "$RUNNER_TEMP/zig.tar.xz" -C "$RUNNER_TEMP/zig" --strip-components=1
echo "$RUNNER_TEMP/zig" >> "$GITHUB_PATH"

fetch https://github.com/casey/just/releases/download/1.56.0/just-1.56.0-x86_64-unknown-linux-musl.tar.gz \
  fa2a8ec1015d9df5330941ade12437488fc40d33f9c9f8cd4eb70a26de11b639 "$RUNNER_TEMP/just.tar.gz"
mkdir -p "$RUNNER_TEMP/just-bin"
tar -xzf "$RUNNER_TEMP/just.tar.gz" -C "$RUNNER_TEMP/just-bin" just
echo "$RUNNER_TEMP/just-bin" >> "$GITHUB_PATH"

: "${JAVA_HOME_17_X64:?the runner image has no JDK 17}"
echo "$JAVA_HOME_17_X64/bin" >> "$GITHUB_PATH"
"$JAVA_HOME_17_X64/bin/java" -version

sudo apt-get update -qq
sudo apt-get install -y -qq --no-install-recommends strace ant >/dev/null
"$RUNNER_TEMP/zig/zig" version
"$RUNNER_TEMP/just-bin/just" --version
