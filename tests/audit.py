#!/usr/bin/env python3
"""Offline HongYing sharing check. Does not run the app, scripts, Git or hdc."""
import argparse
import hashlib
import os
from pathlib import Path, PurePosixPath
import pwd
import re
import sys
import zipfile
import zlib

# Keep additions explicit. No recursive globs for tests, previews or build output.
SOURCE = frozenset("""
.gitignore LICENSE README.md THIRD_PARTY.md Info.plist build.sh
Icon.swift UI.swift Video.swift main.swift core.rs ScreenMonitor.java Stream.java
tests/audit.py tests/run.sh tests/smoke.sh tests/FramePause.swift
tests/GestureCheck.swift tests/ScreenMonitorTest.java
tests/geometry/main.swift tests/video/main.swift
tests/pipeline/hdc tests/pipeline/verify.py
tests/bridge/fake-hdc tests/bridge/verify.py tests/bridge/HosRemoteConfig.java
tests/bridge/HosRemoteDevice.java tests/bridge/ScreenCapCallback.java tests/bridge/Size.java
""".split())
SOURCE_DIRS = {str(p) for name in SOURCE for p in PurePosixPath(name).parents}

# Permit only the fixtures already used in these files. No blanket test exclusion.
FIXTURES = {
    "README.md": (b"192.168.1.20:37185",),
    "core.rs": (b"192.168.1.2:333", b"192.168.3.4:0", b"9.8.7.6:5555",
                b"10.0.0.1:2", b"localhost:333"),
    "tests/ScreenMonitorTest.java": (b"127.0.0.1:7352", b"192.0.2.2:1234"),
    "tests/bridge/HosRemoteConfig.java": (b"192.168.78.9:12345",),
    "tests/pipeline/hdc": (b"192.168.78.9:12345",),
    "tests/pipeline/verify.py": (b"192.168.78.9:12345",),
}
FIXTURES["tests/audit.py"] = tuple(v for group in FIXTURES.values() for v in group)
LOOPBACK = (b"127.0.0.1", b"127.0.0.1:0")
ADDRESS = re.compile(
    rb"(?<![\w.])(?:(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?::\d+)?"
    rb"|localhost:\d+|\[[a-f0-9]*:[a-f0-9:.]+\]:\d+)(?![\w:])"
    rb"|\b[a-z0-9_]*port\b\s*[:=]\s*[\"']?\d{1,5}\b",
    re.I,
)
ACCOUNT = re.compile(
    rb"[\\/](?:Users|home|(?:private/)?var/folders)[\\/][^/\\\s\0]+", re.I
)
SECRET = re.compile(
    rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----|(?:AKIA|ASIA)[A-Z0-9]{16}"
    rb"|(?:github_pat_|gh[pousr]_|glpat-|xox[baprs]-|sk-)[a-zA-Z0-9_-]{20,}"
    rb"|\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{10,}"
    rb"|(?i:\bbearer\s+[\w.+/=-]{16,})"
)
ASSIGNMENT = re.compile(
    rb"(?i:\b(?:[a-z0-9_]*_)?(?:password|passwd|secret|token|api[_-]?key|access[_-]?key"
    rb"|client[_-]?secret|access[_-]?token|auth[_-]?token|private[_-]?key))"
    rb"[\"']?\s*[:=]\s*(?:[\"'][^\s\"'$]{6,}[\"']|[\w+./-]{12,}\s*$)"
)
PRIVATE_NAME = re.compile(
    r"^(?:runtime\.txt|last[-_]address|hdckey|adbkey|id_(?:rsa|dsa|ecdsa|ed25519)"
    r"|hdc-home|\.harmony|\.hdc|\.ssh|\.env|\.DS_Store|\.git|log[s]?|session[s]?|credentials|cookies|keystore)"
    r"(?:$|[-_.].*)|\.(?:pem|key|p12|pfx|jks|keychain(?:-db)?|mobileprovision|log|trace)"
    r"(?:$|\.)|\.(?:png|jpe?g|heic|webp|mov|mp4|h264|pcap|har)$|(?:^|[-_.])(?:private[-_]?key|hdckey|adbkey)(?:$|[-_.])", re.I
)


def local_user():
    name = pwd.getpwuid(os.getuid()).pw_name.casefold()
    if len(name) < 5 or name in ("runner", "admin", "administrator", "developer",
                                 "builder", "build", "guest", "shared", "default", "local",
                                 "users", "owner", "apple", "macbook", "macos", "tester"):
        return None
    return re.compile(rb"(?<![a-z0-9])" + re.escape(name.encode()) + rb"(?![a-z0-9])", re.I)


def inspect_data(data, user):
    if ACCOUNT.search(data):
        yield "账户目录"
    if user and user.search(data):
        yield "当前账户名"
    if SECRET.search(data):
        yield "密钥或令牌"


