#!/bin/zsh
# Verify a moved app without starting the UI, HDC or a phone session.
set -euo pipefail
app="${1:?请传入待检查的 鸿映.app 路径}"
app="${app:A}"
cd "${0:A:h:h}"
source ./scripts/env.sh
select_jdk
cmp config/Info.plist "$app/Contents/Info.plist"
codesign --verify --deep --strict "$app"
python3 -B tests/audit.py app "$app"
res="$app/Contents/Resources"
runtime="$res/runtime"
(cd "$runtime" && shasum -a 256 -c "$root/config/deps.sha256")
[[ -x "$app/Contents/MacOS/HongYing" && -x "$app/Contents/MacOS/MirrorCore" && -x "$runtime/hdc" && -f "$runtime/libusb_shared.dylib" ]]
for binary in "$app/Contents/MacOS"/{HongYing,MirrorCore} "$runtime"/{hdc,libusb_shared.dylib,jre/bin/java,jre/lib/server/libjvm.dylib}; do
    lipo "$binary" -verify_arch arm64
done
codesign --verify --strict "$runtime/hdc"
codesign --verify --strict "$runtime/libusb_shared.dylib"
mkdir -p .build
tmp=$(mktemp -d "$PWD/.build/smoke-XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
"$jdk/bin/javac" -proc:none --release 17 -d "$tmp" tests/smoke/Check.java
"$runtime/jre/bin/java" -XX:-UsePerfData -Xverify:all -cp "$tmp:$res/classes:$runtime/hosScrcpy-1.0.18-beta.jar" Check
