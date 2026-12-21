#!/usr/bin/env python3
"""Offline source audit, SDK pin and deterministic ZIP checks."""
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import source
import audit


class SourceTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.rules = self.root / ".gitignore"
        self.rules.write_bytes(b"# project\n\n*\n!/.gitignore\n!/src/\n!/src/run\n")
        self.script = self.root / "src/run"
        self.script.parent.mkdir()
        self.script.write_bytes(b"#!/bin/sh\n")
        self.script.chmod(0o700)
        self.target = self.root / ".build/packages/source.zip"

    def test_exact_reproducible_archive(self):
        for name in (".git", ".build", "deps"):
            (self.root / name).mkdir()
            (self.root / name / "local").write_bytes(b"local")
        (self.script.parent / ".DS_Store").touch()
        self.assertEqual(source.package(self.root, self.target.relative_to(self.root)), 2)
        original = self.target.read_bytes()
        os.utime(self.script, (42, 42))
        source.package(self.root, self.target)
        self.assertEqual(original, self.target.read_bytes())
        with zipfile.ZipFile(self.target) as archive:
            self.assertEqual(archive.namelist(), ["HongYing/.gitignore", "HongYing/src/run"])
            for path, mode in [(self.rules, 0o644), (self.script, 0o755)]:
                item = archive.getinfo("HongYing/" + path.relative_to(self.root).as_posix())
                self.assertEqual(archive.read(item), path.read_bytes())
                self.assertEqual(item.external_attr >> 16, 0o100000 | mode)
                self.assertFalse(item.extra or item.comment or archive.comment)

    def test_package_uses_audited_snapshot(self):
        result = audit.audit(self.root, True)
        self.script.write_bytes(b"changed later")
        with patch.object(source, "audit", return_value=result):
            source.package(self.root, self.target)
        with zipfile.ZipFile(self.target) as archive:
            self.assertEqual(archive.read("HongYing/src/run"), b"#!/bin/sh\n")

    def test_invalid_ignore_rules(self):
        for rule in ("*", "foo", "!foo", "!/", "!//a", "!/src/**", "!/src/?", "!/src/[a]",
                     "!/src/./a", "!/src//a", "!/src/../a", "!/src/..", "!/src\\a",
                     "!/name ", "!/src/run", "!/src/RUN", "!/.build/", "!/deps/",
                     "!/.git/", "!/private.key", "!/missing/child", "!/src/\x00"):
            with self.subTest(rule=rule), self.assertRaises(ValueError):
                audit.source_manifest(self.rules.read_bytes() + rule.encode())
        with self.assertRaises(ValueError):
            audit.source_manifest(b"!/.gitignore\n*\n")

    def test_missing_extra_and_private_data(self):
        extra = self.root / "unexpected"
        extra.touch()
        self.assertTrue(audit.audit(self.root, True).reasons)
        extra.unlink()
        self.script.unlink()
        self.assertTrue(audit.audit(self.root, True).reasons)
        for data in (b"\x00", b"\x01", b"\xff", b"/Users" + b"/sample", b"192.0." + b"2.17:7777",
                     b"ghp_" + b"x" * 30):
            self.script.write_bytes(data)
            with self.assertRaises(ValueError):
                source.package(self.root, self.target)
            self.assertFalse(self.target.exists())

    def test_rust_samples_are_local_to_tests(self):
        sample = audit.FIXTURES[audit.RUST_MAIN][0]
        self.assertTrue(list(audit.check_source(audit.RUST_MAIN, sample, None)))
        test = b"mod tests {\n" + sample
        self.assertFalse(list(audit.check_source(audit.RUST_MAIN, test, None)))
        self.assertTrue(list(audit.check_source("src/core/src/input.rs", test, None)))

    def test_symlinks_even_if_ignored(self):
        for name in (".DS_Store", "deps", ".build", ".git", "src/link"):
            link = self.root / name
            link.symlink_to(self.script)
            self.assertTrue(audit.audit(self.root, True).reasons)
            link.unlink()
        self.script.unlink()
        self.script.symlink_to(self.rules)
        self.assertTrue(audit.audit(self.root, True).reasons)
        self.rules.unlink()
        self.rules.symlink_to(self.script)
        with self.assertRaises(ValueError):
            audit.audit(self.root, True)

    def test_forbidden_zip_targets(self):
        self.target.parent.mkdir(parents=True)
        linked = self.target.parent / "linked"
        linked.symlink_to(self.script.parent)
        for target in (self.script, self.root / "source.zip", self.target.with_suffix(".txt"),
                       self.root / ".build/../escape.zip", linked / "archive.zip"):
            with self.assertRaises(ValueError):
                source.package(self.root, target)
        self.target.symlink_to(self.script)
        with self.assertRaises(ValueError):
            source.package(self.root, self.target)
        self.target.unlink()
        os.link(self.script, self.target)
        with self.assertRaises(ValueError):
            source.package(self.root, self.target)
        self.assertEqual(self.script.read_bytes(), b"#!/bin/sh\n")

    def test_failed_write_preserves_existing_zip(self):
        self.target.parent.mkdir(parents=True)
        self.target.write_bytes(b"old")
        with patch.object(zipfile.ZipFile, "writestr", side_effect=OSError):
            with self.assertRaises(OSError):
                source.package(self.root, self.target)
        self.assertEqual(list(self.target.parent.iterdir()), [self.target])
        self.assertEqual(self.target.read_bytes(), b"old")

    def test_sdk_pin(self):
        jar = self.root / audit.SDK_JAR
        jar.parent.mkdir(parents=True)
        jar.write_bytes(b"test jar")
        sums = self.root / "deps.sha256"
        names = [jar.name, "hdc", "libusb_shared.dylib", "NOTICE.txt"]
        digest = hashlib.sha256(jar.read_bytes()).hexdigest()
        lines = [f"{digest}  {name}\n" for name in names]
        with patch.object(audit, "CHECKSUMS", sums):
            sums.write_text("".join(lines))
            self.assertFalse(list(audit.check_app_file(jar, audit.SDK_JAR, None)))
            jar.write_bytes(b"changed")
            self.assertTrue(list(audit.check_app_file(jar, audit.SDK_JAR, None)))

    def test_incomplete_dependency_manifest(self):
        data = audit.CHECKSUMS.read_bytes()
        lines = data.splitlines(keepends=True)
        self.assertEqual(len(lines), 4)
        invalid = [b"", data + lines[0], data.replace(b"  ", b" "), data.replace(b"hdc", b"other")]
        invalid.extend(data.replace(line, b"") for line in lines)
        for broken in invalid:
            with self.subTest(manifest=broken):
                with self.assertRaises(ValueError):
                    audit.sdk_digest(broken)
                self.assertTrue(list(audit.check_source("config/deps.sha256", broken, None)))


if __name__ == "__main__":
    unittest.main()
