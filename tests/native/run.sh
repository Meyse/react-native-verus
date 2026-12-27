#!/bin/sh
# Valu: native iOS tests. No Xcode project, no simulator: swiftc builds them for this Mac and runs
# them. Exit code 0 when every test passes.
# 1. The pure wallet-start rules (ios/VerusStartRules.swift).
# 2. The order and answers of rescan, stop and delete (the real ios/VerusLightClient.swift with the
#    stand-ins of tests/native/bridge). IOS_DIR can point at another version of the ios folder.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
ios=${IOS_DIR:-"$here/../../ios"}
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

swiftc -O "$ios/VerusStartRules.swift" "$here/main.swift" -o "$out/verus-start-rules-tests" &
rules_build=$!
(
  for module in React MnemonicSwift; do
    swiftc -parse-as-library -emit-library -static -emit-module -module-name "$module" \
      -emit-module-path "$out/$module.swiftmodule" "$here/bridge/modules/$module.swift" -o "$out/lib$module.a" || exit 1
  done
  swiftc -suppress-warnings -I "$out" -L "$out" -lReact -lMnemonicSwift -lsqlite3 \
    "$ios/VerusLightClient.swift" "$ios/VerusBirthday.swift" "$ios/VerusStartRules.swift" \
    "$here/bridge/FakeSDK.swift" "$here/bridge/main.swift" -o "$out/verus-bridge-tests"
) &
bridge_build=$!
wait "$rules_build"
wait "$bridge_build"

status=0
"$out/verus-start-rules-tests" || status=1
mkdir "$out/home"
CFFIXED_USER_HOME="$out/home" "$out/verus-bridge-tests" 2>"$out/log" || { status=1; tail -20 "$out/log"; }
exit $status
