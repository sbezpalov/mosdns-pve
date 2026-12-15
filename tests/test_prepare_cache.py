#!/usr/bin/env python3
"""Unit tests for vm/prepare-cache.py auto-list cache preservation."""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("prepare_cache", ROOT / "vm" / "prepare-cache.py")
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


class PrepareCacheTests(unittest.TestCase):
    def test_parent_marks_only_track_inputs_before_cache_call(self):
        with tempfile.TemporaryDirectory() as td:
            plugins = {
                "entry": {"type": "sequence", "args": [
                    {"matches": "qname $routes", "exec": "mark 1"},
                    {"exec": "$select"},
                    {"matches": "qname &later.txt", "exec": "mark 2"},
                ]},
                "routes": {"type": "domain_set", "args": {"files": ["routes.txt"]}},
                "select": {"type": "fallback", "args": {"primary": "direct", "secondary": "cached"}},
                "direct": {"type": "sequence", "args": [{"exec": "accept"}]},
                "cached": {"type": "sequence", "args": [{"exec": "$cache"}]},
                "cache": {"type": "cache", "args": {"dump_file": str(MOD.CACHE_DUMP)}},
            }
            self.assertEqual(MOD.routing_files(Path(td), plugins), ["routes.txt"])
            plugins["entry"]["args"][0] = {"matches": "qname &gate.txt", "exec": "$classify"}
            plugins["classify"] = {"type": "sequence", "args": [{"exec": "$nested"}]}
            plugins["nested"] = {"type": "sequence", "args": [
                {"matches": "qname $routes", "exec": "mark 1"},
            ]}
            self.assertEqual(MOD.routing_files(Path(td), plugins), ["gate.txt", "routes.txt"])

    def test_special_profile_does_not_block_startup_or_preserve_auto_lists(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "state").mkdir()
            dump = root / MOD.CACHE_DUMP
            dump.write_bytes(b"warm")
            (root / "state/cache-routes.sha256").write_bytes(b"relaxed")
            open_regular = MOD.open_regular
            with patch.object(MOD, "open_regular", side_effect=lambda _: open_regular(os.devnull)), \
                    patch.object(MOD, "route_digest", return_value=b"strict") as digest:
                MOD.prepare_cache(root)
            self.assertFalse(digest.call_args.kwargs["preserve_auto_lists"])
            self.assertFalse(dump.exists())

    @unittest.skipUnless(hasattr(os, "mkfifo"), "requires a POSIX named pipe")
    def test_fifo_profile_uses_default_policy(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            os.mkfifo(root / "update-lists.conf")
            (root / "state").mkdir()
            binary = self._make_fake_mosdns(root)
            config = root / "config.yaml"
            config.write_bytes(b'{"plugins":[]}')
            subprocess.run([sys.executable, "-B", MOD.__file__, root, config, binary], check=True, timeout=10)
            self.assertTrue((root / "state/cache-routes.sha256").is_file())

    def test_matching_stamp_does_not_authorize_dump_link(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state = root / "state"
            state.mkdir()
            (state / "cache-routes.sha256").write_bytes(b"A")
            target = root / "operator-file"
            target.write_bytes(b"untouched")
            dump = root / MOD.CACHE_DUMP
            try:
                dump.symlink_to(target)
            except OSError as exc:
                if sys.platform == "win32" and exc.winerror == 1314:
                    self.skipTest("Windows symlink privilege unavailable")
                raise
            with patch.object(MOD, "route_digest", return_value=b"A"):
                MOD.prepare_cache(root)
            self.assertFalse(dump.is_symlink())
            self.assertEqual(target.read_bytes(), b"untouched")

    def test_stamp_directory_does_not_stop_dns_or_reuse_old_dump(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stamp = root / "state/cache-routes.sha256"
            stamp.mkdir(parents=True)
            sentinel = stamp / "unrelated"
            sentinel.write_bytes(b"untouched")
            dump = root / MOD.CACHE_DUMP
            for digest in (b"routes", ValueError("invalid config"), b"routes"):
                with self.subTest(digest=digest):
                    dump.write_bytes(b"unverified cache")
                    with patch.object(MOD, "route_digest", side_effect=[digest]):
                        MOD.prepare_cache(root)
                    self.assertFalse(dump.exists())
                    self.assertEqual(sentinel.read_bytes(), b"untouched")

    def test_non_regular_dump_stops_startup_without_removing_directory(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            dump = root / MOD.CACHE_DUMP
            dump.mkdir(parents=True)
            (dump.parent / "cache-routes.sha256").write_bytes(b"A")
            with patch.object(MOD, "route_digest", return_value=b"A"):
                with self.assertRaises(ValueError):
                    MOD.prepare_cache(root)
            self.assertTrue(dump.is_dir())

    def _make_fake_mosdns(self, work: Path) -> Path:
        script = work / "fake_mosdns.py"
        script.write_text(
            "import json, sys\n"
            "out = Path = __import__('pathlib').Path\n"
            "inp = out(sys.argv[sys.argv.index('-i') + 1]).read_text(encoding='utf-8')\n"
            "data = json.loads(inp)\n"
            "out(sys.argv[sys.argv.index('-o') + 1]).write_text(json.dumps(data), encoding='utf-8')\n",
            encoding="utf-8",
        )
        wrapper = work / ("mosdns.bat" if sys.platform == "win32" else "mosdns")
        if sys.platform == "win32":
            wrapper.write_text(f'@echo off\n"{sys.executable}" -B "{script}" %*\n', encoding="utf-8")
        else:
            wrapper.write_text(f'#!/bin/sh\nexec "{sys.executable}" -B "{script}" "$@"\n', encoding="utf-8")
            wrapper.chmod(0o755)
        return wrapper

    def _make_tree(self, root: Path):
        (root / "conf.d").mkdir()
        (root / "lists").mkdir()
        (root / "state").mkdir()
        (root / "lists/ru-domains.txt").write_text("domain:ya.ru\n", encoding="utf-8")
        (root / "lists/geoip-ru.txt").write_text("198.18.0.0/15\n", encoding="utf-8")
        (root / "extra-ru.txt").write_text("custom.ru\n", encoding="utf-8")
        (root / "bogus-ips.txt").write_text("10.0.0.1/32\n", encoding="utf-8")
        (root / "conf.d/forward-local.yaml").write_text(
            json.dumps({
                "plugins": [{"tag": "forward_local", "type": "forward", "args": {"upstreams": [{"addr": "77.88.8.8"}]}}]
            }),
            encoding="utf-8",
        )
        cfg = {
            "include": ["conf.d/forward-local.yaml"],
            "plugins": [
                {"tag": "ru_domains", "type": "domain_set", "args": {"files": ["lists/ru-domains.txt", "extra-ru.txt"]}},
                {"tag": "geoip_ru", "type": "ip_set", "args": {"files": ["lists/geoip-ru.txt"]}},
                {"tag": "bogus_ips", "type": "ip_set", "args": {"files": ["bogus-ips.txt"]}},
                {"tag": "cache_main", "type": "cache", "args": {"dump_file": "state/public-cache.dump"}},
                {"tag": "seq_public", "type": "sequence", "args": [
                    {"exec": "$cache_main"},
                    {"matches": "qname $ru_domains", "exec": "$forward_local"},
                    {"matches": "resp_ip $geoip_ru", "exec": "$forward_local"},
                    {"matches": "resp_ip $bogus_ips", "exec": "drop_resp"},
                ]},
            ],
        }
        (root / "config.yaml").write_text(json.dumps(cfg), encoding="utf-8")

    def test_failed_stamp_write_cannot_revalidate_cache_after_rollback(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            state = root / "state"
            state.mkdir()
            dump = state / "public-cache.dump"
            stamp = state / "cache-routes.sha256"
            with patch.object(MOD, "route_digest", side_effect=[b"A", b"B", b"A"]):
                MOD.prepare_cache(root)
                dump.write_bytes(b"answers from A")
                with patch.object(MOD.os, "replace", side_effect=OSError("disk full")):
                    MOD.prepare_cache(root)
                self.assertFalse(dump.exists())
                self.assertFalse(stamp.exists())
                dump.write_bytes(b"answers from B")
                MOD.prepare_cache(root)
                self.assertFalse(dump.exists())
                self.assertEqual(stamp.read_bytes(), b"A")

    def test_scalar_includes_track_each_config(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._make_tree(root)
            binary = str(self._make_fake_mosdns(root))
            config = root / "config.yaml"
            data = json.loads(config.read_bytes())
            data["include"] = "conf.d/forward-local.yaml,conf.d/second.yaml"
            config.write_text(json.dumps(data), encoding="utf-8")
            second = root / "conf.d/second.yaml"
            second.write_bytes(b'{"plugins":[]}')
            dump = root / MOD.CACHE_DUMP
            MOD.prepare_cache(root, config, binary)
            dump.write_bytes(b"warm")
            MOD.prepare_cache(root, config, binary)
            self.assertEqual(dump.read_bytes(), b"warm")
            second.write_bytes(b'{"plugins":[], "include":[]}')
            MOD.prepare_cache(root, config, binary)
            self.assertFalse(dump.exists())

    def test_default_invalidates_on_auto_lists(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._make_tree(root)
            binary = self._make_fake_mosdns(root)
            dump = root / "state/public-cache.dump"

            MOD.prepare_cache(root, root / "config.yaml", str(binary))
            dump.write_bytes(b"warm-cache")
            (root / "lists/ru-domains.txt").write_text("domain:ya.ru\ndomain:vk.com\n", encoding="utf-8")
            MOD.prepare_cache(root, root / "config.yaml", str(binary))
            self.assertFalse(dump.exists())

    def test_preserve_auto_lists_keeps_cache_for_nightly_lists_only(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._make_tree(root)
            (root / "update-lists.conf").write_text(
                "# user setting\nFLUSH_CACHE_ON_LIST_UPDATE=no\n", encoding="utf-8"
            )
            binary = self._make_fake_mosdns(root)
            dump = root / "state/public-cache.dump"

            MOD.prepare_cache(root, root / "config.yaml", str(binary))
            dump.write_bytes(b"warm-cache")

            # Routine nightly changes to lists/ru-domains.txt & lists/geoip-ru.txt keep cache.
            (root / "lists/ru-domains.txt").write_text("domain:ya.ru\ndomain:ozon.ru\n", encoding="utf-8")
            (root / "lists/geoip-ru.txt").write_text("198.18.0.0/15\n192.0.2.0/24\n", encoding="utf-8")
            MOD.prepare_cache(root, root / "config.yaml", str(binary))
            self.assertTrue(dump.exists())
            self.assertEqual(dump.read_bytes(), b"warm-cache")

            # Manual route or upstream change STILL invalidates cache.
            (root / "extra-ru.txt").write_text("custom.ru\nother.ru\n", encoding="utf-8")
            MOD.prepare_cache(root, root / "config.yaml", str(binary))
            self.assertFalse(dump.exists())

            dump.write_bytes(b"warm-cache-2")
            MOD.prepare_cache(root, root / "config.yaml", str(binary))
            self.assertTrue(dump.exists())
            (root / "conf.d/forward-local.yaml").write_text(
                json.dumps({
                    "plugins": [{"tag": "forward_local", "type": "forward", "args": {"upstreams": [{"addr": "77.88.8.1"}]}}]
                }),
                encoding="utf-8",
            )
            MOD.prepare_cache(root, root / "config.yaml", str(binary))
            self.assertFalse(dump.exists())

    def test_preservation_with_shipped_profiles(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            conf = root / "update-lists.conf"
            for name in ("update-lists.conf", "update-lists.security-only.conf"):
                with self.subTest(name=name):
                    base = (ROOT / "mosdns" / name).read_bytes()
                    conf.write_bytes(base + b"\nFLUSH_CACHE_ON_LIST_UPDATE=no\n")
                    self.assertTrue(MOD.should_preserve_auto_lists(root))
                    conf.write_bytes(conf.read_bytes() + b"# bad encoding \xff\n")
                    self.assertFalse(MOD.should_preserve_auto_lists(root))

    def test_ambiguous_profile_keeps_default_invalidation(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            conf = root / "update-lists.conf"
            setting = "FLUSH_CACHE_ON_LIST_UPDATE=no"
            for profile in (
                f"NOTE='first line\n{setting}\nlast line'\n",
                f"if false; then\n{setting}\nfi\n",
                f"{setting}\nunset FLUSH_CACHE_ON_LIST_UPDATE\n",
                f"# note\u2028{setting}\n",
                f"\u00a0{setting}\n",
            ):
                with self.subTest(profile=profile):
                    conf.write_bytes(profile.encode("utf-8"))
                    self.assertFalse(MOD.should_preserve_auto_lists(root))

    def test_only_explicit_shell_assignment_preserves_auto_lists(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            conf = root / "update-lists.conf"
            for value in ("no#typo", '"no"#typo', "' no '", " no", "no extra", "yes", ""):
                with self.subTest(value=value):
                    conf.write_text("FLUSH_CACHE_ON_LIST_UPDATE=" + value + "\n", encoding="utf-8")
                    self.assertFalse(MOD.should_preserve_auto_lists(root))
            for value in ("no", "'no'", '"no"', "no  # comment", "'no'\t# comment"):
                with self.subTest(value=value):
                    conf.write_text("export FLUSH_CACHE_ON_LIST_UPDATE=" + value + "\n", encoding="utf-8")
                    self.assertTrue(MOD.should_preserve_auto_lists(root))

    def test_preserve_quoted_comment_in_update_lists_conf(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._make_tree(root)
            (root / "update-lists.conf").write_text(
                'FLUSH_CACHE_ON_LIST_UPDATE="no" # inline comment\n', encoding="utf-8"
            )
            self.assertTrue(MOD.should_preserve_auto_lists(root))


if __name__ == "__main__":
    unittest.main()
