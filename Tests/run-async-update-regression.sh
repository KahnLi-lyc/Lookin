#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
app="${1:?Pass the path to a Debug build of Lookin.app}"
app="$(cd "$app" && pwd)"
frameworks="$app/Contents/Frameworks"
output="$(mktemp -d)"
trap 'rm -rf "$output"' EXIT

# 链接 Debug app 的共享代码，测试真实 Objective-C 实现，不需连接一台设备。
includes=()
while IFS= read -r directory; do
    includes+=(-I "$directory")
done < <(find LookinClient Pods/LookinShared/Src/Main/Shared -type d)

# CocoaPods 的公共头文件通过模块目录访问。
includes+=(-I Pods/ReactiveObjC/ReactiveObjC -I Pods/ReactiveObjC -I Pods/Headers/Public -I Pods/Headers/Public/ReactiveObjC)
xcrun clang -fobjc-arc -fblocks -DSHOULD_COMPILE_LOOKIN_SERVER=1 \
    -framework Cocoa -F "$frameworks" -framework ReactiveObjC -framework LookinShared \
    "${includes[@]}" -Wl,-rpath,"$frameworks" -Wl,-rpath,"$app/Contents/MacOS" \
    "$app/Contents/MacOS/Lookin.debug.dylib" Tests/AsyncUpdateRegressionTests.m \
    -o "$output/async-update-tests"
"$output/async-update-tests"
