#!/usr/bin/env python3
"""Unit tests for vm/mosdns_kit.py."""

from __future__ import annotations

import base64
import io
import json
import os
import subprocess
import sys
import tarfile
import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "vm"))
import mosdns_kit  # noqa: E402


class MosdnsKitTests(unittest.TestCase):
    def test_release_pin_requires_one_version_and_unique_exact_assets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "release.sha256"
            asset = "mosdns-linux-amd64.zip"
            args = ["release-pin", str(path), asset]
            version = "# MOSDNS_VERSION=v5.3.4\n"
            entry = "a" * 64 + "  " + asset + "\n"
            path.write_text(version + entry, encoding="ascii")
            with patch("sys.stdout", new_callable=io.StringIO) as output:
                self.assertEqual(mosdns_kit.main(args), 0)
                self.assertEqual(output.getvalue(), "v5.3.4 " + "a" * 64 + "\n")
            for data in (entry, version, version * 2 + entry, version + entry * 2,
                         version + entry + "b" * 64 + "  " + asset, version + entry.strip() + ".bak",
                         version + entry[1:], version.replace("v5", "../v5") + entry):
                path.write_text(data, encoding="ascii")
                with self.subTest(data=data), patch("sys.stdout", new_callable=io.StringIO) as output:
                    self.assertEqual(mosdns_kit.main(args), 1)
                    self.assertEqual(output.getvalue(), "")

    def test_release_zip_only_extracts_requested_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "release.zip"
            binary = root / "bin/mosdns"
            license_path = root / "licenses/LICENSE"
            with zipfile.ZipFile(archive, "w") as z:
                z.writestr("mosdns", b"release")
                z.writestr("LICENSE", b"license text")
                z.writestr("../ignored", b"unused")
            args = ["extract-release", str(archive), str(binary), "--license", str(license_path)]
            self.assertEqual(mosdns_kit.main(args + ["--sha256", "0" * 64]), 1)
            self.assertFalse(binary.exists())
            self.assertEqual(mosdns_kit.main(args + ["--sha256", mosdns_kit._sha256_file(archive)]), 0)
            self.assertEqual(binary.read_bytes(), b"release")
            self.assertEqual(license_path.read_bytes(), b"license text")
            self.assertFalse((root / "ignored").exists())

    def test_release_zip_checks_size_and_crc(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "release.zip"
            binary = root / "mosdns"
            args = ["extract-release", str(archive), str(binary)]
            with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as z:
                with z.open("mosdns", "w") as output:
                    for _ in range(1024):
                        output.write(b"x" * 65536)
                    output.write(b"x")
            self.assertEqual(mosdns_kit.main(args), 1)
            self.assertFalse(binary.exists())
            with zipfile.ZipFile(archive, "w") as z:
                z.writestr("mosdns", b"test payload")
            archive.write_bytes(archive.read_bytes().replace(b"test payload", b"bad! payload"))
            self.assertEqual(mosdns_kit.main(args), 1)

    def test_release_zip_rejects_bad_members_before_publication(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "release.zip"
            binary = root / "mosdns.exe"
            link = zipfile.ZipInfo("mosdns.exe")
            link.create_system = 3
            link.external_attr = 0o120777 << 16
            for entries in ([], [(link, b"target")], [("mosdns.exe", b"")],
                            [("mosdns.exe", b"one"), ("mosdns.exe", b"two")],
                            [("mosdns.exe", b"ok"), ("LICENSE", b"a"), ("LICENSE", b"b")]):
                with self.subTest(entries=entries), warnings.catch_warnings():
                    warnings.filterwarnings("ignore", message="Duplicate name:")
                    with zipfile.ZipFile(archive, "w") as z:
                        for name, contents in entries:
                            z.writestr(name, contents)
                    self.assertEqual(mosdns_kit.main([
                        "extract-release", str(archive), str(binary), "--license", str(root / "LICENSE"),
                    ]), 1)
                    self.assertFalse(binary.exists())

    def test_host_rules_stream_in_file_order(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            args = {"entries": ["dns.home.arpa 192.0.2.51"], "files": ["first", "last"]}
            (root / "first").write_text("dns.home.arpa 192.0.2.52\n", encoding="ascii")
            rules = mosdns_kit._host_rules(args, root)
            self.assertEqual(next(rules), args["entries"][0])
            self.assertEqual(next(rules).strip(), "dns.home.arpa 192.0.2.52")
            # A later file must only be opened once earlier rules have been consumed.
            (root / "last").write_text("full:dns.home.arpa 192.0.2.53 # final\n", encoding="ascii")
            self.assertEqual(list(rules), ["full:dns.home.arpa 192.0.2.53 "])
            plugins = [{"tag": "hosts_local", "type": "hosts", "args": args}]
            self.assertEqual(mosdns_kit._local_dns_ipv4(plugins, root), ["192.0.2.53"])

    def test_invalid_listener_configuration(self) -> None:
        servers = [{"type": proto + "_server", "args": {"entry": "main"}} for proto in ("udp", "tcp")]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config.json"
            for config, mode, message in (
                ([], "verify", "объект"),
                ({"plugins": [None]}, "verify", "plugins"),
                ({"plugins": servers + [{"tag": "hosts_local", "type": "hosts", "args": []}]},
                 "verify", "hosts_local.args"),
                ({"plugins": servers, "include": {}}, "verify", "include"),
                ({"plugins": servers + [{"tag": "hosts_local", "type": "hosts",
                                        "args": {"entries": [None]}}]}, "verify", "entries"),
                ({"plugins": servers}, "trial", "аргумент"),
            ):
                with self.subTest(config=config, mode=mode):
                    path.write_text(json.dumps(config), encoding="utf-8")
                    result = subprocess.run(
                        [sys.executable, "-B", "-X", "utf8", str(ROOT / "vm/mosdns_kit.py"),
                         "listeners", mode, "unused", str(path), tmp],
                        capture_output=True, encoding="utf-8", timeout=10,
                    )
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stdout, "")
                    self.assertTrue(result.stderr.startswith("ОШИБКА:"), result.stderr)
                    self.assertIn(message, result.stderr)

    def test_scalar_listener_sources(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "fragment.yaml").touch()
            (root / "hosts.txt").write_text("dns.home.arpa 192.0.2.54\n", encoding="ascii")
            args = {"entries": "dns.home.arpa 192.0.2.53"}
            nested = {"plugins": [{"type": "hosts", "tag": "hosts_local", "args": args}]}
            with patch.object(mosdns_kit, "_read_config", return_value=nested) as read:
                plugins = list(mosdns_kit._plugins_in_order("unused", root, {"include": "fragment.yaml"}, ()))
                read.assert_called_once_with("unused", (root / "fragment.yaml").resolve())
            self.assertEqual(mosdns_kit._local_dns_ipv4(plugins, root), ["192.0.2.53"])
            args["files"] = "hosts.txt"
            self.assertEqual(mosdns_kit._local_dns_ipv4(plugins, root), ["192.0.2.54"])
            self.assertEqual(mosdns_kit._config_strings({"include": "a,b"}, "include"), ["a", "b"])
            self.assertEqual(mosdns_kit._config_strings({"files": "a,b"}, "files"), ["a,b"])
            with self.assertRaisesRegex(ValueError, "entries"):
                mosdns_kit._config_strings({"entries": [None]}, "entries")

    def test_include_requires_regular_file_before_conversion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "fragment.yaml").mkdir()
            with patch.object(subprocess, "run") as convert:
                with self.assertRaisesRegex(ValueError, "fragment.yaml"):
                    list(mosdns_kit._plugins_in_order("unused", root, {"include": ["fragment.yaml"]}, ()))
                convert.assert_not_called()

    def test_hosts_listener_inputs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = root / "config.json"
            files = ["hosts.txt"]
            plugins = [
                {"type": proto + "_server", "args": {"entry": "main", "listen": "127.0.0.1:5353"}}
                for proto in ("udp", "tcp")
            ]
            plugins.append({"tag": "hosts_local", "type": "hosts", "args": {"files": files}})

            def verify():
                config.write_text(json.dumps({"plugins": plugins}), encoding="utf-8")
                return subprocess.run(
                    [sys.executable, "-B", "-X", "utf8", str(ROOT / "vm/mosdns_kit.py"),
                     "listeners", "verify-listeners", "unused", str(config), tmp],
                    capture_output=True, encoding="utf-8", timeout=10,
                )

            (root / "hosts.txt").write_text("dns.home.arpa 192.0.2.53\n", encoding="ascii")
            result = verify()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.count("main 192.0.2.53"), 2)
            specials = [os.devnull, "."]
            if hasattr(os, "mkfifo"):
                os.mkfifo(root / "pipe")
                specials.append("pipe")
            for special in specials:
                files[:] = ["hosts.txt", special]
                result = verify()
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertEqual(result.stdout, "")
                self.assertIn("обычный файл", result.stderr)

    def test_extract_tar_and_rejects_traversal(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "kit.tar.gz"
            with tarfile.open(archive, "w:gz") as tf:
                payload = b"hello\n"
                info = tarfile.TarInfo("dir/file.txt")
                info.size = len(payload)
                tf.addfile(info, io.BytesIO(payload))
            dest = root / "out"
            rc = mosdns_kit.main(["extract-tar", str(archive), str(dest)])
            self.assertEqual(rc, 0)
            self.assertEqual((dest / "dir" / "file.txt").read_bytes(), b"hello\n")

            bad_archive = root / "bad.tar.gz"
            with tarfile.open(bad_archive, "w:gz") as tf:
                payload = b"pwn"
                info = tarfile.TarInfo("../evil.txt")
                info.size = len(payload)
                tf.addfile(info, io.BytesIO(payload))
            self.assertEqual(
                mosdns_kit.main(["extract-tar", str(bad_archive), str(root / "bad-out")]),
                1,
            )

    def test_extract_tar_never_overwrites_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / "duplicate.tar.gz"
            with tarfile.open(archive, "w:gz") as tf:
                for name, data in (("kit/config.yaml", b"first"), ("./kit/./config.yaml", b"second")):
                    info = tarfile.TarInfo(name)
                    info.size = len(data)
                    tf.addfile(info, io.BytesIO(data))
            dest = root / "out"
            args = ["extract-tar", str(archive), str(dest)]
            self.assertEqual(mosdns_kit.main(args), 1)
            target = dest / "kit/config.yaml"
            self.assertEqual(target.read_bytes(), b"first")
            target.write_bytes(b"original")
            self.assertEqual(mosdns_kit.main(args), 1)
            self.assertEqual(target.read_bytes(), b"original")

    def test_adguard_indentation_preserves_exceptions_and_priorities(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "rules"
            src.write_bytes(
                b"||calendar.example^\r\n  @@||calendar.example^\t\r\n"
                b"\t||ads.example^$important\r\n@@||ads.example^\r\n"
                b"  plain.example \n\t127.0.0.1 host.example # comment\n"
                b"  ! ignored.example\n  # ignored.example\n  ||wrong .example^\n"
            )
            self.assertEqual(mosdns_kit._parse_adguard_file(src),
                             {"ads.example", "plain.example", "host.example"})

    def test_parse_adguard_exceptions_and_important(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "adguard.txt"
            out = root / "out.txt"
            src.write_text(
                "\n".join(
                    [
                        "! comment",
                        "||tracker.example^",
                        "@@||tracker.example^",
                        "||forced.example^",
                        "@@||forced.example^",
                        "||forced.example^$important",
                        "||blocked-imp.example^$important",
                        "@@||blocked-imp.example^$important",
                        "plain-ad.example",
                        "0.0.0.0 localhost",
                        "127.0.0.1 host-ad.example # inline",
                        "||invalid..domain^",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            rc = mosdns_kit.main(["parse-adguard", "--out", str(out), str(src)])
            self.assertEqual(rc, 0)
            lines = out.read_text(encoding="utf-8").splitlines()
            self.assertEqual(
                lines,
                [
                    "domain:forced.example",
                    "domain:host-ad.example",
                    "domain:plain-ad.example",
                ],
            )

    def test_normalize_geoip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "geo4.txt"
            p.write_text("\ufeff# comment\n192.0.2.0/24 # tail\n\n", encoding="utf-8")
            buf = io.BytesIO()
            old_stdout = sys.stdout
            wrapper = io.TextIOWrapper(buf, encoding="utf-8")
            sys.stdout = wrapper
            try:
                rc = mosdns_kit.main(["normalize-geoip", "4", str(p)])
                sys.stdout.flush()
                wrapper.detach()
            finally:
                sys.stdout = old_stdout
            self.assertEqual(rc, 0)
            self.assertEqual(buf.getvalue(), b"192.0.2.0/24\n")

            bad = Path(tmp) / "bad.txt"
            bad.write_text("2001:db8::/32\n", encoding="utf-8")
            with self.assertRaises(SystemExit):
                mosdns_kit.main(["normalize-geoip", "4", str(bad)])

    def test_render_hosts_home(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "hosts.txt"
            p.write_text(
                "full:dns.home.arpa 10.10.10.99 fd00::53 # node\n"
                "dns.home.arpa 10.10.10.100\n"
                "#lan: dns.lan 10.10.10.99\n"
                "gw.home.arpa 10.10.10.1\n"
                "wb.home.arpa 10.10.10.2\n",
                encoding="utf-8",
            )
            buf = io.BytesIO()
            old_stdout = sys.stdout
            wrapper = io.TextIOWrapper(buf, encoding="utf-8")
            sys.stdout = wrapper
            try:
                rc = mosdns_kit.main(["render-hosts-home", str(p), "10.20.30.53", "10.20.30.1"])
                sys.stdout.flush()
                wrapper.detach()
            finally:
                sys.stdout = old_stdout
            self.assertEqual(rc, 0)
            self.assertEqual(
                buf.getvalue().decode("utf-8").splitlines(),
                [
                    "dns.home.arpa 10.20.30.53 fd00::53 # node",
                    "#lan: dns.lan 10.20.30.53",
                    "gw.home.arpa 10.20.30.1",
                    "wb.home.arpa 10.10.10.2",
                ],
            )

    def test_decode_user_data(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            b64 = base64.b64encode(b"abc\n").decode("ascii")
            yaml_path = root / "ud.yaml"
            yaml_path.write_text(
                f"#cloud-config\nwrite_files:\n"
                f"  - path: /etc/mosdns/a.txt\n"
                f"    permissions: '0644'\n"
                f"    content: '{b64}'\n",
                encoding="utf-8",
            )
            manifest = root / "manifest"
            dest = root / "fs"
            self.assertEqual(
                mosdns_kit.main(["decode-user-data", str(yaml_path), str(dest), str(manifest)]),
                0,
            )
            self.assertEqual((dest / "etc" / "mosdns" / "a.txt").read_bytes(), b"abc\n")
            self.assertEqual(manifest.read_text(encoding="utf-8"), "0644 /etc/mosdns/a.txt\n")

    def test_decode_user_data_rejects_traversal_and_double_slash(self) -> None:
        for bad_path in ("//tmp/pwn", "/etc/../escape", "/etc/sub\\file", "/etc/."):
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                ud = root / "user-data"
                dest = root / "dest"
                manifest = root / "manifest.txt"
                ud.write_text(
                    "write_files:\n"
                    f"  - path: {bad_path}\n"
                    "    permissions: '0644'\n"
                    "    content: YWJjCg==\n",
                    encoding="utf-8",
                )
                rc = mosdns_kit.main(["decode-user-data", str(ud), str(dest), str(manifest)])
                self.assertEqual(rc, 1, msg=f"path should be rejected: {bad_path}")

    def test_stock_manifest_write_and_match(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree = root / "etc"
            (tree / "conf.d").mkdir(parents=True)
            cfg = tree / "config.yaml"
            frg = tree / "conf.d" / "forward-foreign.yaml"
            cfg.write_text("log: {}\n", encoding="utf-8")
            frg.write_text("plugins: []\n", encoding="utf-8")
            manifest = root / "manifest.sha256"

            self.assertEqual(
                mosdns_kit.main(
                    ["stock-manifest", "write", str(tree), str(manifest), "config.yaml", "conf.d/forward-foreign.yaml"]
                ),
                0,
            )
            self.assertEqual(
                mosdns_kit.main(["stock-manifest", "match", str(manifest), str(tree), "config.yaml"]),
                0,
            )
            cfg.write_text("log: {level: debug}\n", encoding="utf-8")
            self.assertEqual(
                mosdns_kit.main(["stock-manifest", "match", str(manifest), str(tree), "config.yaml"]),
                1,
            )

    def test_damaged_manifest_cannot_confirm_stock_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            name = "allow-domains.txt"
            (root / name).write_bytes(b"custom.example\n")
            manifest = root / "manifest"
            self.assertEqual(mosdns_kit.main(["stock-manifest", "write", tmp, str(manifest), name]), 0)
            match = ["stock-manifest", "match", str(manifest), tmp, name]
            valid = manifest.read_bytes()
            conflict = b"0" * 64 + b"  allow-domains.txt\n"
            for content in (conflict + valid, valid + b"truncated", valid + b"\xff"):
                with self.subTest(content=content):
                    manifest.write_bytes(content)
                    self.assertEqual(mosdns_kit.main(match), 1)

    def test_check_api(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ok_json = Path(tmp) / "ok.json"
            bad_json = Path(tmp) / "bad.json"
            ok_json.write_text(json.dumps({"api": {"http": "127.0.0.1:9099"}}), encoding="utf-8")
            bad_json.write_text(json.dumps({"api": {"http": "0.0.0.0:9099"}}), encoding="utf-8")
            self.assertEqual(mosdns_kit.main(["check-api", str(ok_json)]), 0)
            self.assertEqual(mosdns_kit.main(["check-api", str(bad_json)]), 1)
            bad_json.write_text("[]", encoding="utf-8")
            self.assertEqual(mosdns_kit.main(["check-api", str(bad_json)]), 1)


if __name__ == "__main__":
    unittest.main()
