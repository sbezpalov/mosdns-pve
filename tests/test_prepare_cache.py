#!/usr/bin/env python3
"""Unit tests for vm/prepare-cache.py auto-list cache preservation."""

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("prepare_cache", ROOT / "vm" / "prepare-cache.py")
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


class PrepareCacheTests(unittest.TestCase):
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
