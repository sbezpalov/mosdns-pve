"""Exercise the production DNS routing with a real mosdns and local upstreams."""

import contextlib
import errno
import json
import os
import random
import re
import runpy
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
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
HEADER = struct.Struct("!6H")
QUESTION = struct.Struct("!2H")
RECORD = struct.Struct("!HHIH")
LENGTH = struct.Struct("!H")
CACHE_DUMP = "state/public-cache.dump"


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


def query(port, name, kind=1, *, tcp=False, timeout=1):
    request_id = 1234
    labels = name.rstrip(".").encode("ascii").split(b".")
    question = b"".join(bytes([len(label)]) + label for label in labels) + b"\0"
    payload = HEADER.pack(request_id, 0x0100, 1, 0, 0, 0) + question + QUESTION.pack(kind, 1)
    with socket.socket(type=socket.SOCK_STREAM if tcp else socket.SOCK_DGRAM) as sock:
        sock.settimeout(timeout)
        sock.bind(("127.0.0.1", 0))
        # Before mosdns binds, a UDP client on the target port receives its own query.
        if sock.getsockname()[1] == port:
            raise OSError(errno.EADDRINUSE, "DNS probe bound the listener port")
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
    def reply(self, payload):
        with self.server.reply_lock:
            if not self.server.stopping:
                self.request[1].sendto(payload, self.client_address)

    def handle(self):
        message, _ = self.request
        request_id = HEADER.unpack_from(message)[0]
        name, cursor = decode_name(message, HEADER.size)
        kind, _ = QUESTION.unpack_from(message, cursor)
        address = self.server.addresses.get(name)
        if isinstance(address, tuple):
            delay, address = address
            time.sleep(delay)
        if address == "timeout":
            return
        if isinstance(address, int):
            flags = 0x8180 | address
            response = HEADER.pack(request_id, flags, 1, 0, 0, 0)
            self.reply(response + message[HEADER.size:cursor + QUESTION.size])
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
        self.reply(response + message[HEADER.size:cursor + QUESTION.size] + records)


@contextlib.contextmanager
def upstream(addresses):
    with socketserver.ThreadingUDPServer(("127.0.0.1", 0), FixtureHandler) as server:
        server.addresses = addresses
        server.reply_lock = threading.Lock()
        server.stopping = False
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield server.server_address[1]
        finally:
            with server.reply_lock:
                server.stopping = True
            server.shutdown()
            worker.join()


@contextlib.contextmanager
def reserve_router_ports():
    # TCP and UDP exclusions may cover different consecutive ranges on Windows.
    candidates = list(range(49152, 65536))
    random.shuffle(candidates)
    for dns_port in candidates:
        with contextlib.ExitStack() as sockets:
            udp = sockets.enter_context(socket.socket(type=socket.SOCK_DGRAM))
            tcp = sockets.enter_context(socket.socket())
            api = sockets.enter_context(socket.socket())
            try:
                udp.bind(("127.0.0.1", dns_port))
                tcp.bind(("127.0.0.1", dns_port))
            except OSError as error:
                # Port exclusions and availability can differ for UDP and TCP.
                if error.errno not in (errno.EACCES, errno.EADDRINUSE):
                    raise
                continue
            api.bind(("127.0.0.1", 0))
            yield dns_port, api.getsockname()[1]
            return
    raise RuntimeError("could not reserve a shared UDP/TCP DNS port on loopback")


def api_get(port, route):
    no_proxy = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with no_proxy.open(f"http://127.0.0.1:{port}{route}", timeout=1) as response:
        return response.read()


def write_foreign_upstreams(tree, doh, dot):
    relative = Path("conf.d") / "forward-foreign.yaml"
    endpoints = {"https": doh, "tls": dot}
    config, count = re.subn(
        r"(?m)^([ ]*)addr: (https|tls)://[^\n]+\n[ ]*dial_addr: [^\n]+",
        lambda match: f'{match[1]}addr: "127.0.0.1:{endpoints[match[2]]}"',
        (ROOT / "mosdns" / relative).read_text(encoding="utf-8"),
    )
    if count != 4:
        raise RuntimeError("expected the four default DoH/DoT upstreams")
    (tree / relative).write_text(config, encoding="utf-8")


@contextlib.contextmanager
def router(binary, tree, *, ports=None, ready_rcode=3, config=None):
    reservation = reserve_router_ports() if ports is None else contextlib.nullcontext(ports)
    with reservation as (port, api):
        if config is None:
            config = (ROOT / "config.yaml").read_text(encoding="utf-8")
        dns_listener = 'listen: "0.0.0.0:53"'
        api_listener = 'http: "127.0.0.1:9099"'
        if config.count(dns_listener) != 2 or config.count(api_listener) != 1:
            raise RuntimeError("expected two DNS listeners and a loopback API in config.yaml")
        config = config.replace(dns_listener, f'listen: "127.0.0.1:{port}"')
        config = config.replace(api_listener, f'http: "127.0.0.1:{api}"')
        (tree / "config.yaml").write_text(config, encoding="utf-8")
        subprocess.run(
            [sys.executable, "-B", ROOT / "vm/prepare-cache.py", tree, tree / "config.yaml", binary], check=True,
        )
    log_path = tree / "mosdns.log"
    with log_path.open("wb") as log:
        process = subprocess.Popen([binary, "start", "-c", "config.yaml"], cwd=tree, stdout=log, stderr=log)
    try:
        for _ in range(30):
            if process.poll() is not None:
                break
            try:
                ready = query(port, "probe.home.arpa") == (ready_rcode, [])
                if ready:
                    api_get(api, "/metrics")
            except OSError:
                ready = False
            if ready:
                yield port, api
                return
            time.sleep(0.1)
        raise RuntimeError(log_path.read_text(encoding="utf-8", errors="replace"))
    finally:
        if process.poll() is None:
            process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()