def check_source(name, data, user):
    if b"\0" in data:
        yield "非文本"
        return
    data.decode("utf-8")
    allowed = () if name == "core.rs" else FIXTURES.get(name, ())
    for number, line in enumerate(data.splitlines(), 1):
        if name == "core.rs" and line.strip() == b"mod tests {":
            allowed = FIXTURES[name]
        rules = set(inspect_data(line, user))
        if ASSIGNMENT.search(line):
            rules.add("凭证赋值")
        # The SDK ZIP uses a four-component version. Only the exact file name
        # in the dependency guide is a version, never an arbitrary IP address.
        if name in ("THIRD_PARTY.md", "tests/audit.py"):
            line = line.replace(b"toolchains-darwin-arm64-26.0.0.38-Release.zip", b"")
        for match in ADDRESS.finditer(line):
            endpoint = match.group()
            if endpoint not in LOOPBACK and endpoint not in allowed:
                rules.add("非样例地址或端口")
        for reason in sorted(rules):
            yield f"{name}:{number} {reason}"


def check_binary(stream, user):
    # Overlap protects literals split across chunks. Include UTF-16 paths.
    previous = b""
    while True:
        chunk = stream.read(1024 * 1024)
        if not chunk:
            return
        data = previous + chunk
        yield from inspect_data(data, user)
        if b"\0" in data:
            yield from inspect_data(data.replace(b"\0", b""), user)
        previous = data[-1024:]


# The pinned SDK contains Netty example PEM headers. Never exempt by filename alone.
SDK_JAR = "Contents/Resources/runtime/hosScrcpy-1.0.18-beta.jar"
SDK_SHA256 = "2ce60b1893cc2be471a8cd7eab7e4127e41921f1f89a32a134c730ba15c8c0fd"


def check_app_file(path, name, user):
    if name == SDK_JAR:
        with path.open("rb") as stream:
            digest = hashlib.sha256()
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        if digest.hexdigest() != SDK_SHA256:
            yield "第三方 JAR 摘要不匹配"
        return
    with path.open("rb") as stream:
        yield from check_binary(stream, user)
    if path.suffix.lower() not in (".jar", ".zip"):
        return
    with zipfile.ZipFile(path) as archive:
        for entry in archive.infolist():
            inner = PurePosixPath(entry.filename.replace("\\", "/"))
            if inner.is_absolute() or ".." in inner.parts or any(
                    PRIVATE_NAME.search(p) for p in inner.parts):
                yield "归档内含受限文件"
                continue
            if not entry.is_dir():
                with archive.open(entry) as stream:
                    yield from check_binary(stream, user)


def legal_link(path, base):
    legal = base / "Contents/Resources/runtime/jre/legal"
    if legal not in path.parents or os.path.isabs(os.readlink(path)):
        return False
    target = path.resolve(strict=True)
    return legal in target.parents and target.is_file()


def audit(base, source):
    if base.is_symlink() or not base.is_dir():
        raise ValueError
    base = base.resolve(strict=True)
    user = local_user()
    reasons = set()
    rejected = checked = 0
    todo = [base]
    while todo:
        for path in todo.pop().iterdir():
            name = path.relative_to(base).as_posix()
            if path.is_symlink():
                if source or PRIVATE_NAME.search(path.name) or not legal_link(path, base):
                    reasons.add("非许可链接")
                    rejected += 1
                continue
            directory = path.is_dir()
            if source:
                if path.name == ".DS_Store" and path.is_file():
                    continue
                if name in (".git", ".build", "deps") and directory:
                    continue  # Local working directories, never part of the source export.
                if name not in (SOURCE_DIRS if directory else SOURCE):
                    reasons.add("源码清单外的文件或目录")
                    rejected += 1
                    continue
            else:
                reasons.update(inspect_data(os.fsencode(name), user))
                if PRIVATE_NAME.search(path.name):
                    reasons.add("运行配置、凭证或本地状态文件")
                    rejected += 1
                    continue
            if directory:
                todo.append(path)
            elif not path.is_file():
                reasons.add("非常规文件")
                rejected += 1
            else:
                checked += 1
                if source:
                    reasons.update(check_source(name, path.read_bytes(), user))
                else:
                    reasons.update(check_app_file(path, name, user))
    if not checked:
        reasons.add("无可检查的文件")
    return checked, rejected, sorted(reasons)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("source", "app"))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    try:
        checked, rejected, reasons = audit(args.directory, args.mode == "source")
    except (OSError, ValueError, RuntimeError, KeyError, zipfile.BadZipFile, zlib.error, EOFError):
        print("FAIL 无法安全完成检查，请检查目录、文件编码或归档是否完整。", file=sys.stderr)
        return 2
    print("FAIL" if reasons else "PASS", args.mode, f"检查 {checked} 文件，拒绝 {rejected} 项")
    for reason in reasons:
        print(" -", reason)
    return int(bool(reasons))


if __name__ == "__main__":
    sys.exit(main())
