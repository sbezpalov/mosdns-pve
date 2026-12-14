"""Unit tests for vm/threat-feeds.py (Python standard library only)."""

import argparse
import hashlib
import ipaddress
import os
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "vm" / "threat-feeds.py"
INCO_CA = ROOT / "vm" / "inco-enterprise-ca.pem"


def run_helper(*args, timeout=15, input_text=None):
    try:
        return subprocess.run(
            [sys.executable, "-X", "utf8", "-B", str(HELPER), *args],
            capture_output=True,
            encoding="utf-8",
            input=input_text,
            check=False,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        raise AssertionError(f"threat-feeds.py {args[0]} did not finish within {timeout} s") from None


class ThreatFeedsHelperTest(unittest.TestCase):
    def test_cache_checksum_covers_rules_and_download_size(self):
        urls = "https://example.test/domains"
        with tempfile.TemporaryDirectory() as tmp:
            rules, cache, output = (Path(tmp) / name for name in ("rules", "cache", "out"))
            payload = b"domain:test.example\r\n"
            rules.write_bytes(payload)
            result = run_helper("write-cache", "--file", str(rules), "--out", str(cache),
                                "--raw-bytes", "13", input_text=urls)
            self.assertEqual(result.returncode, 0, result.stderr)
            original = cache.read_bytes()
            self.assertNotIn(urls.encode(), original)
            args = ("restore-cache", "--file", str(cache), "--legacy-urls", str(Path(tmp) / "old.urls"),
                    "--out", str(output), "--kind", "domains", "--drop-private", "yes",
                    "--max-days", "7", "--max-entries", "1", "--max-bytes", "13")
            result = run_helper(*args, input_text=urls)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(output.read_bytes(), payload)
            for old, new in ((b"test.example", b"next.example"), (b" 13 ", b" 12 ")):
                with self.subTest(field=old):
                    self.assertIn(old, original)
                    cache.write_bytes(original.replace(old, new))
                    output.write_bytes(b"existing")
                    result = run_helper(*args, input_text=urls)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("контрольная сумма", result.stderr)
                    self.assertEqual(output.read_bytes(), b"existing")

    def test_cache_age_bounds_are_checked_before_rounding(self):
        helper = runpy.run_path(str(HELPER))
        urls = b"https://example.test/domains"
        payload = b"domain:test.example\n"
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache"
            output = Path(tmp) / "out"
            cache.write_bytes(b"# mosdns-ti-cache-v1 " + hashlib.sha256(urls).hexdigest().encode() + b"\n" + payload)
            args = argparse.Namespace(file=cache, out=output, max_days=1, kind="domains",
                                      max_entries=1, max_bytes=len(payload))
            for age in (-60 * 86400, -0.5, 0, 86400, 86400.5):
                output.write_bytes(b"original")
                with self.subTest(age=age), patch("sys.stdin") as stdin, patch("sys.stdout") as stdout, \
                        patch("time.time", return_value=cache.stat().st_mtime + age):
                    stdin.buffer.read.return_value = urls
                    if 0 <= age <= 86400:
                        helper["cmd_restore_cache"](args)
                        self.assertEqual(output.read_bytes(), payload)
                        stdout.write.assert_any_call(str(age))
                    else:
                        with self.assertRaises(SystemExit):
                            helper["cmd_restore_cache"](args)
                        self.assertEqual(output.read_bytes(), b"original")

    def test_restore_cache_checks_original_and_stored_sizes(self):
        urls = "https://example.test/domains"
        digest = hashlib.sha256(urls.encode("ascii")).hexdigest()
        payload = b"domain:test.example\r\n"
        header = f"# mosdns-ti-cache-v2 {digest} 13 {len(payload)}\n".encode("ascii")
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache.txt"
            output = Path(tmp) / "output.txt"
            cache.write_bytes(header + payload)
            args = (
                "restore-cache", "--file", str(cache), "--legacy-urls", str(Path(tmp) / "old.urls"),
                "--out", str(output), "--kind", "domains", "--drop-private", "yes", "--max-days", "7",
                "--max-entries", "1",
            )
            result = run_helper(*args, "--max-bytes", "13", input_text=urls)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(output.read_bytes(), payload)

            result = run_helper(*args, "--max-bytes", "12", input_text=urls)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(output.read_bytes(), payload)

            cache.write_bytes(header + payload + b"domain:unexpected.example\n")
            result = run_helper(*args, "--max-bytes", "13", input_text=urls)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(output.read_bytes(), payload)

    @unittest.skipUnless(hasattr(os, "mkfifo"), "requires a POSIX named pipe")
    def test_restore_cache_rejects_pipes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache.txt"
            urls = root / "cache.urls"
            pipe = root / "pipe"
            os.mkfifo(pipe)
            cache.write_text("domain:test.example\n", encoding="ascii")
            for stale_file, url_file in ((pipe, urls), (cache, pipe)):
                with self.subTest(stale_file=stale_file, url_file=url_file):
                    result = run_helper(
                        "restore-cache", "--file", str(stale_file), "--legacy-urls", str(url_file),
                        "--out", str(root / "output.txt"), "--kind", "domains", "--drop-private", "yes",
                        "--max-days", "7", "--max-bytes", "128", "--max-entries", "1",
                        input_text="https://example.test/domains", timeout=3,
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("не является обычным файлом", result.stderr)

    def test_helper_timeout_reports_the_command(self):
        with tempfile.TemporaryDirectory() as tmp:
            stalled = Path(tmp) / "stalled-helper.py"
            stalled.write_text("import time\ntime.sleep(60)\n", encoding="utf-8")
            with patch(f"{__name__}.HELPER", stalled):
                with self.assertRaisesRegex(AssertionError, r"threat-feeds\.py validate-url.*0\.25 s"):
                    run_helper("validate-url", "https://example.test/", timeout=0.25)

    def test_validate_url(self):
        self.assertEqual(run_helper("validate-url", "https://hub.mscs.ru/feeds/domain-blocklist").returncode, 0)
        for bad in (
            "http://hub.mscs.ru/feeds/domain-blocklist",
            "https://user:pass@hub.mscs.ru/feeds/domain-blocklist",
            "https://token@hub.mscs.ru/feeds/domain-blocklist",
            "-https://hub.mscs.ru/feeds/domain-blocklist",
            "https://hub.mscs.ru/feeds/bad url",
            "https:///nohost",
        ):
            with self.subTest(url=bad):
                res = run_helper("validate-url", "--", bad)
                self.assertNotEqual(res.returncode, 0)

    def test_rejected_url_is_not_logged(self):
        marker = "fixture-private-value"
        for bad in (
            f"http://fixture.invalid/feed?key={marker}",
            f"https://fixture.invalid/bad path?key={marker}",
            f"https://test:{marker}@[invalid",
            f"https:///nohost?key={marker}",
        ):
            result = run_helper("validate-url", "--", bad)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("ОШИБКА:", result.stderr)
            self.assertNotIn(marker, result.stderr)

    def test_write_curl_auth(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            tok = tmp_dir / "feed.token"
            cfg = tmp_dir / "curl.cfg"
            tok.write_text('abc"123\\def\n', encoding="utf-8")
            if os.name == "posix":
                os.chmod(tok, 0o600)

            res = run_helper("write-curl-auth", "--token-file", str(tok), "--out", str(cfg))
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(cfg.read_text(encoding="utf-8"), 'header = "Authorization: Bearer abc\\"123\\\\def"\n')
            if os.name == "posix":
                self.assertEqual(os.stat(cfg).st_mode & 0o777, 0o600)

                os.chmod(tok, 0o644)
                bad_mode = run_helper("write-curl-auth", "--token-file", str(tok), "--out", str(cfg))
                self.assertNotEqual(bad_mode.returncode, 0)
                os.chmod(tok, 0o600)

                link = tmp_dir / "link.token"
                link.symlink_to(tok)
                self.assertNotEqual(run_helper("write-curl-auth", "--token-file", str(link), "--out", str(cfg)).returncode, 0)

            for bad_content in ("", "   \n", "Bearer secret123\n", "line1\nline2\n"):
                tok.write_text(bad_content, encoding="utf-8")
                self.assertNotEqual(run_helper("write-curl-auth", "--token-file", str(tok), "--out", str(cfg)).returncode, 0)

    def test_build_ca_bundle_pinning_and_extra_ca(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            dummy_sys = tmp_dir / "empty-sys.pem"
            dummy_sys.write_text("", encoding="utf-8")
            bundle = tmp_dir / "bundle.pem"

            res = run_helper(
                "build-ca-bundle",
                "--out", str(bundle),
                "--system-ca", str(dummy_sys),
                "--inco-ca", str(INCO_CA),
                "--trust-inco", "yes",
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("BEGIN CERTIFICATE", bundle.read_text(encoding="utf-8"))

            tampered = tmp_dir / "tampered.pem"
            inco_text = INCO_CA.read_text(encoding="utf-8")
            tampered.write_text(inco_text.replace("lRK9luSsystk", "lRK9luSsystX", 1), encoding="utf-8")
            fallback_sys = tmp_dir / "sys.pem"
            fallback_sys.write_text(inco_text, encoding="utf-8")
            bundle2 = tmp_dir / "bundle2.pem"
            res_bad = run_helper(
                "build-ca-bundle",
                "--out", str(bundle2),
                "--system-ca", str(fallback_sys),
                "--inco-ca", str(tampered),
                "--trust-inco", "yes",
            )
            self.assertEqual(res_bad.returncode, 0, res_bad.stderr)
            self.assertIn("SHA-256", res_bad.stderr)
            self.assertEqual(bundle2.read_text(encoding="utf-8").count("BEGIN CERTIFICATE"), 1)

            priv = tmp_dir / "priv.pem"
            priv.write_text("-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n", encoding="utf-8")
            res_priv = run_helper(
                "build-ca-bundle",
                "--out", str(bundle),
                "--system-ca", str(fallback_sys),
                "--trust-inco", "no",
                "--extra-ca", str(priv),
            )
            self.assertNotEqual(res_priv.returncode, 0)

            res_extra = run_helper(
                "build-ca-bundle",
                "--out", str(bundle),
                "--system-ca", str(dummy_sys),
                "--trust-inco", "no",
                "--extra-ca", str(INCO_CA),
            )
            self.assertEqual(res_extra.returncode, 0, res_extra.stderr)
            self.assertIn("BEGIN CERTIFICATE", bundle.read_text(encoding="utf-8"))

    def test_normalize_domains(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            src = tmp_dir / "domains.txt"
            out = tmp_dir / "out.txt"
            src.write_text(
                "# comment\n"
                "evil.example # inline comment\n"
                "||phish.example^\n"
                "@@||allow.example^\n"
                "0.0.0.0 malware.example\n"
                "127.0.0.1 localhost\n"
                "domain:Evil.Example.\n"
                "||1.2.3.4^\n",
                encoding="utf-8",
            )
            res = run_helper("normalize-domains", "--out", str(out), str(src))
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(
                out.read_text(encoding="utf-8"),
                "domain:evil.example\ndomain:malware.example\ndomain:phish.example\n",
            )

            html = tmp_dir / "err.html"
            html.write_text("<!DOCTYPE html><html><body>502</body></html>\n", encoding="utf-8")
            self.assertNotEqual(run_helper("normalize-domains", "--out", str(out), str(html)).returncode, 0)

            garbage = tmp_dir / "garbage.txt"
            garbage.write_text("not a domain !!!\n", encoding="utf-8")
            self.assertNotEqual(run_helper("normalize-domains", "--out", str(out), str(garbage)).returncode, 0)

            self.assertNotEqual(
                run_helper("normalize-domains", "--out", str(out), "--max-entries", "2", str(src)).returncode,
                0,
            )
            self.assertNotEqual(
                run_helper("normalize-domains", "--out", str(out), "--max-bytes", "10", str(src)).returncode,
                0,
            )

    def test_domain_limit_stops_before_the_next_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            first, second, out = root / "first", root / "second", root / "out"
            first.write_text("one.example\nONE.example\n", encoding="ascii")
            second.write_text("two.example\n", encoding="ascii")
            args = ["normalize-domains", "--out", str(out), "--max-entries", "2", str(first), str(second)]
            result = run_helper(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
            expected = out.read_bytes()
            second.write_text("two.example\nthree.example\n", encoding="ascii")
            result = run_helper(*args, str(root / "missing"))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("лимит", result.stderr)
            self.assertNotIn("missing", result.stderr)
            self.assertEqual(out.read_bytes(), expected)

    def test_byte_limit_applies_to_all_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            first = tmp_dir / "first.txt"
            second = tmp_dir / "second.txt"
            out = tmp_dir / "normalized.txt"
            first.write_bytes(b"first.example\n")
            second.write_bytes(b"second.example\n")
            limit = first.stat().st_size + second.stat().st_size
            exact = run_helper("normalize-domains", "--out", str(out), "--max-bytes", str(limit), str(first), str(second))
            self.assertEqual(exact.returncode, 0, exact.stderr)
            self.assertEqual(out.read_text(encoding="utf-8"), "domain:first.example\ndomain:second.example\n")

            over = run_helper("normalize-domains", "--out", str(out), "--max-bytes", str(limit - 1), str(first), str(second))
            self.assertNotEqual(over.returncode, 0)
            self.assertIn(f"лимит {limit - 1} байт", over.stderr)
            self.assertEqual(out.read_text(encoding="utf-8"), "domain:first.example\ndomain:second.example\n")

    @unittest.skipUnless(hasattr(os, "mkfifo"), "requires a POSIX named pipe")
    def test_named_pipe_is_rejected_without_a_writer(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "pipe"
            out = Path(tmp) / "normalized.txt"
            os.mkfifo(src)
            result = run_helper("normalize-domains", "--out", str(out), str(src))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("не является обычным файлом", result.stderr)
            self.assertFalse(out.exists())

    @unittest.skipUnless(os.name == "posix" and shutil.which("curl"), "requires POSIX curl")
    def test_curl_cannot_write_past_the_file_budget(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "large.txt"
            target = Path(tmp) / "download.txt"
            source.write_bytes(b"x" * 4096)
            result = run_helper("curl-with-limit", "32", "--disable", "-fsS", source.as_uri(), "-o", str(target))
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(target.exists())
            self.assertLessEqual(target.stat().st_size, 32)
            source.write_bytes(b"x" * 32)
            exact = run_helper("curl-with-limit", "32", "--disable", "-fsS", source.as_uri(), "-o", str(target))
            self.assertEqual(exact.returncode, 0, exact.stderr)
            self.assertEqual(target.read_bytes(), source.read_bytes())

    def test_normalize_ips(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            src = tmp_dir / "ips.txt"
            out = tmp_dir / "out.txt"
            src.write_text(
                "# INCO IBL sample\n"
                "10.10.10.5 ; RFC1918\n"
                "192.168.1.0/24\n"
                "100.64.0.1\n"
                "169.254.169.254\n"
                "198.51.100.77 # doc range\n"
                "fc00::1\n"
                "93.184.216.34 # public\n"
                "198.51.100.10-198.51.100.11\n"
                "93.184.216.32/30\n"
                "2606:2800:220:1::/64\n",
                encoding="utf-8",
            )
            res = run_helper("normalize-ips", "--out", str(out), "--drop-private", "yes", str(src))
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(
                out.read_text(encoding="utf-8"),
                "93.184.216.32/30\n2606:2800:220:1::/64\n",
            )

            res_keep = run_helper("normalize-ips", "--out", str(out), "--drop-private", "no", str(src))
            self.assertEqual(res_keep.returncode, 0, res_keep.stderr)
            kept = out.read_text(encoding="utf-8")
            self.assertIn("10.10.10.5/32", kept)
            self.assertIn("198.51.100.77/32", kept)

            bad = tmp_dir / "bad-ip.txt"
            bad.write_text("999.999.1.1\n", encoding="utf-8")
            self.assertNotEqual(run_helper("normalize-ips", "--out", str(out), str(bad)).returncode, 0)

    def test_ip_ranges_merge_before_expanding_to_cidrs(self):
        module = runpy.run_path(str(HELPER))
        first = ipaddress.IPv6Address("2001:db8::1")
        last = ipaddress.IPv6Address("2001:db8::fffe")
        expected = [str(net) for net in ipaddress.summarize_address_range(first, last)]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            first_feed = root / "one.txt"
            second_feed = root / "two.txt"
            output = root / "output.txt"
            first_feed.write_bytes(("2001:db8::1-2001:db8::7fff\r2001:db8::1-2001:db8::7fff\u2028" * 25).encode("utf-8"))
            second_feed.write_text("2001:db8::8000-2001:db8::fffe\n" * 50, encoding="ascii")
            args = argparse.Namespace(
                inputs=[str(first_feed), str(second_feed)],
                max_bytes=first_feed.stat().st_size + second_feed.stat().st_size,
                max_entries=len(expected),
                drop_private="no",
                out=str(output),
            )
            with patch.object(ipaddress, "summarize_address_range", wraps=ipaddress.summarize_address_range) as summarize:
                module["cmd_normalize_ips"](args)
            summarize.assert_called_once_with(first, last)
            self.assertEqual(output.read_text(encoding="ascii").splitlines(), expected)

    def test_ip_zone_is_dropped_or_rejected_without_widening_the_rule(self):
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "ips.txt"
            output = Path(tmp) / "output.txt"
            source.write_text("fe80::1%uplink\n93.184.216.34\n", encoding="ascii")
            filtered = run_helper("normalize-ips", "--out", str(output), str(source))
            self.assertEqual(filtered.returncode, 0, filtered.stderr)
            self.assertEqual(output.read_text(encoding="ascii"), "93.184.216.34/32\n")

            retained = run_helper("normalize-ips", "--out", str(output), "--drop-private", "no", str(source))
            self.assertNotEqual(retained.returncode, 0)
            self.assertIn("идентификаторы зоны IPv6", retained.stderr)
            source.write_text("2001:4860::1%uplink/128\n", encoding="ascii")
            outside = run_helper("normalize-ips", "--out", str(output), str(source))
            self.assertNotEqual(outside.returncode, 0)
            self.assertEqual(output.read_text(encoding="ascii"), "93.184.216.34/32\n")

    def test_mixed_ip_prefixes_keep_only_unprotected_addresses(self):
        urls = "https://example.test/ips"
        digest = hashlib.sha256(urls.encode("ascii")).hexdigest()
        subnet_rules = b"10.0.0.0/7\n100.0.0.0/8\n::/126\n2001:db8::/31\n"
        expected = (
            "9.255.255.255/32\n"
            "11.0.0.0/8\n"
            "100.0.0.0/10\n"
            "100.128.0.0/9\n"
            "::2/127\n"
            "2001:db9::/32\n"
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fresh = root / "ips.txt"
            output = root / "output.txt"
            cached = root / "cache.txt"
            fresh.write_bytes(subnet_rules + b"9.255.255.255-10.0.0.1\n")
            keep = run_helper("normalize-ips", "--out", str(output), "--drop-private", "no", str(fresh))
            self.assertEqual(keep.returncode, 0, keep.stderr)
            payload = output.read_bytes()
            self.assertIn(b"10.0.0.0/7", payload)
            self.assertIn(b"2001:db8::/31", payload)
            header = f"# mosdns-ti-cache-v2 {digest} {fresh.stat().st_size} {len(payload)}\n"
            cached.write_bytes(header.encode("ascii") + payload)

            source_args = (
                "normalize-ips", "--out", str(output), "--drop-private", "yes", str(fresh),
            )
            cache_args = (
                "restore-cache", "--file", str(cached), "--legacy-urls", str(root / "old.urls"),
                "--out", str(output), "--kind", "ips", "--drop-private", "yes", "--max-days", "7",
                "--max-bytes", str(fresh.stat().st_size),
            )
            for args, input_text in ((source_args, None), (cache_args, urls)):
                with self.subTest(command=args[0]):
                    result = run_helper(*args, "--max-entries", "6", input_text=input_text)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(output.read_text(encoding="utf-8"), expected)
                    limited = run_helper(*args, "--max-entries", "5", input_text=input_text)
                    self.assertNotEqual(limited.returncode, 0)
                    self.assertEqual(output.read_text(encoding="utf-8"), expected)


if __name__ == "__main__":
    unittest.main()