class ProbeTest(unittest.TestCase):
    def test_proxy_chain_rejects_tag_conflicts_before_mutation(self):
        build = runpy.run_path(str(ROOT / "vm/start-mosdns.py"))["proxy_chain"]
        for tag in ("forward_doh", "forward_dot", "forward_foreign", "direct_foreign",
                    "proxy_foreign", "seq_direct_foreign", "proxy_forward_doh", "proxy_forward_dot",
                    "seq_proxy_forward_doh", "seq_proxy_forward_dot"):
            with self.subTest(tag=tag):
                data = {"plugins": [
                    {"tag": tag, "type": "sequence", "args": []},
                    {"tag": "forward_doh", "type": "forward",
                     "args": {"upstreams": [{"addr": "https://dns.example/dns-query"}]}},
                    {"tag": "forward_dot", "type": "forward",
                     "args": {"upstreams": [{"addr": "tls://dns.example"}]}},
                    {"tag": "forward_foreign", "type": "fallback"},
                ]}
                original = json.dumps(data)
                with self.assertRaises(ValueError):
                    build(data, "192.0.2.10:1080", 800)
                self.assertEqual(json.dumps(data), original)

    def test_client_cannot_query_its_own_port(self):
        with patch.object(socket, "socket") as factory:
            client = factory.return_value.__enter__.return_value
            client.getsockname.return_value = ("127.0.0.1", 5353)
            with self.assertRaises(OSError) as failure:
                query(5353, "probe.home.arpa")
            self.assertEqual(failure.exception.errno, errno.EADDRINUSE)
            client.connect.assert_not_called()
            client.sendall.assert_not_called()


class RoutingTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        stack = contextlib.ExitStack()
        cls.addClassCleanup(stack.close)
        tree = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        cls.tree = tree
        shutil.copytree(ROOT / "mosdns", tree, dirs_exist_ok=True)
        (tree / "generated").mkdir()
        (tree / "state").mkdir()
        (tree / "generated/hosts-node.txt").write_text(
            "dns.home.arpa 10.10.10.54\nmosdns-2.home.arpa 10.10.10.54\n", encoding="ascii"
        )
        (tree / "generated/ptr-home.txt").write_text(
            "2.10.10.10.in-addr.arpa. 300 IN PTR wb.home.arpa.\n", encoding="ascii"
        )
        (tree / "generated/local-names.txt").write_text(
            "full:wb.home.arpa\nfull:dns.home.arpa\nfull:mosdns-2.home.arpa\nfull:_mqtt._tcp.home.arpa\n",
            encoding="ascii",
        )
        (tree / "hosts-override.txt").write_text("ha.world.test 10.10.10.3\n", encoding="ascii")
        stock_local_records = (tree / "local-records.txt").read_text(encoding="utf-8")
        (tree / "local-records.txt").write_text(
            stock_local_records + '\n_mqtt._tcp.home.arpa. 300 IN TXT "path=/"\n',
            encoding="utf-8",
        )
        (tree / "private-nets.txt").write_text("172.16.0.0/12\n", encoding="ascii")
        (tree / "lan-clients.txt").write_text("127.0.0.1/32\n", encoding="ascii")
        (tree / "lists/ru-domains.txt").write_text("domain:ru.test\n", encoding="ascii")
        (tree / "lists/geoip-ru.txt").write_text("198.18.0.0/15\n", encoding="ascii")
        (tree / "extra-block.txt").write_text("blocked.test\nallowed.test\nextra-allowed.test\nblocked.ad.test\n", encoding="ascii")
        (tree / "allow-domains.txt").write_text("allowed.test\nforced.test\nallow-threat.test\nallow-bad-ip.test\n", encoding="ascii")
        (tree / "extra-allow.txt").write_text("extra-allowed.test\n", encoding="ascii")
        (tree / "force-block.txt").write_text("forced.test\nforced.ad.test\n", encoding="ascii")
        (tree / "lists/threat-domains.txt").write_text("domain:malware.test\ndomain:allow-threat.test\n", encoding="ascii")
        (tree / "lists/threat-ips.txt").write_text("198.51.100.77/32\n", encoding="ascii")
        local = stack.enter_context(upstream({
            "ru.test": "192.0.2.10",
            "change-route.test": "192.0.2.15",
            "bad.ru.test": "10.0.0.1",
            "fail.ru.test": 2,
            "formerr.ru.test": 1,
            "geo.test": "192.0.2.30",
        }))
        foreign = stack.enter_context(upstream({
            "world.test": "203.0.113.20",
            "ru.test": "203.0.113.28",
            "change-route.test": "203.0.113.25",
            "bad.ru.test": "203.0.113.40",
            "fail.ru.test": "203.0.113.41",
            "formerr.ru.test": "203.0.113.42",
            "absent.ru.test": "203.0.113.43",
            "geo.test": "198.18.0.20",
            "allowed.test": "203.0.113.50",
            "extra-allowed.test": "203.0.113.51",
            "allow-threat.test": "203.0.113.60",
            "malware.test": "203.0.113.61",
            "bad-ip.test": "198.51.100.77",
            "allow-bad-ip.test": "198.51.100.77",
            "host.ad.test": "203.0.113.99",
            "primary-servfail.test": 2,
            "primary-refused.test": 5,
            "primary-no-aaaa.test": "192.0.2.90",
            "primary-timeout.test": "timeout",
        }))
        cls.foreign_port = foreign
        dot = stack.enter_context(upstream({
            "primary-servfail.test": "192.0.2.91",
            "primary-refused.test": "192.0.2.92",
            "primary-nxdomain.test": "192.0.2.93",
            "primary-timeout.test": "192.0.2.94",
        }))
        ad = stack.enter_context(upstream({
            "host.ad.test": "192.0.2.77",
            "blocked.ad.test": "192.0.2.78",
            "forced.ad.test": "192.0.2.79",
            "98.10.10.10.in-addr.arpa": "ptr:ad98.ad.test.",
            "1.55.16.172.in-addr.arpa": "ptr:ad55.ad.test.",
        }))
        router_up = stack.enter_context(upstream({
            "10.20.16.172.in-addr.arpa": "ptr:router10.local.",
        }))
        (tree / "ad-zones.txt").write_text(
            "ad.test\n98.10.10.10.in-addr.arpa\n55.16.172.in-addr.arpa\n", encoding="ascii"
        )
        for name, port in (("local", local), ("ad", ad), ("router", router_up)):
            (tree / f"conf.d/forward-{name}.yaml").write_text(
                f"plugins:\n  - tag: forward_{name}\n    type: forward\n    args:\n"
                f'      upstreams:\n        - addr: "127.0.0.1:{port}"\n', encoding="ascii"
            )
        write_foreign_upstreams(tree, foreign, dot)
        cls.port, cls.api = stack.enter_context(router(cls.binary, tree))

    @contextlib.contextmanager
    def restart_fixture(self):
        with tempfile.TemporaryDirectory() as path:
            tree = Path(path)
            shutil.copytree(self.tree, tree, dirs_exist_ok=True,
                            ignore=shutil.ignore_patterns("state", "config.yaml", "mosdns.log"))
            (tree / "state").mkdir()
            yield tree

    def cache_hits(self, api, tag="cache_main"):
        metrics = api_get(api, "/metrics").decode("ascii")
        counter = re.search(rf'^mosdns_cache_hit_total\{{tag="{re.escape(tag)}"\}} (\d+)$', metrics, re.MULTILINE)
        self.assertIsNotNone(counter)
        return int(counter[1])

    def lazy_cache_hits(self, api, tag="cache_main"):
        metrics = api_get(api, "/metrics").decode("ascii")
        counter = re.search(rf'^mosdns_cache_lazy_hit_total\{{tag="{re.escape(tag)}"\}} (\d+)$', metrics, re.MULTILINE)
        self.assertIsNotNone(counter)
        return int(counter[1])

    def test_hosts_priority(self):
        with self.restart_fixture() as tree:
            shutil.copyfile(ROOT / "tests/fixtures/hosts-priority.txt", tree / "hosts-override.txt")
            with router(self.binary, tree) as (port, _):
                self.assertEqual(query(port, "host.sub.demo.test"), (0, []))
                self.assertEqual(query(port, "host.sub.demo.test", 28),
                                 (0, [socket.inet_pton(socket.AF_INET6, "2001:db8::7")]))
                self.assertEqual(query(port, "child.host.sub.demo.test"), (0, ["192.0.2.8"]))
                self.assertEqual(query(port, "rx.sub.demo.test"), (0, ["192.0.2.5"]))
                self.assertEqual(query(port, "rx.demo.example"), (0, ["192.0.2.2"]))
                self.assertEqual(query(port, "ambiguous.demo.test"), (0, ["192.0.2.3"]))

    def test_local_zone_and_acl(self):
        self.assertEqual(query(self.port, "wb.home.arpa"), (0, ["10.10.10.2"]))
        self.assertEqual(query(self.port, "wb.home.arpa", tcp=True), (0, ["10.10.10.2"]))
        self.assertEqual(query(self.port, "wb.home.arpa", 28), (0, []))
        self.assertEqual(query(self.port, "missing.home.arpa"), (3, []))
        self.assertEqual(query(self.port, "missing.home.arpa", 28), (3, []))
        self.assertEqual(query(self.port, "dns.home.arpa"), (0, ["10.10.10.54"]))
        self.assertEqual(query(self.port, "mosdns-2.home.arpa"), (0, ["10.10.10.54"]))
        self.assertEqual(query(self.port, "ha.world.test"), (0, ["10.10.10.3"]))
        self.assertEqual(query(self.port, "world.test"), (0, ["203.0.113.20"]))
        self.assertEqual(query(self.port, "_mqtt._tcp.home.arpa", 16), (0, [b"\x06path=/"]))
        self.assertEqual(query(self.port, "10.20.16.172.in-addr.arpa", 12), (0, ["router10.local"]))
        self.assertEqual(query(self.port, "2.10.10.10.in-addr.arpa", 12), (0, ["wb.home.arpa"]))
        self.assertEqual(query(self.port, "99.10.10.10.in-addr.arpa", 12), (3, []))
        with self.restart_fixture() as tree:
            (tree / "lan-clients.txt").write_text("192.0.2.53/32\n", encoding="ascii")
            with router(self.binary, tree, ready_rcode=5) as (port, _):
                self.assertEqual(query(port, "wb.home.arpa"), (5, []))
                self.assertEqual(query(port, "wb.home.arpa", tcp=True), (5, []))

    def test_ad_forwarding(self):
        # прямая зона: AD-апстрим выигрывает у внешнего канала
        self.assertEqual(query(self.port, "host.ad.test"), (0, ["192.0.2.77"]))
        # AD-зона приоритетнее extra-block и force-block
        self.assertEqual(query(self.port, "blocked.ad.test"), (0, ["192.0.2.78"]))
        self.assertEqual(query(self.port, "forced.ad.test"), (0, ["192.0.2.79"]))
        # имя в ad-зоне без записи на AD: NXDOMAIN от AD, наружу не уходит
        self.assertEqual(query(self.port, "missing.ad.test"), (3, []))
        # локальная PTR-запись приоритетнее ad-зоны
        self.assertEqual(query(self.port, "2.10.10.10.in-addr.arpa", 12), (0, ["wb.home.arpa"]))
        # промах локальной PTR в ad-зоне уходит на AD DNS
        self.assertEqual(query(self.port, "98.10.10.10.in-addr.arpa", 12), (0, ["ad98.ad.test"]))
        # обратная ad-зона вне ptr-nets (частная сеть) тоже уходит на AD DNS
        self.assertEqual(query(self.port, "1.55.16.172.in-addr.arpa", 12), (0, ["ad55.ad.test"]))

    @unittest.skipUnless(shutil.which("sh"), "Zabbix collector needs POSIX sh")
    def test_zabbix_socks5(self):
        with self.restart_fixture() as tree, socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            port = listener.getsockname()[1]
            policy = tree / "conf.d/dns-proxy.conf"
            route = tree / "conf.d/forward-foreign.yaml"
            route.write_text("""plugins:
  - tag: forward_doh
    type: forward
    args:
      upstreams:
        - addr: https://first.invalid/dns-query
          dial_addr: 192.0.2.1
        - addr: https://second.invalid/dns-query
          dial_addr: 192.0.2.2:8443
""", encoding="ascii")
            env = dict(os.environ, MOSDNS_DIR=tree.as_posix(), MOSDNS_LIB_DIR=(ROOT / "vm").as_posix(),
                       MOSDNS_BIN=self.binary.as_posix())

            def check(expected):
                result = subprocess.run(["sh", "zabbix/libexec/mosdns-metrics.sh", "socks5"],
                                        env=env, cwd=ROOT, capture_output=True, text=True,
                                        timeout=9, check=True)
                self.assertEqual((result.stdout.strip(), result.stderr), (str(expected), ""))

            # A broken configuration directory must not silence automatic alerts.
            conf = tree / "conf.d"
            other = tree / "conf.saved"
            conf.rename(other)
            check(2)  # Docker sidecar without the VM configuration directory.
            conf.touch()
            check(3)
            conf.unlink()
            other.rename(conf)
            check(2)
            policy.write_text("DNS_PROXY_MODE=direct\n", encoding="ascii")
            check(2)
            policy.write_text("DNS_PROXY_MODE=proxy-fallback\n", encoding="ascii")
            check(3)
            policy.write_text(f"DNS_PROXY_MODE=proxy-fallback\nDNS_PROXY_ADDR=127.0.0.1:{port}\n",
                              encoding="ascii")
            # Malformed endpoints must not silently turn into a valid HTTPS target.
            original = route.read_text(encoding="ascii")
            valid = {"tag": "forward_doh", "type": "forward", "args": {"upstreams": [
                {"addr": "https://first.invalid/dns-query", "dial_addr": "192.0.2.1"},
            ]}}
            for plugins in ([valid, valid], [{**valid, "type": "sequence"}]):
                with self.subTest(types=[item["type"] for item in plugins]):
                    route.write_text(json.dumps({"plugins": plugins}), encoding="ascii")
                    check(3)
            for addr, dial in (("first.invalid", "192.0.2.1:0"), ("first.invalid:0", "192.0.2.1"),
                               ("first.invalid:", "192.0.2.1"), ("first.invalid", "192.0.2.1:"),
                               ("first.invalid", "192.0.2.1/path")):
                upstream = {"addr": f"https://{addr}/dns-query", "dial_addr": dial}
                plugin = {"tag": "forward_doh", "type": "forward", "args": {"upstreams": [upstream]}}
                route.write_text(json.dumps({"plugins": [plugin]}), encoding="ascii")
                check(3)
            route.write_text(original, encoding="ascii")
            check(0)
            listener.listen()
            listener.settimeout(6)
            received = []

            def serve():
                for reply in (None, b"\x05\x00\x00\x01", b"\x05\x05\x00\x01",
                              b"\x05\x00\x00\x01" + bytes(6)):
                    conn, _ = listener.accept()
                    with conn, conn.makefile("rb") as stream:
                        conn.settimeout(3)
                        received.append(stream.read(3))
                        if reply is None:
                            conn.sendall(b"\x05\xff")
                            continue
                        conn.sendall(b"\x05\x00")
                        received.append(stream.read(10))
                        conn.sendall(reply)

            thread = threading.Thread(target=serve, daemon=True)
            thread.start()
            check(0)  # Rejected authentication and truncated CONNECT reply.
            check(1)  # First resolver refused, second reachable.
            thread.join(3)
            self.assertFalse(thread.is_alive())
            greeting = b"\x05\x01\x00"
            prefix = greeting + b"\x01\xc0\x00\x02"
            self.assertEqual(received, [greeting, greeting, prefix + b"\x02\x20\xfb",
                                        greeting, prefix + b"\x01\x01\xbb", greeting, prefix + b"\x02\x20\xfb"])

    def test_proxy_fallback(self):
        helper = runpy.run_path(str(ROOT / "vm/start-mosdns.py"))
        with self.restart_fixture() as tree:
            rel = "conf.d/forward-foreign.yaml"
            shutil.copyfile(ROOT / "mosdns" / rel, tree / rel)
            policy = tree / "conf.d/dns-proxy.conf"
            data = {"include": [rel]}
            prepare = helper["prepare_proxy"]
            prepare(self.binary, tree, data, tree, None)
            self.assertEqual(data["include"], [rel])
            base = "DNS_PROXY_MODE=proxy-fallback\nDNS_PROXY_ADDR=192.0.2.10:1080\n"
            for invalid in (base + base, base.replace("1080", "65536"), base.replace("192.0.2.10", "host"),
                            base + "DNS_PROXY_THRESHOLD_MS=0", base + "DNS_PROXY_THRESHOLD_MS=5001"):
                policy.write_text(invalid, encoding="ascii")
                with self.assertRaises(ValueError):
                    prepare(self.binary, tree, data, tree, None)
            policy.write_text(base, encoding="ascii")
            prepare(self.binary, tree, data, tree, None)
            target = Path(data["include"][0])
            self.assertEqual(target, tree / "foreign.json")
            scalar = {"include": f"before.yaml,{rel},after.yaml"}
            stage = tree / "scalar"
            stage.mkdir()
            prepare(self.binary, tree, scalar, stage, None)
            self.assertEqual(scalar["include"], ["before.yaml", str(stage / "foreign.json"), "after.yaml"])
            self.assertEqual(json.loads((stage / "foreign.json").read_bytes()), json.loads(target.read_bytes()))
            with self.assertRaisesRegex(ValueError, "один include"):
                prepare(self.binary, tree, {"include": f"{rel},{rel}"}, stage, None)
            config = (ROOT / "config.yaml").read_text(encoding="utf-8").replace(rel, target.name)
            with router(self.binary, tree, config=config):
                pass
            inline = json.loads(target.read_bytes())
            groups = {p["tag"]: p["args"] for p in inline["plugins"]}
            self.assertEqual(groups["forward_foreign"], {
                "primary": "seq_direct_foreign", "secondary": "proxy_foreign", "threshold": 800})
            for name in ("forward_doh", "forward_dot"):
                self.assertNotIn("socks5", groups[name])
                self.assertEqual(groups["proxy_" + name], {**groups[name], "socks5": "192.0.2.10:1080"})
            original = tree / "original.json"
            subprocess.run([self.binary, "config", "conv", "-i", tree / rel, "-o", original], check=True)
            inline = json.loads(original.read_bytes())
            policy.write_text(base + "DNS_PROXY_THRESHOLD_MS=650", encoding="ascii")
            prepare(self.binary, tree, inline, tree, None)
            self.assertEqual(inline["plugins"][-1]["args"]["threshold"], 650)

    def test_ads_exception_syntax(self):
        import runpy
        validate = runpy.run_path(str(ROOT / "vm/start-mosdns.py"))["validate_ads_exceptions"]
        with self.restart_fixture() as tree:
            path = tree / "ads-exceptions.txt"
            path.write_text("# comment\nfull:metrika.yandex.ru # work\n", encoding="ascii")
            validate(path)
            for rule in ("yandex.ru", "domain:yandex.ru", "regexp:.*", "full:*.ru", "full:x..ru", "full:ru"):
                path.write_text(rule, encoding="ascii")
                with self.assertRaises(ValueError, msg=rule):
                    validate(path)

    def test_ads_modes_keep_security_and_manual_rules(self):
        ui, counter = "metrika.yandex.ru", "mc.yandex.ru"
        manual = ["blocked.test", "forced.test"]
        threats = ["malware.test", "bad-ip.test"]
        names = [ui, counter, "sub." + ui] + manual + threats
        answers = dict.fromkeys(names, "203.0.113.20")
        answers["bad-ip.test"] = "198.51.100.77"
        for mode in ("stock", "except", "off"):
            with self.subTest(mode=mode), self.restart_fixture() as tree, upstream(answers) as up:
                write_foreign_upstreams(tree, up, up)
                ads = "# ADS_FILTER=off\n" if mode == "off" else "".join(
                    f"domain:{name}\n" for name in [ui, counter] + manual + threats)
                (tree / "lists/ads-domains.txt").write_text(ads, encoding="ascii")
                exceptions = [] if mode == "stock" else [ui] + manual + threats
                (tree / "ads-exceptions.txt").write_text(
                    "".join(f"full:{name}\n" for name in exceptions), encoding="ascii")
                with router(self.binary, tree) as (port, _):
                    for tcp in (False, True, False, True):
                        for name in names:
                            allowed = (mode == "off" and name in names[:3]) or (mode == "except" and name == ui)
                            expected = (0, [answers[name]]) if allowed else (3, [])
                            self.assertEqual(query(port, name, tcp=tcp), expected, (name, tcp))

    def test_ad_ptr_unreachable_returns_servfail(self):
        with socket.socket(type=socket.SOCK_DGRAM) as closed_udp:
            closed_udp.bind(("127.0.0.1", 0))
            dead_port = closed_udp.getsockname()[1]
        with self.restart_fixture() as tree:
            (tree / "conf.d/forward-ad.yaml").write_text(
                "plugins:\n  - tag: forward_ad\n    type: forward\n    args:\n"
                f'      upstreams:\n        - addr: "127.0.0.1:{dead_port}"\n',
                encoding="ascii",
            )
            with router(self.binary, tree) as (port, _):
                self.assertEqual(query(port, "98.10.10.10.in-addr.arpa", 12, timeout=8), (2, []))
                self.assertEqual(query(port, "1.55.16.172.in-addr.arpa", 12, timeout=8), (2, []))
                self.assertEqual(query(port, "99.10.10.10.in-addr.arpa", 12, timeout=3), (3, []))

    def test_threat_feeds(self):
        self.assertEqual(query(self.port, "malware.test"), (3, []))
        self.assertEqual(query(self.port, "allow-threat.test"), (0, ["203.0.113.60"]))
        self.assertEqual(query(self.port, "bad-ip.test"), (3, []))
        self.assertEqual(query(self.port, "allow-bad-ip.test"), (0, ["198.51.100.77"]))

    def test_changed_threat_ips_apply_to_cached_responses(self):
        with self.restart_fixture() as tree:
            rules = tree / "lists/threat-ips.txt"
            rules.write_text("", encoding="ascii")
            with router(self.binary, tree) as (port, api):
                self.assertEqual(query(port, "bad-ip.test"), (0, ["198.51.100.77"]))
                saved_cache = api_get(api, "/plugins/cache_main/dump")
            (tree / CACHE_DUMP).write_bytes(saved_cache)
            rules.write_text("198.51.100.77/32\n", encoding="ascii")
            with router(self.binary, tree, ports=(port, api)):
                self.assertEqual(query(port, "bad-ip.test"), (3, []))
                self.assertEqual(self.cache_hits(api), 1)
                saved_cache = api_get(api, "/plugins/cache_main/dump")
            (tree / CACHE_DUMP).write_bytes(saved_cache)
            rules.write_text("", encoding="ascii")
            with router(self.binary, tree, ports=(port, api)):
                self.assertEqual(query(port, "bad-ip.test"), (0, ["198.51.100.77"]))
                self.assertEqual(self.cache_hits(api), 1)

    def test_ad_zone_ignores_cached_public_responses(self):
        with self.restart_fixture() as tree:
            zones = tree / "ad-zones.txt"
            zones.write_text("", encoding="ascii")
            with router(self.binary, tree) as (port, api):
                self.assertEqual(query(port, "host.ad.test"), (0, ["203.0.113.99"]))
                saved_cache = api_get(api, "/plugins/cache_main/dump")
            (tree / CACHE_DUMP).write_bytes(saved_cache)
            zones.write_text("ad.test\n", encoding="ascii")
            with router(self.binary, tree, ports=(port, api)):
                self.assertEqual(query(port, "host.ad.test"), (0, ["192.0.2.77"]))
                self.assertEqual(self.cache_hits(api), 0)

    def test_changed_routes_invalidate_persisted_cache(self):
        local_config = (self.tree / "conf.d/forward-local.yaml").read_text(encoding="utf-8")
        changed_upstream = re.sub(r"127\.0\.0\.1:\d+", f"127.0.0.1:{self.foreign_port}", local_config)
        for relative, before, after, name, old_answer, new_answer in (
            ("extra-ru.txt", "", "change-route.test\n", "change-route.test", "203.0.113.25", "192.0.2.15"),
            ("lists/ru-domains.txt", "change-route.test\n", "", "change-route.test", "192.0.2.15", "203.0.113.25"),
            ("lists/geoip-ru.txt", "", "198.18.0.0/15\n", "geo.test", "198.18.0.20", "192.0.2.30"),
            ("conf.d/forward-local.yaml", local_config, changed_upstream, "ru.test", "192.0.2.10", "203.0.113.28"),
        ):
            with self.subTest(file=relative), self.restart_fixture() as tree:
                rules = tree / relative
                rules.write_text(before, encoding="ascii")
                with router(self.binary, tree) as (port, api):
                    self.assertEqual(query(port, name), (0, [old_answer]))
                    saved_cache = api_get(api, "/plugins/cache_main/dump")
                (tree / CACHE_DUMP).write_bytes(saved_cache)
                rules.write_text(after, encoding="ascii")
                with router(self.binary, tree, ports=(port, api)):
                    response = query(port, name)
                    self.assertEqual((response, self.cache_hits(api)), ((0, [new_answer]), 0))
                    self.assertEqual(query(port, name), (0, [new_answer]))
                    self.assertEqual(self.cache_hits(api), 1)

    def test_changed_nested_include_invalidates_persisted_cache(self):
        with self.restart_fixture() as tree:
            local_config = tree / "conf.d/forward-local.yaml"
            nested = tree / "local upstream.yaml"
            old_config = local_config.read_text(encoding="utf-8")
            nested.write_text(old_config, encoding="utf-8")
            local_config.write_text('include: ["local upstream.yaml"]\n', encoding="utf-8")

            with router(self.binary, tree) as (port, api):
                self.assertEqual(query(port, "ru.test"), (0, ["192.0.2.10"]))
                saved_cache = api_get(api, "/plugins/cache_main/dump")
            (tree / CACHE_DUMP).write_bytes(saved_cache)

            with router(self.binary, tree, ports=(port, api)):
                response = query(port, "ru.test")
                self.assertEqual((response, self.cache_hits(api)), ((0, ["192.0.2.10"]), 1))
            (tree / CACHE_DUMP).write_bytes(saved_cache)

            changed = re.sub(r"127\.0\.0\.1:\d+", f"127.0.0.1:{self.foreign_port}", old_config)
            nested.write_text(changed, encoding="utf-8")
            with router(self.binary, tree, ports=(port, api)):
                response = query(port, "ru.test")
                self.assertEqual((response, self.cache_hits(api)), ((0, ["203.0.113.28"]), 0))

    def test_custom_route_lists_invalidate_persisted_cache(self):
        default = (ROOT / "config.yaml").read_text(encoding="utf-8")
        custom_domains = default.replace(
            "        - extra-ru.txt\n", "      sets: [extra_local_domains]\n",
        ).replace("seq_public_cached", "custom_public_cached").replace("seq_public_resolve", "custom_public_resolver")
        custom_geoip = default.replace("        - lists/geoip-ru.txt\n", '        - "geo custom.txt"\n')
        inline_geoip = default.replace("resp_ip $geoip_ru", "resp_ip &extra-geo.txt")
        jump_config = re.sub(
            r"(  - tag: seq_public_resolve\n    type: sequence\n    args:\n).*?(\n  # ---------- главная цепочка)",
            r"\g<1>      - exec: $cache_main\n      - matches: has_resp\n"
            r"        exec: accept\n      - exec: return\n\g<2>", default, flags=re.DOTALL,
        ).replace(
            "      - exec: $seq_public_resolve\n",
            "      - exec: jump seq_public_resolve\n"
            "      - matches: qname &jump-domains.txt\n        exec: $forward_local\n"
            '      - matches: "!has_resp"\n        exec: $forward_foreign\n',
        )
        goto_config = re.sub(
            r"(  - tag: seq_public_resolve\n    type: sequence\n    args:\n).*?(\n  # ---------- главная цепочка)",
            r"\g<1>      - exec: $cache_main\n      - matches: has_resp\n"
            r"        exec: accept\n"
            r"      - matches: mark 1\n        exec: $forward_local\n"
            r'      - matches: "!has_resp"\n        exec: $forward_foreign\n'
            r"  - tag: seq_goto_entry\n    type: sequence\n    args:\n"
            r"      - matches: qname &goto-domains.txt\n        exec: mark 1\n"
            r"      - exec: goto seq_public_resolve\n\g<2>", default, flags=re.DOTALL,
        ).replace(
            "      - exec: $seq_public_resolve\n",
            "      - exec: $seq_goto_entry\n",
        )

        call_config = goto_config.replace("goto seq_public_resolve", "$seq_public_resolve").replace(
            "goto-domains.txt", "call-domains.txt",
        )
        fallback_config = default.replace(
            "      - exec: $seq_public_resolve\n",
            "      - matches: qname &before-fallback.txt\n        exec: mark 1\n"
            "      - exec: $seq_public_resolve\n",
        )
        helper_config = default.replace(
            "  - tag: main\n",
            "  - tag: classify\n    type: sequence\n    args:\n"
            "      - matches: qname &classify.txt\n        exec: mark 1\n"
            "  - tag: main\n",
        ).replace(
            "      - exec: $seq_public_resolve\n",
            "      - matches: qname &enabled.txt\n        exec: $classify\n"
            "      - exec: $seq_public_resolve\n",
        )
        for config, relative, name, rule, before, after in (
            (custom_domains, "local domains.txt", "change-route.test", "change-route.test\n",
             "203.0.113.25", "192.0.2.15"),
            (custom_geoip, "geo custom.txt", "geo.test", "198.18.0.0/15\n", "198.18.0.20", "192.0.2.30"),
            (inline_geoip, "extra-geo.txt", "geo.test", "198.18.0.0/15\n", "198.18.0.20", "192.0.2.30"),
            (jump_config, "jump-domains.txt", "change-route.test", "change-route.test\n",
             "203.0.113.25", "192.0.2.15"),
            (goto_config, "goto-domains.txt", "change-route.test", "change-route.test\n",
             "203.0.113.25", "192.0.2.15"),
            (call_config, "call-domains.txt", "change-route.test", "change-route.test\n",
             "203.0.113.25", "192.0.2.15"),
            (fallback_config, "before-fallback.txt", "change-route.test", "change-route.test\n",
             "203.0.113.25", "192.0.2.15"),
            (helper_config, "classify.txt", "change-route.test", "change-route.test\n",
             "203.0.113.25", "192.0.2.15"),
            (helper_config, "enabled.txt", "change-route.test", "change-route.test\n",
             "203.0.113.25", "192.0.2.15"),
        ):
            with self.subTest(file=relative), self.restart_fixture() as tree:
                local_config = tree / "conf.d/forward-local.yaml"
                with local_config.open("a", encoding="utf-8") as stream:
                    stream.write(
                        '  - tag: extra_local_domains\n    type: domain_set\n    args: {files: ["local domains.txt"]}\n'
                    )
                (tree / "local domains.txt").touch()
                if config == helper_config:
                    for path in ("classify.txt", "enabled.txt"):
                        (tree / path).write_text(rule, encoding="ascii")
                rules = tree / relative
                rules.write_text("", encoding="utf-8")
                with router(self.binary, tree, config=config) as (port, api):
                    self.assertEqual(query(port, name), (0, [before]))
                    dump = api_get(api, "/plugins/cache_main/dump")
                (tree / CACHE_DUMP).write_bytes(dump)
                rules.write_text(rule, encoding="utf-8")
                with router(self.binary, tree, ports=(port, api), config=config):
                    response = query(port, name)
                    self.assertEqual((response, self.cache_hits(api)), ((0, [after]), 0))

    def test_cache_uses_checked_config_snapshot(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            state = root / "state"
            state.mkdir()
            config = root / "config.yaml"
            config.write_text("log: {level: info}\n", encoding="utf-8")
            command = [sys.executable, "-B", ROOT / "vm/prepare-cache.py", root]
            subprocess.run([*command, config, self.binary], check=True)
            stamp = state / "cache-routes.sha256"
            original_stamp = stamp.read_bytes()
            cache = root / CACHE_DUMP
            cache.write_bytes(b"fixture cache")

            snapshot = root / "checked-config.yaml"
            shutil.copyfile(config, snapshot)
            config.write_text("log: {level: debug}\n", encoding="utf-8")
            subprocess.run([*command, snapshot, self.binary], check=True)
            self.assertEqual(stamp.read_bytes(), original_stamp)
            self.assertEqual(cache.read_bytes(), b"fixture cache")

            subprocess.run([*command, config, self.binary], check=True)
            self.assertNotEqual(stamp.read_bytes(), original_stamp)
            self.assertFalse(cache.exists())

            cache.write_bytes(b"fixture cache")
            config.write_text('include: ["missing.yaml"]\n', encoding="utf-8")
            subprocess.run([*command, config, self.binary], check=True)
            self.assertFalse(stamp.exists())
            self.assertFalse(cache.exists())

    def test_foreign_fallback(self):
        for name, expected in {
            "primary-servfail.test": (0, ["192.0.2.91"]),
            "primary-refused.test": (0, ["192.0.2.92"]),
            "primary-nxdomain.test": (3, []),
            "primary-timeout.test": (0, ["192.0.2.94"]),
        }.items():
            with self.subTest(name=name):
                self.assertEqual(query(self.port, name, timeout=3), expected)
        self.assertEqual(query(self.port, "primary-no-aaaa.test", 28), (0, []))

    def test_secondary_dns_error_does_not_hide_valid_primary(self):
        name = "secondary-error.test"
        failure = "all-resolvers-fail.test"
        absent = "secondary-nxdomain.test"
        empty = "secondary-no-aaaa.test"
        slow_local = "foreign-failure.ru.test"
        doh_answers = {name: (1.7, "192.0.2.95"), failure: 5, absent: 2, empty: 2, slow_local: 5}
        dot_answers = {name: 2, failure: 2, absent: 3, empty: "192.0.2.96", slow_local: 2}
        with self.restart_fixture() as tree, contextlib.ExitStack() as stack:
            doh = stack.enter_context(upstream(doh_answers))
            dot = stack.enter_context(upstream(dot_answers))
            local = stack.enter_context(upstream({slow_local: (1.2, "192.0.2.98")}))
            (tree / "conf.d/forward-local.yaml").write_text(
                "plugins:\n  - tag: forward_local\n    type: forward\n"
                f'    args: {{upstreams: [{{addr: "127.0.0.1:{local}"}}]}}\n',
                encoding="utf-8",
            )
            write_foreign_upstreams(tree, doh, dot)
            with router(self.binary, tree) as (port, api):
                self.assertEqual(query(port, failure, timeout=3), (2, []))
                recovery_deadline = time.monotonic() + 5.05
                doh_answers[failure] = "192.0.2.97"
                self.assertEqual(query(port, failure, timeout=3), (2, []))
                self.assertEqual(self.cache_hits(api, "cache_servfail"), 1)
                self.assertEqual(self.cache_hits(api), 0)
                self.assertEqual(query(port, absent, timeout=3), (3, []))
                self.assertEqual(query(port, empty, 28, timeout=3), (0, []))
                self.assertEqual(query(port, slow_local, timeout=3), (0, ["192.0.2.98"]))
                self.assertEqual(query(port, name, timeout=4), (0, ["192.0.2.95"]))
                self.assertEqual(query(port, name, timeout=3), (0, ["192.0.2.95"]))
                self.assertEqual(self.cache_hits(api), 1)
                time.sleep(max(0, recovery_deadline - time.monotonic()))
                self.assertEqual(query(port, failure, timeout=3), (0, ["192.0.2.97"]))
                self.assertEqual(self.cache_hits(api, "cache_servfail"), 1)

    def test_lazy_cache_survives_upstream_outage(self):
        doh_answers = {"lazy.test": "192.0.2.88"}
        dot_answers = {"lazy.test": "192.0.2.88"}
        config = (ROOT / "config.yaml").read_text(encoding="utf-8").replace("ttl 60-86400", "ttl 1-1")
        with self.restart_fixture() as tree, contextlib.ExitStack() as stack:
            doh = stack.enter_context(upstream(doh_answers))
            dot = stack.enter_context(upstream(dot_answers))
            write_foreign_upstreams(tree, doh, dot)
            with router(self.binary, tree, config=config) as (port, api):
                self.assertEqual(query(port, "lazy.test", timeout=3), (0, ["192.0.2.88"]))
                time.sleep(1.2)
                doh_answers["lazy.test"] = 2
                dot_answers["lazy.test"] = 2
                self.assertEqual(query(port, "lazy.test", timeout=3), (0, ["192.0.2.88"]))
                time.sleep(0.5)
                self.assertEqual(query(port, "lazy.test", timeout=3), (0, ["192.0.2.88"]))
                # mosdns counts stale replies in both counters, not two independent sets.
                self.assertEqual((self.cache_hits(api), self.lazy_cache_hits(api)), (2, 2))
                doh_answers["lazy.test"] = "192.0.2.89"
                # The previous lazy refresh may still be in flight when DoH recovers.
                deadline = time.monotonic() + 5
                while True:
                    answer = query(port, "lazy.test", timeout=3)
                    if answer == (0, ["192.0.2.89"]):
                        break
                    self.assertEqual(answer, (0, ["192.0.2.88"]))
                    self.assertLess(time.monotonic(), deadline, "lazy cache did not refresh")
                    time.sleep(0.1)

    def test_upstreams_filtering_and_cache(self):
        for name, expected in {
            "ru.test": "192.0.2.10",
            "world.test": "203.0.113.20",
            "bad.ru.test": "203.0.113.40",
            "fail.ru.test": "203.0.113.41",
            "formerr.ru.test": "203.0.113.42",
            "geo.test": "192.0.2.30",
            "allowed.test": "203.0.113.50",
            "extra-allowed.test": "203.0.113.51",
        }.items():
            with self.subTest(name=name):
                self.assertEqual(query(self.port, name), (0, [expected]))
        self.assertEqual(query(self.port, "blocked.test"), (3, []))
        self.assertEqual(query(self.port, "forced.test"), (3, []))
        self.assertEqual(query(self.port, "absent.ru.test"), (3, []))
        self.assertEqual(query(self.port, "world.test"), (0, ["203.0.113.20"]))
        self.assertGreater(self.cache_hits(self.api), 0)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(f"Usage: {sys.argv[0]} /path/to/mosdns")
    RoutingTest.binary = Path(sys.argv.pop()).resolve(strict=True)
    unittest.main()
