#!/bin/zsh
# Offline only. Build and execute inside a new, private scratch directory.
set -euo pipefail
cd "$(dirname "$0")"
src="$(cd .. && pwd)"
umask 077
work="$src/.build/tests"
mkdir -p "$work"
out="$(mktemp -d "$work/check-XXXXXXXX")"
trap 'rm -rf -- "$out"' EXIT
export TMPDIR="$out"
unset CLASSPATH JAVA_TOOL_OPTIONS JDK_JAVA_OPTIONS _JAVA_OPTIONS
jdk=$(/usr/libexec/java_home -F -v 17 -a arm64)
opts=(-O -target arm64-apple-macosx14.4 -warnings-as-errors -module-cache-path "$work/mod")
rustc --edition 2024 -D warnings --test "$src/core.rs" -o "$out/rust"
"$out/rust"
rustc --edition 2024 -D warnings -O "$src/core.rs" -o "$out/MirrorCore"
swiftc $opts "$src/UI.swift" geometry/main.swift -o "$out/geometry"
"$out/geometry"
cat "$src/UI.swift" > "$out/main.swift"
printf '\n' >> "$out/main.swift"
cat GestureCheck.swift >> "$out/main.swift"
swiftc $opts "$out/main.swift" -o "$out/gestures"
"$out/gestures"
# Use the session implementation without the production launch entry point.
sed '/^signal(SIGPIPE/,$d' "$src/main.swift" > "$out/main.swift"
cat FramePause.swift >> "$out/main.swift"
swiftc $opts "$src/UI.swift" "$src/Video.swift" "$out/main.swift" -o "$out/frame-pause"
"$out/frame-pause"
swiftc $opts "$src/Video.swift" video/main.swift -o "$out/video"
"$out/video"
# Compile against the SDK doubles only. Building the app separately verifies the real SDK.
"$jdk/bin/javac" --release 17 -proc:none -encoding UTF-8 -d "$out/mocks" bridge/*.java
"$jdk/bin/javac" --release 17 -proc:none -encoding UTF-8 -cp "$out/mocks" -d "$out/sut" "$src/Stream.java" "$src/ScreenMonitor.java" ScreenMonitorTest.java
cp bridge/{verify.py,fake-hdc} "$out/"
cd "$out"
"$jdk/bin/java" -cp sut ScreenMonitorTest
python3 -B verify.py "$jdk/bin/java"
python3 -B "$src/tests/pipeline/verify.py" "$out/MirrorCore" "$jdk/bin/java"
