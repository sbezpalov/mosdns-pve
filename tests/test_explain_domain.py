#!/usr/bin/env python3
"""Unit tests for vm/explain-domain.py."""

import importlib.util
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("explain_domain", ROOT / "vm" / "explain-domain.py")
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


class ExplainDomainTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)
        (self.dir / "conf.d").mkdir()
        (self.dir / "lists").mkdir()
        (self.dir / "generated").mkdir()

        (self.dir / "local-zones.txt").write_text("home.arpa\n", encoding="utf-8")
        (self.dir / "ptr-nets.txt").write_text("10.10.10.0/24\n", encoding="utf-8")
        (self.dir / "private-nets.txt").write_text("172.16.0.0/12\n", encoding="utf-8")
        (self.dir / "hosts-home.txt").write_text("wb.home.arpa 10.10.10.2\n", encoding="utf-8")
        (self.dir / "generated/ptr-home.txt").write_text(
            "2.10.10.10.in-addr.arpa. 300 IN PTR wb.home.arpa.\n", encoding="utf-8"
        )
        (self.dir / "ad-zones.txt").write_text("corp.example\n55.16.172.in-addr.arpa\n", encoding="utf-8")
        (self.dir / "conf.d/aaaa-policy.yaml").write_text("plugins:\n  - tag: aaaa_policy\n    type: sequence\n    args: []\n", encoding="utf-8")
        (self.dir / "force-block.txt").write_text("forced.example\nforced-ad.corp.example\n", encoding="utf-8")
        (self.dir / "allow-domains.txt").write_text("allowed.example\nforced.example\n", encoding="utf-8")
        (self.dir / "extra-allow.txt").write_text("extra-ok.example\nthreat-ok.example\n", encoding="utf-8")
        (self.dir / "extra-block.txt").write_text("keyword:track\nregexp:^ad-[0-9]+\\.example$\nextra-ok.example\nblocked.corp.example\n", encoding="utf-8")
        (self.dir / "lists/ads-domains.txt").write_text("domain:ads.example\n", encoding="utf-8")
        (self.dir / "lists/threat-domains.txt").write_text("full:malware.example\ndomain:threat-ok.example\n", encoding="utf-8")
        (self.dir / "lists/threat-ips.txt").write_text("198.51.100.77/32\n", encoding="utf-8")
        (self.dir / "lists/ru-domains.txt").write_text("domain:ya.ru\n", encoding="utf-8")
        (self.dir / "extra-ru.txt").write_text("custom.ru\n", encoding="utf-8")
        (self.dir / "bogus-ips.txt").write_text("10.0.0.1/32\n", encoding="utf-8")
        (self.dir / "lists/geoip-ru.txt").write_text("198.18.0.0/15\n", encoding="utf-8")

    def tearDown(self):
        self._tmp.cleanup()

    def test_hash_comments_outside_bind_records(self):
        (self.dir / "hosts-home.txt").write_text(
            "wb.home.arpa 10.10.10.2 # old 10.10.10.99 2001:db8::1\n", encoding="ascii"
        )
        self.assertEqual(MOD.explain(self.dir, "wb.home.arpa")["matched"]["answers"], ["10.10.10.2"])
        self.assertEqual(MOD.explain(self.dir, "wb.home.arpa", "AAAA")["verdict"], "LOCAL_NODATA")
        (self.dir / "extra-block.txt").write_text("ads.test#comment\n", encoding="ascii")
        self.assertEqual(MOD.explain(self.dir, "ads.test")["verdict"], "BLOCKED_ADS")
        (self.dir / "lists/threat-ips.txt").write_text("198.51.100.77#comment\n", encoding="ascii")
        self.assertEqual(MOD.explain(self.dir, "feed.test", resp_ip="198.51.100.77")["verdict"], "BLOCKED_THREAT_IP")

    def test_ads_policy(self):
        (self.dir / "ads-exceptions.txt").write_text("full:ads.example\nfull:track.example\n", encoding="ascii")
        result = MOD.explain(self.dir, "ads.example", resp_ip="198.51.100.77")
        self.assertIn("ads-exceptions.txt:1", " ".join(result["notes"]))
        self.assertEqual(result["verdict"], "BLOCKED_THREAT_IP")
        self.assertEqual(MOD.explain(self.dir, "child.ads.example")["route"], "ads_domains")
        self.assertEqual(MOD.explain(self.dir, "track.example")["route"], "block_domains")
        (self.dir / "lists/ads-domains.txt").write_bytes(b"# ADS_FILTER=off\n")
        self.assertIn("ADS_FILTER=off", MOD.explain(self.dir, "child.ads.example")["notes"])

    def test_unreadable_threat_list(self):
        path = self.dir / "lists/threat-domains.txt"
        path.unlink(missing_ok=True)
        self.assertEqual(MOD.explain(self.dir, "unknown.example")["verdict"], "ROUTE_FOREIGN")
        path.mkdir()
        with self.assertRaisesRegex(ValueError, "threat-domains.txt"):
            MOD.explain(self.dir, "unknown.example")
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            code = MOD.main([str(self.dir), "unknown.example", "--json"])
        self.assertEqual(code, 2)
        self.assertEqual(stdout.getvalue(), "")
        self.assertIn("threat-domains.txt", stderr.getvalue())
        path.rmdir()
        for bad in (b"\xff", b"x" * (1 << 20)):
            path.write_bytes(bad + b"\ndomain:unknown.example\n")
            with self.assertRaisesRegex(ValueError, "threat-domains.txt"):
                MOD.explain(self.dir, "unknown.example")
            self.assertEqual(MOD.explain(self.dir, "wb.home.arpa")["verdict"], "LOCAL_HOST")
        path.unlink()
        (self.dir / "ads-exceptions.txt").mkdir()
        self.assertEqual(MOD.explain(self.dir, "track.example")["route"], "block_domains")

    def test_hosts_priority(self):
        (self.dir / "hosts-override.txt").write_bytes((ROOT / "tests/fixtures/hosts-priority.txt").read_bytes())
        for name, kind, line, answers in [
            ("host.sub.demo.test", "A", 7, []),
            ("host.sub.demo.test", "AAAA", 7, ["2001:db8::7"]),
            ("child.host.sub.demo.test", "A", 8, ["192.0.2.8"]),
            ("rx.sub.demo.test", "A", 5, ["192.0.2.5"]),
            ("rx.demo.example", "A", 2, ["192.0.2.2"]),
            ("ambiguous.demo.test", "A", 3, ["192.0.2.3"]),
        ]:
            with self.subTest(name=name, kind=kind):
                match = MOD.explain(self.dir, name, kind)["matched"]
                self.assertEqual((match["line"], match["answers"]), (line, answers))
        for name in ("ambiguous.demo.example", "rxambiguous.example"):
            with self.assertRaisesRegex(ValueError, "неоднознач"):
                MOD.explain(self.dir, name)
            self.assertEqual(MOD.explain(self.dir, name, "HTTPS")["verdict"], "ROUTE_FOREIGN")
        (self.dir / "generated/hosts-node.txt").write_text("wb.home.arpa 192.0.2.11\n", encoding="ascii")
        self.assertEqual(MOD.explain(self.dir, "wb.home.arpa")["matched"]["answers"], ["192.0.2.11"])

    def test_local_host_and_ptr(self):
        res = MOD.explain(self.dir, "wb.home.arpa")
        self.assertEqual(res["verdict"], "LOCAL_HOST")
        self.assertEqual(res["rcode"], "NOERROR")
        self.assertEqual(res["matched"]["answers"], ["10.10.10.2"])

        missing = MOD.explain(self.dir, "unknown.home.arpa")
        self.assertEqual(missing["verdict"], "LOCAL_NXDOMAIN")
        self.assertEqual(missing["rcode"], "NXDOMAIN")

        ptr_raw = MOD.explain(self.dir, "10.10.10.2")
        self.assertEqual(ptr_raw["verdict"], "LOCAL_PTR")
        self.assertEqual(ptr_raw["qname"], "2.10.10.10.in-addr.arpa")
        self.assertIn("wb.home.arpa.", ptr_raw["matched"]["rdata"])

        ptr_ad = MOD.explain(self.dir, "1.55.16.172.in-addr.arpa")
        self.assertEqual(ptr_ad["verdict"], "AD_PTR")
        self.assertEqual(ptr_ad["route"], "forward_ad")

        ptr_priv = MOD.explain(self.dir, "5.20.16.172.in-addr.arpa")
        self.assertEqual(ptr_priv["verdict"], "PRIVATE_PTR")
        self.assertEqual(ptr_priv["route"], "forward_local")

    def test_ad_zones_bypass_blocklists_and_aaaa(self):
        (self.dir / "conf.d/aaaa-policy.yaml").write_text(
            "plugins:\n  - tag: aaaa_policy\n    type: sequence\n    args:\n      - matches: qtype 28\n        exec: reject 0\n",
            encoding="utf-8",
        )
        res = MOD.explain(self.dir, "forced-ad.corp.example", qtype="AAAA")
        self.assertEqual(res["verdict"], "AD_FORWARD")
        self.assertEqual(res["route"], "forward_ad")

        res_block = MOD.explain(self.dir, "blocked.corp.example")
        self.assertEqual(res_block["verdict"], "AD_FORWARD")

        res_aaaa = MOD.explain(self.dir, "world.example", qtype="AAAA")
        self.assertEqual(res_aaaa["verdict"], "AAAA_BLOCKED")

    def test_blocklists_allowlist_and_extra_allow(self):
        self.assertEqual(MOD.explain(self.dir, "forced.example")["verdict"], "BLOCKED_FORCE")
        self.assertEqual(MOD.explain(self.dir, "sub.ads.example")["verdict"], "BLOCKED_ADS")
        self.assertEqual(MOD.explain(self.dir, "sub.trackme.example")["verdict"], "BLOCKED_ADS")
        self.assertEqual(MOD.explain(self.dir, "ad-42.example")["verdict"], "BLOCKED_ADS")
        self.assertEqual(MOD.explain(self.dir, "malware.example")["verdict"], "BLOCKED_THREAT")

        extra_ok = MOD.explain(self.dir, "extra-ok.example")
        self.assertEqual(extra_ok["verdict"], "ROUTE_FOREIGN")
        self.assertTrue(any("extra-allow.txt" in n for n in extra_ok["notes"]))

        threat_ok = MOD.explain(self.dir, "sub.threat-ok.example")
        self.assertEqual(threat_ok["verdict"], "ROUTE_FOREIGN")
        self.assertTrue(any("extra-allow.txt" in n for n in threat_ok["notes"]))

    def test_wave2_override_records_local_names_and_router(self):
        (self.dir / "conf.d/forward-router.yaml").write_text(
            "plugins:\n  - tag: forward_router\n    type: forward\n    args:\n      upstreams:\n        - tag: router_1\n          addr: 10.10.10.1\n",
            encoding="utf-8",
        )
        (self.dir / "hosts-override.txt").write_text("ha.example.ru 10.10.10.3\n", encoding="utf-8")
        (self.dir / "local-records.txt").write_text(
            '; BIND comment header\n_mqtt._tcp.home.arpa. 300 IN TXT "path=/;v=1" ; inline comment\n',
            encoding="utf-8",
        )
        (self.dir / "generated/hosts-node.txt").write_text("dns.home.arpa 10.10.10.54\n", encoding="utf-8")
        (self.dir / "generated/local-names.txt").write_text("full:wb.home.arpa\nfull:dns.home.arpa\n", encoding="utf-8")

        self.assertEqual(MOD.explain(self.dir, "5.20.16.172.in-addr.arpa")["route"], "forward_router")
        ov = MOD.explain(self.dir, "ha.example.ru")
        self.assertEqual(ov["verdict"], "SPLIT_HORIZON")
        self.assertEqual(ov["matched"]["answers"], ["10.10.10.3"])
        self.assertEqual(MOD.explain(self.dir, "www.example.ru")["verdict"], "ROUTE_FOREIGN")

        txt = MOD.explain(self.dir, "_mqtt._tcp.home.arpa", qtype="TXT")
        self.assertEqual(txt["verdict"], "LOCAL_RECORD")
        self.assertEqual(MOD.explain(self.dir, "dns.home.arpa")["matched"]["answers"], ["10.10.10.54"])
        self.assertEqual(MOD.explain(self.dir, "wb.home.arpa", qtype="AAAA")["verdict"], "LOCAL_NODATA")
        self.assertEqual(MOD.explain(self.dir, "wb.home.arpa", qtype="TXT")["verdict"], "LOCAL_NODATA")
        self.assertEqual(MOD.explain(self.dir, "missing.home.arpa", qtype="AAAA")["verdict"], "LOCAL_NXDOMAIN")
        self.assertEqual(MOD.explain(self.dir, "1.55.16.172.in-addr.arpa", qtype="TXT")["verdict"], "PRIVATE_PTR")

    def test_split_horizon_missing_family_precedes_blocking(self):
        (self.dir / "hosts-override.txt").write_text(
            "forced.example 192.0.2.1\nblocked.corp.example 2001:db8::1\n", encoding="ascii"
        )
        for name, kind in (("forced.example", "AAAA"), ("blocked.corp.example", "A")):
            with self.subTest(name=name):
                result = MOD.explain(self.dir, name, kind)
                self.assertEqual(result["verdict"], "SPLIT_HORIZON")
                self.assertEqual(result["rcode"], "NOERROR")
                self.assertEqual(result["matched"]["answers"], [])
        self.assertEqual(MOD.explain(self.dir, "forced.example", "HTTPS")["verdict"], "BLOCKED_FORCE")
        self.assertEqual(MOD.explain(self.dir, "blocked.corp.example", "TXT")["verdict"], "AD_FORWARD")

    def test_arbitrary_matches_only_requested_type(self):
        (self.dir / "local-records.txt").write_text(
            "alias.home.arpa. 300 IN CNAME wb.home.arpa.\n", encoding="ascii"
        )
        (self.dir / "generated/local-names.txt").write_text("full:alias.home.arpa\n", encoding="ascii")
        self.assertEqual(MOD.explain(self.dir, "alias.home.arpa", "CNAME")["verdict"], "LOCAL_RECORD")
        for qtype in ("A", "AAAA", "ANY"):
            with self.subTest(qtype=qtype):
                result = MOD.explain(self.dir, "alias.home.arpa", qtype)
                self.assertEqual(result["verdict"], "LOCAL_NODATA")
                self.assertEqual(result["rcode"], "NOERROR")

    def test_optional_zone_fields_and_quoted_spaces(self):
        for header in ("", "300 ", "IN ", "300 IN ", "IN 300 "):
            with self.subTest(header=header):
                (self.dir / "local-records.txt").write_text(
                    f'text.home.arpa. {header}TXT "a  b;#c" ; note\n', encoding="ascii"
                )
                res = MOD.explain(self.dir, "text.home.arpa", "TXT")
                self.assertEqual(res["verdict"], "LOCAL_RECORD")
                self.assertEqual(res["matched"]["rdata"], '"a  b;#c"')

    def test_ru_foreign_and_resp_ip_notes(self):
        ru = MOD.explain(self.dir, "mail.ya.ru", resp_ip="10.0.0.1")
        self.assertEqual(ru["verdict"], "ROUTE_RU")
        self.assertTrue(any("bogus-ips.txt" in n for n in ru["notes"]))

        geo = MOD.explain(self.dir, "cdn.example", resp_ip="198.18.0.55")
        self.assertEqual(geo["verdict"], "ROUTE_FOREIGN")
        self.assertTrue(any("recheck_ru" in n for n in geo["notes"]))

        tip = MOD.explain(self.dir, "evil.example", resp_ip="198.51.100.77")
        self.assertEqual(tip["verdict"], "BLOCKED_THREAT_IP")
        self.assertEqual(tip["rcode"], "NXDOMAIN")

        tip_allow = MOD.explain(self.dir, "allowed.example", resp_ip="198.51.100.77")
        self.assertEqual(tip_allow["verdict"], "ROUTE_FOREIGN")
        self.assertEqual(tip_allow["rcode"], "UPSTREAM")

    def test_cli_documented_positional_arguments(self):
        def run(*args):
            buf = io.StringIO()
            with redirect_stdout(buf):
                self.assertEqual(MOD.main([str(self.dir), "world.example", *args, "--json"]), 0)
            return json.loads(buf.getvalue())

        self.assertEqual(run("TXT"), run("--type", "TXT"))
        ip = "198.51.100.77"
        self.assertEqual(run("A", ip), run("-t", "A", "--resp-ip", ip))
        self.assertEqual(run("A", ip)["verdict"], "BLOCKED_THREAT_IP")
        for args in (("A", "-t", "AAAA"), ("A", ip, "--resp-ip", ip)):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
                run(*args)
            self.assertEqual(error.exception.code, 2)

    def test_cli_json_and_errors(self):
        buf = io.StringIO()
        with redirect_stdout(buf):
            code = MOD.main([str(self.dir), "sub.custom.ru", "--json"])
        self.assertEqual(code, 0)
        payload = json.loads(buf.getvalue())
        self.assertEqual(payload["verdict"], "ROUTE_RU")
        self.assertEqual(payload["matched"]["file"], "extra-ru.txt")


if __name__ == "__main__":
    unittest.main()
