#!/bin/zsh
# No device or SDK binaries. Every test process uses a private scratch directory.
set -euo pipefail
cd "${0:A:h:h}"
source ./scripts/env.sh
unset PYTHONOPTIMIZE
suite=${1:-all}
case "$suite" in
    all|core|macos|bridge|pipeline|tools) ;;
    *) echo '用法：./tests/run.sh [all|core|macos|bridge|pipeline|tools]' >&2; exit 2 ;;
esac
mkdir -p .build/tests
out=$(mktemp -d "$root/.build/tests/check-XXXXXXXX")
trap 'rm -rf -- "$out"' EXIT
export TMPDIR="$out"

if [[ $suite == all || $suite == tools ]]; then
    python3 -B tests/test_source.py
fi
if [[ $suite == all || $suite == core ]]; then
    cargo test $core_options
fi
if [[ $suite == all || $suite == macos ]]; then
    ui=(src/macos/{MirrorInput,MirrorCanvas,MirrorControls,MirrorPane,MirrorUI}.swift)
    swiftc $swift_options -typecheck src/macos/*.swift
    swiftc $swift_options $ui tests/geometry/main.swift -o "$out/geometry"
    "$out/geometry"
    swiftc $swift_options -D TESTING $ui tests/gestures/main.swift -o "$out/gestures"
    "$out/gestures"
    swiftc $swift_options -D TESTING $ui src/macos/{MirrorApp,Session,Video}.swift tests/frame-pause/main.swift -o "$out/frame-pause"
    "$out/frame-pause"
    swiftc $swift_options src/macos/Video.swift tests/video/main.swift -o "$out/video"
    "$out/video"
fi
if [[ $suite == all || $suite == bridge || $suite == pipeline ]]; then
    select_jdk
    javac=("$jdk/bin/javac" --release 17 -proc:none -encoding UTF-8)
    $javac -d "$out/mocks" tests/bridge/*.java
    $javac -cp "$out/mocks" -d "$out/sut" src/bridge/*.java tests/ScreenMonitorTest.java
    cp tests/bridge/{verify.py,fake-hdc} "$out/"
fi
if [[ $suite == all || $suite == bridge ]]; then
    (
        cd "$out"
        "$jdk/bin/java" -cp sut ScreenMonitorTest
        python3 -B verify.py "$jdk/bin/java"
    )
fi
if [[ $suite == all || $suite == pipeline ]]; then
    cargo build $core_options --release
    (cd "$out" && python3 -B "$root/tests/pipeline/verify.py" "$core_binary" "$jdk/bin/java")
fi
