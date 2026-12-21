#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
source ./scripts/env.sh
case ${1:-} in
    app) suffix=macos-arm64 ;;
    source) suffix=source ;;
    *) echo '用法：./scripts/package.sh app|source' >&2; exit 2 ;;
esac
version=$(plutil -extract CFBundleShortVersionString raw config/Info.plist)
build=$(plutil -extract CFBundleVersion raw config/Info.plist)
[[ "$version" =~ '^[0-9]+\.[0-9]+\.[0-9]+$' && "$build" =~ '^[0-9]+$' ]] ||
    { echo '请检查 config/Info.plist 的版本号和构建号' >&2; exit 1; }
file="HongYing-$version-$build-$suffix.zip"
dest=.build/packages
[[ ! -L "$dest" ]] || { echo '请移除 .build/packages 符号链接' >&2; exit 1; }
mkdir -p "$dest"
stage=$(mktemp -d "$root/.build/package-XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
if [[ $1 == source ]]; then
    python3 -B scripts/source.py "$stage/$file"
else
    ditto -c -k --keepParent --norsrc --noextattr --noqtn .build/鸿映.app "$stage/$file"
    ditto -x -k "$stage/$file" "$stage/unpacked"
    ./tests/smoke.sh "$stage/unpacked/鸿映.app"
fi
(
    cd "$stage"
    shasum -a 256 "$file" > "$file.sha256"
    shasum -a 256 -c "$file.sha256"
)
mv "$stage/$file" "$stage/$file.sha256" "$dest/"
echo "已生成 $dest/$file 和校验文件"
