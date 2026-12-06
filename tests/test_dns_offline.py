"""Exercise the production DNS routing with a real mosdns and local upstreams."""

import contextlib
import re
import shutil
import socket
import socketserver
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
HEADER = struct.Struct("!6H")
QUESTION = struct.Struct("!2H")
RECORD = struct.Struct("!HHIH")
LENGTH = struct.Struct("!H")


def decode_name(message, offset):
    labels = []
    end = None
    for _ in range(128):
        length = message[offset]
        if length == 0:
            return ".".join(labels), end or offset + 1
        if length & 0xC0 == 0xC0:
            end = end or offset + 2
            offset = ((length & 0x3F) << 8) | message[offset + 1]
        else:
            labels.append(message[offset + 1:offset + 1 + length].decode("ascii"))
            offset += 1 + length
    raise ValueError("invalid DNS name")


def query(port, name, kind=1, *, tcp=False, source="127.0.0.1"):
    request_id = 1234
    labels = name.rstrip(".").encode("ascii").split(b".")
    question = b"".join(bytes([len(label)]) + label for label in labels) + b"\0"
    payload = HEADER.pack(request_id, 0x0100, 1, 0, 0, 0) + question + QUESTION.pack(kind, 1)
    with socket.socket(type=socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as sock:
        sock.settimeout(1)
        sock.bind((source, 0))
        sock.connect(("127.0.0.1", port))
        if tcp:
            sock.sendall(LENGTH.pack(len(payload)) + payload)
            with sock.makefile("rb") as stream:
                message = stream.read(LENGTH.unpack(stream.read(LENGTH.size))[0])
        else:
            sock.sendall(payload)
            message = sock.recv(4096)

    response_id, flags, questions, answers, _, _ = HEADER.unpack_from(message)
    if response_id != request_id or questions != 1 or not flags & 0x8000:
        raise ValueError("unexpected DNS response header")
    _, cursor = decode_name(message, HEADER.size)
    cursor += QUESTION.size
    records = []
    for _ in range(answers):
        _, cursor = decode_name(message, cursor)
        rtype, _, _, size = RECORD.unpack_from(message, cursor)
        cursor += RECORD.size
        if rtype == 1:
            records.append(socket.inet_ntoa(message[cursor:cursor + size]))
        elif rtype == 12:
            records.append(decode_name(message, cursor)[0])
        else:
            records.append(message[cursor:cursor + size])
        cursor += size
    return flags & 0xF, records


class FixtureHandler(socketserver.BaseRequestHandler):
    def handle(self):
        message, sock = self.request
        request_id = HEADER.unpack_from(message)[0]
        name, cursor = decode_name(message, HEADER.size)
        kind, _ = QUESTION.unpack_from(message, cursor)
        address = self.server.addresses.get(name)
        if address == "SERVFAIL":
            flags = 0x8182
            response = HEADER.pack(request_id, flags, 1, 0, 0, 0)
            sock.sendto(response + message[HEADER.size:cursor + QUESTION.size], self.client_address)
            return
        records = b""
        count = 0
        if address is not None and kind == 1 and not address.startswith("ptr:"):
            records = b"\xC0\x0C" + RECORD.pack(1, 1, 300, 4) + socket.inet_aton(address)
            count = 1
        elif address is not None and kind == 12 and address.startswith("ptr:"):
            target = address[4:].rstrip(".").encode("ascii").split(b".")
            rdata = b"".join(bytes([len(part)]) + part for part in target) + b"\0"
            records = b"\xC0\x0C" + RECORD.pack(12, 1, 300, len(rdata)) + rdata
            count = 1
        flags = 0x8180 if address is not None else 0x8183
        response = HEADER.pack(request_id, flags, 1, count, 0, 0)
        sock.sendto(response + message[HEADER.size:cursor + QUESTION.size] + records, self.client_address)


@contextlib.contextmanager
def upstream(addresses):
    with socketserver.UDPServer(("127.0.0.1", 0), FixtureHandler) as server:
        server.addresses = addresses
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield server.server_address[1]
        finally:
            server.shutdown()
            worker.join()


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class RoutingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        stack = contextlib.ExitStack()
        cls.addClassCleanup(stack.close)
        tree = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        shutil.copytree(ROOT / "mosdns", tree, dirs_exist_ok=True)
        (tree / "generated").mkdir()
        (tree / "state").mkdir()
        (tree / "generated/ptr-home.txt").write_text(
            "2.10.10.10.in-addr.arpa. 300 IN PTR wb.home.arpa.\n", encoding="ascii"
        )
        (tree / "lan-clients.txt").write_text("127.0.0.1/32\n", encoding="ascii")
        (tree / "lists/ru-domains.txt").write_text("domain:ru.test\n", encoding="ascii")
        (tree / "lists/geoip-ru.txt").write_text("198.18.0.0/15\n", encoding="ascii")
        (tree / "extra-block.txt").write_text("blocked.test\nallowed.test\n", encoding="ascii")
        (tree / "allow-domains.txt").write_text("allowed.test\nforced.test\nallow-threat.test\nallow-bad-ip.test\n", encoding="ascii")
        (tree / "force-block.txt").write_text("forced.test\n", encoding="ascii")
        (tree / "lists/threat-domains.txt").write_text("domain:malware.test\ndomain:allow-threat.test\n", encoding="ascii")
        (tree / "lists/threat-ips.txt").write_text("198.51.100.77/32\n", encoding="ascii")
        local = stack.enter_context(upstream({
            "ru.test": "192.0.2.10",
            "bad.ru.test": "10.0.0.1",
            "fail.ru.test": "SERVFAIL",
            "geo.test": "192.0.2.30",
        }))
        foreign = stack.enter_context(upstream({
            "world.test": "203.0.113.20",
            "bad.ru.test": "203.0.113.40",
            "fail.ru.test": "203.0.113.41",
            "geo.test": "198.18.0.20",
            "allowed.test": "203.0.113.50",
            "allow-threat.test": "203.0.113.60",
            "malware.test": "203.0.113.61",
            "bad-ip.test": "198.51.100.77",
            "allow-bad-ip.test": "198.51.100.77",
            "host.ad.test": "203.0.113.99",
        }))
        ad = stack.enter_context(upstream({
            "host.ad.test": "192.0.2.77",
            "98.10.10.10.in-addr.arpa": "ptr:ad98.ad.test.",
            "1.55.16.172.in-addr.arpa": "ptr:ad55.ad.test.",
        }))
        (tree / "ad-zones.txt").write_text(
            "ad.test\n98.10.10.10.in-addr.arpa\n55.16.172.in-addr.arpa\n", encoding="ascii"
        )
        for name, port in (("local", local), ("foreign", foreign), ("ad", ad)):
            (tree / f"conf.d/forward-{name}.yaml").write_text(
                f"plugins:\n  - tag: forward_{name}\n    type: forward\n    args:\n"
                f'      upstreams:\n        - addr: "127.0.0.1:{port}"\n', encoding="ascii"
            )
        cls.port = free_port()
        cls.api = free_port()
        while cls.api == cls.port:
            cls.api = free_port()
        config = (ROOT / "config.yaml").read_text(encoding="utf-8")
        dns_listener = 'listen: "0.0.0.0:53"'
        api_listener = 'http: "127.0.0.1:9099"'
        if config.count(dns_listener) != 2 or config.count(api_listener) != 1:
            raise RuntimeError("expected two DNS listeners and a loopback API in config.yaml")
        config = config.replace(dns_listener, f'listen: "127.0.0.1:{cls.port}"')
        config = config.replace(api_listener, f'http: "127.0.0.1:{cls.api}"')
        (tree / "config.yaml").write_text(config, encoding="utf-8")
        log_path = tree / "mosdns.log"
        with log_path.open("wb") as log:
            process = subprocess.Popen([cls.binary, "start", "-c", "config.yaml"], cwd=tree, stdout=log, stderr=log)
        stack.callback(cls.stop, process)
        for _ in range(30):
            if process.poll() is not None:
                break
            try:
                if query(cls.port, "probe.home.arpa") == (3, []):
                    return
            except OSError:
                pass
            time.sleep(0.1)
        raise RuntimeError(log_path.read_text(encoding="utf-8", errors="replace"))

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.terminate()
        process.wait(timeout=5)

    def test_local_zone_and_acl(self):
        self.assertEqual(query(self.port, "wb.home.arpa"), (0, ["10.10.10.2"]))
        self.assertEqual(query(self.port, "wb.home.arpa", tcp=True), (0, ["10.10.10.2"]))
        self.assertEqual(query(self.port, "wb.home.arpa", 28), (0, []))
        self.assertEqual(query(self.port, "missing.home.arpa"), (3, []))
        self.assertEqual(query(self.port, "2.10.10.10.in-addr.arpa", 12), (0, ["wb.home.arpa"]))
        self.assertEqual(query(self.port, "99.10.10.10.in-addr.arpa", 12), (3, []))
        self.assertEqual(query(self.port, "wb.home.arpa", source="127.0.0.2"), (5, []))

    def test_ad_forwarding(self):
        # прямая зона: AD-апстрим выигрывает у внешнего канала
        self.assertEqual(query(self.port, "host.ad.test"), (0, ["192.0.2.77"]))
        # имя в ad-зоне без записи на AD: NXDOMAIN от AD, наружу не уходит
        self.assertEqual(query(self.port, "missing.ad.test"), (3, []))
        # локальная PTR-запись приоритетнее ad-зоны
        self.assertEqual(query(self.port, "2.10.10.10.in-addr.arpa", 12), (0, ["wb.home.arpa"]))
        # промах локальной PTR в ad-зоне уходит на AD DNS
        self.assertEqual(query(self.port, "98.10.10.10.in-addr.arpa", 12), (0, ["ad98.ad.test"]))
        # обратная ad-зона вне ptr-nets (частная сеть) тоже уходит на AD DNS
        self.assertEqual(query(self.port, "1.55.16.172.in-addr.arpa", 12), (0, ["ad55.ad.test"]))

    def test_threat_feeds(self):
        self.assertEqual(query(self.port, "malware.test"), (3, []))
        self.assertEqual(query(self.port, "allow-threat.test"), (0, ["203.0.113.60"]))
        self.assertEqual(query(self.port, "bad-ip.test"), (3, []))
        self.assertEqual(query(self.port, "allow-bad-ip.test"), (0, ["198.51.100.77"]))

    def test_upstreams_filtering_and_cache(self):
        for name, expected in {
            "ru.test": "192.0.2.10",
            "world.test": "203.0.113.20",
            "bad.ru.test": "203.0.113.40",
            "fail.ru.test": "203.0.113.41",
            "geo.test": "192.0.2.30",
            "allowed.test": "203.0.113.50",
        }.items():
            with self.subTest(name=name):
                self.assertEqual(query(self.port, name), (0, [expected]))
        self.assertEqual(query(self.port, "blocked.test"), (3, []))
        self.assertEqual(query(self.port, "forced.test"), (3, []))
        self.assertEqual(query(self.port, "world.test"), (0, ["203.0.113.20"]))
        no_proxy = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with no_proxy.open(f"http://127.0.0.1:{self.api}/metrics", timeout=1) as response:
            metrics = response.read().decode("ascii")
        counter = re.search(r'^mosdns_cache_hit_total\{tag="cache_main"\} (\d+)$', metrics, re.MULTILINE)
        self.assertIsNotNone(counter)
        self.assertGreater(int(counter[1]), 0)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(f"Usage: {sys.argv[0]} /path/to/mosdns")
    RoutingTest.binary = Path(sys.argv.pop()).resolve(strict=True)
    unittest.main()
