#!/bin/sh
# Valu: tests of the pure wallet-start rules (ios/VerusStartRules.swift). No Xcode project, no
# simulator: swiftc builds them for this Mac and runs them. Exit code 0 when every test passes.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
swiftc -O "$here/../../ios/VerusStartRules.swift" "$here/main.swift" -o "$out/verus-start-rules-tests"
"$out/verus-start-rules-tests"
