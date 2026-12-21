#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
[[ "$(uname -sm)" == 'Darwin arm64' ]] || { echo '需要 Apple 芯片的 Mac' >&2; exit 1; }
for tool in xcrun swift swiftc iconutil codesign plutil lipo strip ditto shasum python3 rustc cargo; do
    command -v "$tool" >/dev/null || { echo "缺少 $tool" >&2; exit 1; }
done
plutil -lint config/Info.plist
source ./scripts/env.sh
autoload -Uz is-at-least
is-at-least "$minimum" "$(sw_vers -productVersion)" || { echo "需要 macOS $minimum 或以上" >&2; exit 1; }
select_jdk
"$jdk/bin/javac" -version
xcrun --sdk macosx --show-sdk-version
swiftc -version
rustc --version
cargo --version
cargo metadata --manifest-path src/core/Cargo.toml --no-deps --frozen --format-version 1 >/dev/null
python3 -c 'import sys; print("Python", sys.version.split()[0]); sys.exit(0 if sys.version_info >= (3, 9) else "需要 Python 3.9 或以上")'
echo 'PASS 编译工具就绪'
