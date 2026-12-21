#!/bin/zsh
# Local arm64 bundle. Verify staged inputs before invoking a compiler.
set -euo pipefail
(( $# <= 1 )) || { echo '用法：./build.sh [依赖目录]' >&2; exit 2; }
deps="${1:-${0:A:h}/deps}"
deps="${deps:A}"
cd "${0:A:h}"
source ./scripts/env.sh
python3 -B tests/audit.py source .
select_jdk
mkdir -p .build/mod
stage=$(mktemp -d "$root/.build/local-XXXXXXXX")
app="$stage/鸿映.app"
target="$root/.build/鸿映.app"
cleanup() {
    if [[ -d "$stage/previous.app" && ! -e "$target" ]]; then
        mv "$stage/previous.app" "$target" || return 1
    fi
    rm -rf -- "$stage"
}
trap cleanup EXIT
bin="$app/Contents/MacOS"
resources="$app/Contents/Resources"
runtime="$resources/runtime"
mkdir -p "$bin" "$resources/classes" "$runtime"
for file in hdc libusb_shared.dylib NOTICE.txt hosScrcpy-1.0.18-beta.jar; do
    [[ -f "$deps/$file" ]] || { echo "缺少 $file，请参照 THIRD_PARTY.md 准备依赖" >&2; exit 1; }
    cp -X "$deps/$file" "$runtime/"
done
(cd "$runtime" && shasum -a 256 -c "$root/config/deps.sha256")
chmod 755 "$runtime/hdc"

cp -X config/Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
swift -module-cache-path .build/mod tools/Icon.swift "$stage/HongYing.iconset"
iconutil -c icns "$stage/HongYing.iconset" -o "$resources/HongYing.icns"

cargo build $core_options --release
install -m 755 "$core_binary" "$bin/MirrorCore"
strip -S "$bin/MirrorCore"
"$jdk/bin/javac" --release 17 -proc:none -encoding UTF-8 \
    -cp "$runtime/hosScrcpy-1.0.18-beta.jar" -d "$resources/classes" src/bridge/*.java
"$jdk/bin/jlink" --module-path "$jdk/jmods" \
    --add-modules java.base,java.compiler,java.desktop,java.naming,java.sql,jdk.unsupported \
    --compress=2 --strip-debug --no-header-files --no-man-pages --output "$runtime/jre"
swiftc $swift_options src/macos/*.swift -o "$bin/HongYing"
codesign --force --timestamp=none --sign - "$bin/MirrorCore"
codesign --force --timestamp=none --sign - "$app"
./tests/smoke.sh "$app"

if [[ -e "$target" ]]; then
    mv "$target" "$stage/previous.app"
fi
mv "$app" "$target"
echo "已生成 .build/鸿映.app"
