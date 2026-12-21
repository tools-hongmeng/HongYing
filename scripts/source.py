#!/usr/bin/env python3
"""Package exactly the bytes inspected by the offline source audit."""
import argparse
from pathlib import Path
import stat
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.dont_write_bytecode = True
sys.path.insert(0, str(ROOT / "tests"))
from audit import audit


def package(root, target):
    result = audit(root, True)
    if result.reasons:
        raise ValueError

    target = root / target
    relative = target.relative_to(root / ".build")
    if target.suffix != ".zip" or ".." in relative.parts:
        raise ValueError
    if target.is_symlink() or any(p.is_symlink() for p in target.parents):
        raise ValueError
    if target.exists() and (not target.is_file() or target.stat().st_nlink != 1):
        raise ValueError

    target.parent.mkdir(parents=True, exist_ok=True)
    temp = tempfile.NamedTemporaryFile(dir=target.parent, delete=False)
    try:
        with temp, zipfile.ZipFile(temp, "w") as archive:
            for item in sorted(result.files, key=lambda f: f.name):
                entry = zipfile.ZipInfo("HongYing/" + item.name)
                entry.create_system = 3
                entry.external_attr = (stat.S_IFREG | item.mode) << 16
                archive.writestr(entry, item.data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
        Path(temp.name).replace(target)
    finally:
        Path(temp.name).unlink(missing_ok=True)
    return result.checked


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", type=Path)
    args = parser.parse_args()
    try:
        count = package(ROOT, args.target)
    except (OSError, ValueError, RuntimeError, KeyError, zipfile.LargeZipFile):
        print("FAIL 请检查源码审计结果及 .build 下的 ZIP 目标路径。", file=sys.stderr)
        return 1
    print(f"PASS 已归档 {count} 个源码文件")
    return 0


if __name__ == "__main__":
    sys.exit(main())
