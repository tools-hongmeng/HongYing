# Shared zsh settings. Callers run from the project root.
umask 077
unset CLASSPATH JAVA_TOOL_OPTIONS JDK_JAVA_OPTIONS _JAVA_OPTIONS
readonly root="$PWD"
[[ ! -L .build ]] || { echo '请移除 .build 符号链接' >&2; exit 1; }
export CARGO_TARGET_DIR="$root/.build/cargo"
minimum=$(plutil -extract LSMinimumSystemVersion raw config/Info.plist)
export MACOSX_DEPLOYMENT_TARGET="$minimum"
swift_options=(-O -target "arm64-apple-macosx$minimum" -warnings-as-errors -module-cache-path "$root/.build/mod")
core_options=(--manifest-path src/core/Cargo.toml --frozen --target aarch64-apple-darwin)
core_binary="$CARGO_TARGET_DIR/aarch64-apple-darwin/release/mirror-core"

select_jdk() {
    jdk=$(/usr/libexec/java_home -F -v 17 -a arm64) || return 1
    [[ -x "$jdk/bin/javac" && -x "$jdk/bin/jlink" && -d "$jdk/jmods" ]] ||
        { echo '需要含 javac、jlink 和 jmods 的 arm64 JDK 17' >&2; return 1; }
}
