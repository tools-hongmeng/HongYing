#!/bin/zsh
# Build a local application from explicitly supplied and pinned inputs.
set -euo pipefail
umask 077
unset CLASSPATH JAVA_TOOL_OPTIONS JDK_JAVA_OPTIONS _JAVA_OPTIONS
src="${0:A:h}"
deps="${1:-$src/deps}"
deps="${deps:A}"
cd "$src"
jdk=$(/usr/libexec/java_home -F -v 17 -a arm64)
[[ -x "$jdk/bin/jlink" && -d "$jdk/jmods" ]] || { echo "需要含 jlink 和 jmods 的 JDK 17" >&2; exit 1; }
for f in hdc libusb_shared.dylib NOTICE.txt hosScrcpy-1.0.18-beta.jar; do
    [[ -f "$deps/$f" ]] || { echo "缺少 $f，请参照 THIRD_PARTY.md 准备依赖" >&2; exit 1; }
done
python3 -B tests/audit.py source .
mkdir -p .build/mod
stage=$(mktemp -d "$src/.build/local-XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/鸿映.app"
bin="$app/Contents/MacOS"
resources="$app/Contents/Resources"
runtime="$resources/runtime"
mkdir -p "$bin" "$resources/classes" "$runtime"
cp -X "$deps"/{hdc,libusb_shared.dylib,NOTICE.txt,hosScrcpy-1.0.18-beta.jar} "$runtime/"
(
    cd "$runtime"
    shasum -a 256 -c - <<'HASHES'
2ce60b1893cc2be471a8cd7eab7e4127e41921f1f89a32a134c730ba15c8c0fd  hosScrcpy-1.0.18-beta.jar
8dcc254599840b874ee72e415fed27c0c91f52018fa4cab3a51d913a020e60b4  hdc
fab4cba98fdd07361addf6abc4c1315f6a3379ec88d8aec1aa19a45376264d74  libusb_shared.dylib
7d58638c69638cc9963cfa07235f2ce22f6d0d3fe3fb1d3bc254ad17e303cfcd  NOTICE.txt
HASHES
    chmod 755 hdc
)
cp -X Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
swift -module-cache-path .build/mod Icon.swift "$stage/HongYing.iconset"
iconutil -c icns "$stage/HongYing.iconset" -o "$resources/HongYing.icns"
rustc --edition 2024 -D warnings -O --target aarch64-apple-darwin -C strip=debuginfo core.rs -o "$bin/MirrorCore"
strip -S "$bin/MirrorCore"
"$jdk/bin/javac" --release 17 -proc:none -encoding UTF-8 -cp "$runtime/hosScrcpy-1.0.18-beta.jar" -d "$resources/classes" ScreenMonitor.java Stream.java
"$jdk/bin/jlink" --module-path "$jdk/jmods" --add-modules java.base,java.compiler,java.desktop,java.naming,java.sql,jdk.unsupported --compress=2 --strip-debug --no-header-files --no-man-pages --output "$runtime/jre"
swiftc -O -target arm64-apple-macosx14.4 -warnings-as-errors -module-cache-path .build/mod main.swift UI.swift Video.swift -o "$bin/HongYing"
codesign --force --timestamp=none --sign - "$bin/MirrorCore"
codesign --force --timestamp=none --sign - "$app"
./tests/smoke.sh "$app"
if [[ -e .build/鸿映.app ]]; then
    mv .build/鸿映.app "$stage/previous.app"
fi
mv "$app" .build/鸿映.app
echo "已生成 .build/鸿映.app"
