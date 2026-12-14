#!/usr/bin/env python3
"""Unified stdlib helper for mosdns-pve runtime, lists, and installers."""

from __future__ import annotations

import argparse
import base64
import hashlib
import ipaddress
import json
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile
import zlib
from pathlib import Path, PurePosixPath


SERVER_TRANSPORTS = {
    "udp_server": "udp",
    "tcp_server": "tcp",
    "http_server": "tcp",
    "quic_server": "udp",
}

_LABEL_RE = re.compile(r"^[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?$")
_ADGUARD_BLOCK_RE = re.compile(r"^\|\|([A-Za-z0-9._-]+)\^(\$important)?[ \t]*$")
_ADGUARD_ALLOW_RE = re.compile(r"^@@\|\|([A-Za-z0-9._-]+)\^(\$important)?[ \t]*$")
_PLAIN_DOMAIN_RE = re.compile(r"^([A-Za-z0-9][A-Za-z0-9._-]*\.[A-Za-z0-9-]+)[ \t]*$")
_HOSTS_LINE_RE = re.compile(
    r"^(?:0\.0\.0\.0|127\.0\.0\.1)[ \t]+([A-Za-z0-9._-]+)[ \t]*(?:#.*)?$"
)
_HOSTS_SKIP = frozenset(
    {
        "localhost",
        "localhost.localdomain",
        "local",
        "0.0.0.0",
        "broadcasthost",
        "ip6-localhost",
        "ip6-loopback",
    }
)
_DNS_LAN_RE = re.compile(r"^((?:#lan: )?dns\.lan[ \t]+)[0-9.]+(.*)$")
_GW_RE = re.compile(r"^((?:#lan: )?gw\.(?:home\.arpa|lan)[ \t]+)[0-9.]+(.*)$")
_DNS_HOME_RE = re.compile(r"^(?:full:)?dns\.home\.arpa\.?$", re.IGNORECASE)
_SHA256_LINE_RE = re.compile(r"^([0-9a-f]{64})  (.+)$")


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        while True:
            chunk = stream.read(65536)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def cmd_release_pin(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py release-pin")
    parser.add_argument("manifest", type=Path)
    parser.add_argument("asset")
    args = parser.parse_args(argv)
    version = None
    digests = {}
    try:
        for number, line in enumerate(args.manifest.read_text(encoding="utf-8").splitlines(), 1):
            if line.startswith("# MOSDNS_VERSION="):
                tag = line.partition("=")[2]
                if version is not None or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
                    raise ValueError(f"строка {number}: неверная или повторная версия mosdns")
                version = tag
            elif line.strip() and not line.startswith("#"):
                match = re.fullmatch(r"([0-9a-f]{64})[ \t]+(mosdns-[a-z0-9_-]+\.zip)", line)
                if not match or match[2] in digests:
                    raise ValueError(f"строка {number}: неверная или повторная запись SHA-256")
                digests[match[2]] = match[1]
        if not version or args.asset not in digests:
            raise ValueError(f"нет версии или SHA-256 для {args.asset}")
    except (OSError, ValueError) as error:
        print(f"ОШИБКА: {args.manifest}: {error}", file=sys.stderr)
        return 1
    print(version, digests[args.asset])
    return 0


def cmd_extract_release(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py extract-release")
    parser.add_argument("archive", type=Path)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--sha256")
    parser.add_argument("--license", type=Path)
    args = parser.parse_args(argv)
    name = args.binary.name
    if name not in ("mosdns", "mosdns.exe"):
        parser.error("ожидается mosdns или mosdns.exe")
    try:
        if args.sha256 is not None:
            actual = _sha256_file(args.archive)
            if actual != args.sha256:
                raise ValueError(f"SHA-256 архива не совпадает: {actual}")
        with zipfile.ZipFile(args.archive) as release:
            outputs = {name: args.binary}
            if args.license and "LICENSE" in release.namelist():
                outputs["LICENSE"] = args.license
            selected = []
            for filename, target in outputs.items():
                matches = [item for item in release.infolist() if item.filename == filename]
                if len(matches) != 1:
                    raise ValueError(f"в ZIP требуется ровно одна запись {filename}")
                item = matches[0]
                kind = stat.S_IFMT(item.external_attr >> 16)
                if item.orig_filename != filename or kind not in (0, stat.S_IFREG) or item.external_attr & 0x10:
                    raise ValueError(f"{filename}: требуется обычный файл")
                if not 0 < item.file_size <= 64 * 1024 * 1024:
                    raise ValueError(f"{filename}: пустой файл или размер больше 64 МиБ")
                selected.append((item, target))
            for item, target in selected:
                target.parent.mkdir(parents=True, exist_ok=True)
                with release.open(item) as source, target.open("xb") as output:
                    shutil.copyfileobj(source, output)
                target.chmod(0o755 if target == args.binary else 0o644)
    except (OSError, ValueError, EOFError, RuntimeError, zipfile.BadZipFile, zlib.error) as error:
        print(f"ОШИБКА: {error}", file=sys.stderr)
        return 1
    return 0


def cmd_extract_tar(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py extract-tar")
    parser.add_argument("archive")
    parser.add_argument("dest")
    parser.add_argument("--max-members", type=int, default=5000)
    parser.add_argument("--max-bytes", type=int, default=64 * 1024 * 1024)
    args = parser.parse_args(argv)

    archive_path = Path(args.archive)
    extract_root = Path(args.dest).resolve()
    chunk_size = 64 * 1024

    try:
        with tarfile.open(archive_path, "r|gz") as archive:
            member_count = 0
            total_bytes = 0
            while True:
                member = archive.next()
                if member is None:
                    break
                member_count += 1
                if member_count > args.max_members:
                    print("ОШИБКА: архив содержит слишком много записей", file=sys.stderr)
                    return 1
                if not (member.isfile() or member.isdir()):
                    print(
                        f"ОШИБКА: архив содержит недопустимые типы записей: {member.name}",
                        file=sys.stderr,
                    )
                    return 1
                name = member.name
                if not name or "\x00" in name or "\\" in name or name.startswith("/"):
                    print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                    return 1
                parts = PurePosixPath(name).parts
                if (parts and ":" in parts[0]) or any(part == ".." for part in parts):
                    print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                    return 1
                if member.size < 0:
                    print(
                        f"ОШИБКА: некорректный размер записи в архиве: {name}",
                        file=sys.stderr,
                    )
                    return 1
                if total_bytes + member.size > args.max_bytes:
                    print(
                        "ОШИБКА: распакованный размер архива превышает 64 МиБ",
                        file=sys.stderr,
                    )
                    return 1
                dest = (extract_root / Path(*parts)).resolve()
                if dest != extract_root and extract_root not in dest.parents:
                    print(f"ОШИБКА: архив содержит небезопасные пути: {name}", file=sys.stderr)
                    return 1
                if member.isdir():
                    dest.mkdir(parents=True, exist_ok=True)
                else:
                    dest.parent.mkdir(parents=True, exist_ok=True)
                    with archive.extractfile(member) as src, dest.open("xb") as dst:
                        while True:
                            chunk = src.read(chunk_size)
                            if not chunk:
                                break
                            total_bytes += len(chunk)
                            if total_bytes > args.max_bytes:
                                print(
                                    "ОШИБКА: распакованный размер архива превышает 64 МиБ",
                                    file=sys.stderr,
                                )
                                return 1
                            dst.write(chunk)
    except (tarfile.TarError, EOFError, OSError) as error:
        print(f"ОШИБКА: не удалось прочитать архив: {error}", file=sys.stderr)
        return 1
    return 0


def _require_regular(path: Path) -> Path:
    if not stat.S_ISREG(path.stat().st_mode):
        raise ValueError(f"ожидался обычный файл: {path}")
    return path


def _config_json(path: Path) -> dict:
    config = json.loads(_require_regular(path).read_bytes())
    if not isinstance(config, dict):
        raise ValueError(f"ожидался объект конфигурации: {path}")
    return config


def _read_config(binary: str, path: Path) -> dict:
    _require_regular(path)
    with tempfile.TemporaryDirectory(prefix="mosdns-include-") as work:
        parsed = Path(work) / "config.json"
        subprocess.run(
            [binary, "config", "conv", "-i", path, "-o", parsed],
            check=True,
            stdout=subprocess.DEVNULL,
            timeout=30,
        )
        return _config_json(parsed)


def _config_strings(config: dict, key: str) -> list[str]:
    value = config.get(key)
    if value is None:
        return []
    if isinstance(value, str):
        # v5.3.4 splits top-level include, but hosts takes literal filenames.
        if key == "include":
            return value.split(",") if value else []
        return [value]
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        raise ValueError(f"{key}: ожидалась строка или список строк")
    return value


def _plugins_in_order(binary: str, directory: Path, config: dict, parents: tuple[Path, ...]):
    # mosdns v5 загружает include относительно рабочего каталога до локальных plugins.
    for include in _config_strings(config, "include"):
        path = (directory / include).resolve(strict=True)
        if path in parents:
            raise ValueError(f"циклический include: {path}")
        if len(parents) == 8:
            raise ValueError(f"слишком глубокий include: {path}")
        nested = _read_config(binary, path)
        yield from _plugins_in_order(binary, directory, nested, (*parents, path))
    plugins = config.get("plugins")
    if plugins is None:
        return
    if not isinstance(plugins, list) or not all(isinstance(item, dict) for item in plugins):
        raise ValueError("plugins: ожидался список объектов")
    yield from plugins


def _listeners(plugins: list[dict]) -> list[tuple[dict, str, bool]]:
    found = []
    plain_transports = set()
    for plugin in plugins:
        kind = plugin.get("type")
        if kind not in SERVER_TRANSPORTS:
            continue
        args = plugin.get("args")
        if not isinstance(args, dict):
            raise ValueError(f"некорректные args слушателя {plugin.get('tag') or kind}")
        transport = SERVER_TRANSPORTS[kind]
        listen = args.get("listen")
        if listen is None:
            listen = ""
        if not isinstance(listen, str):
            raise ValueError(f"некорректный listen у {plugin.get('tag') or kind}")
        plain = kind == "udp_server" or (
            kind == "tcp_server"
            and not listen.startswith("@")
            and not (args.get("cert") or args.get("key"))
        )
        if plain:
            plain_transports.add(transport)
        found.append((args, transport, plain))
    if plain_transports != {"udp", "tcp"}:
        raise ValueError("в конфигурации нужны обычные DNS-слушатели UDP и TCP")
    return found


def _dns_endpoints(servers: list[tuple[dict, str, bool]]):
    for args, transport, plain in servers:
        if not plain:
            continue
        listen = args.get("listen") or "127.0.0.1:53"
        host, separator, port = listen.rpartition(":")
        if not separator or not re.fullmatch(r"[0-9]{1,5}", port) or not 0 < int(port) <= 65535:
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        if host.startswith("[") and host.endswith("]"):
            host = host[1:-1]
        elif ":" in host:
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        host = {"": "127.0.0.1", "0.0.0.0": "127.0.0.1", "::": "::1"}.get(host, host)
        if not re.fullmatch(r"[A-Za-z0-9._%:-]+", host):
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        yield transport, host, int(port), args.get("entry")


def _host_rules(args: dict, directory: Path):
    yield from _config_strings(args, "entries")
    for file in _config_strings(args, "files"):
        with _require_regular(directory / file).open(encoding="utf-8") as stream:
            for line in stream:
                yield line.partition("#")[0]


def _local_dns_ipv4(plugins: list[dict], directory: Path) -> list[str]:
    for plugin in plugins:
        if plugin.get("tag") != "hosts_local" or plugin.get("type") != "hosts":
            continue
        args = plugin.get("args")
        if args is None:
            return []
        if not isinstance(args, dict):
            raise ValueError("hosts_local.args: ожидался объект")
        addresses: list[str] = []
        # mosdns assigns the last exact rule for a name, with files after inline entries.
        for rule in _host_rules(args, directory):
            fields = rule.split()
            if fields and fields[0].removeprefix("full:").lower().removesuffix(".") == "dns.home.arpa":
                addresses = fields[1:]
        ips = map(ipaddress.ip_address, addresses)
        return sorted({str(ip) for ip in ips if ip.version == 4})
    return []


def _prepare_trial(
    config: dict,
    plugins: list[dict],
    servers: list[tuple[dict, str, bool]],
    dns_port: int,
    api_port: int,
    plan_file: str,
    expected_a: str,
) -> None:
    if not all(0 < port <= 65535 for port in (dns_port, api_port)) or dns_port == api_port:
        raise ValueError("некорректные порты пробного запуска")
    api = config.get("api")
    if not isinstance(api, dict) or api.get("http") != "127.0.0.1:9099":
        raise ValueError("API mosdns должен слушать только 127.0.0.1:9099")
    api["http"] = f"127.0.0.1:{api_port}"
    primary = set()
    extra_ports = (port for port in range(dns_port + 1, 65536) if port != api_port)
    plan: list[tuple[object, ...]] = [("tcp", api_port, 0)]
    for args, transport, plain in servers:
        if plain and transport not in primary:
            port = dns_port
            primary.add(transport)
        else:
            port = next(extra_ports, None)
            if port is None:
                raise ValueError("не хватает портов для пробного запуска")
        args["listen"] = f"127.0.0.1:{port}"
        probe: tuple[object, ...] = (transport, port, int(plain))
        if plain and args.get("entry") == "main" and expected_a:
            probe += (expected_a,)
        plan.append(probe)

    config.pop("include", None)
    config["plugins"] = plugins
    if plan_file:
        lines = [" ".join(map(str, probe)) for probe in plan]
        Path(plan_file).write_bytes(("\n".join(lines) + "\n").encode("ascii"))
    print(json.dumps(config))


def cmd_listeners(argv: list[str]) -> int:
    if len(argv) < 4:
        raise SystemExit("ОШИБКА: недостаточно аргументов listeners")
    mode, binary, parsed, directory, *arguments = argv
    if mode == "trial" and len(arguments) != 3:
        raise SystemExit("ОШИБКА: trial требует три аргумента (порт DNS, порт API и путь к плану)")
    sys.stdout.reconfigure(newline="\n")
    try:
        resolved_dir = Path(directory).resolve()
        config = _config_json(Path(parsed))
        plugins = list(_plugins_in_order(binary, resolved_dir, config, ()))
        servers = _listeners(plugins)
        endpoints = list(_dns_endpoints(servers))
        expected_a = ""
        if mode == "verify":
            # Older installers apply one expectation to every listener.
            if all(entry == "main" for _, _, _, entry in endpoints):
                expected_a = ",".join(_local_dns_ipv4(plugins, resolved_dir))
        elif mode == "verify-listeners" or (mode == "trial" and arguments[-1]):
            if any(entry == "main" for _, _, _, entry in endpoints):
                expected_a = ",".join(_local_dns_ipv4(plugins, resolved_dir))
        if mode == "trial":
            dns, api, plan = arguments
            _prepare_trial(config, plugins, servers, int(dns), int(api), plan, expected_a)
        elif mode in ("endpoints", "verify", "verify-listeners"):
            if mode == "verify" and expected_a:
                print("local_a", expected_a)
            for transport, host, port, entry in endpoints:
                if mode == "verify-listeners":
                    policy = "main" if entry == "main" else "other"
                    probe: tuple[object, ...] = (transport, host, port, policy)
                    if policy == "main" and expected_a:
                        probe += (expected_a,)
                    print(*probe)
                else:
                    print(transport, host, port)
        else:
            raise ValueError("неизвестный режим проверки слушателей")
    except (OSError, ValueError, TypeError, subprocess.SubprocessError) as error:
        raise SystemExit(f"ОШИБКА: {error}") from None
    return 0


def cmd_check_api(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py check-api")
    parser.add_argument("config_json")
    args = parser.parse_args(argv)
    try:
        api = _config_json(Path(args.config_json)).get("api")
    except (OSError, ValueError):
        return 1
    return 0 if isinstance(api, dict) and api.get("http") == "127.0.0.1:9099" else 1


def _valid_domain(domain: str) -> bool:
    if not domain or "." not in domain or ".." in domain or len(domain) > 253:
        return False
    try:
        ipaddress.IPv4Address(domain)
        return False
    except ValueError:
        pass
    parts = domain.split(".")
    if len(parts) < 2:
        return False
    return all(_LABEL_RE.fullmatch(part) is not None for part in parts)


def _parse_adguard_file(path: Path) -> set[str]:
    blocked: set[str] = set()
    important_blocked: set[str] = set()
    excepted: set[str] = set()
    important_excepted: set[str] = set()
    with path.open(encoding="utf-8-sig", errors="replace") as stream:
        for raw in stream:
            line = raw.rstrip("\r\n")
            if not line or line.lstrip(" \t").startswith(("!", "#")):
                continue
            m = _ADGUARD_ALLOW_RE.match(line)
            if m:
                d = m.group(1).lower()
                if _valid_domain(d):
                    if m.group(2):
                        important_excepted.add(d)
                    else:
                        excepted.add(d)
                continue
            if line.startswith("@@"):
                continue
            m = _ADGUARD_BLOCK_RE.match(line)
            if m:
                d = m.group(1).lower()
                if _valid_domain(d):
                    if m.group(2):
                        important_blocked.add(d)
                    else:
                        blocked.add(d)
                continue
            m = _PLAIN_DOMAIN_RE.match(line)
            if m:
                d = m.group(1).lower()
                if _valid_domain(d):
                    blocked.add(d)
                continue
            m = _HOSTS_LINE_RE.match(line)
            if m:
                d = m.group(1).lower()
                if d not in _HOSTS_SKIP and _valid_domain(d):
                    blocked.add(d)
    return (important_blocked - important_excepted) | (blocked - excepted - important_excepted)


def cmd_parse_adguard(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py parse-adguard")
    parser.add_argument("--out", help="Optional output file path")
    parser.add_argument("inputs", nargs="+")
    args = parser.parse_args(argv)

    domains: set[str] = set()
    for item in args.inputs:
        domains.update(_parse_adguard_file(Path(item)))

    lines = "".join(f"domain:{d}\n" for d in sorted(domains))
    if args.out:
        Path(args.out).write_bytes(lines.encode("utf-8"))
    else:
        sys.stdout.buffer.write(lines.encode("utf-8"))
    return 0


def cmd_normalize_geoip(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py normalize-geoip")
    parser.add_argument("family", type=int, choices=(4, 6))
    parser.add_argument("input")
    args = parser.parse_args(argv)

    out_lines: list[str] = []
    with open(args.input, encoding="utf-8-sig") as source:
        for number, line in enumerate(source, start=1):
            value = line.partition("#")[0].strip()
            if not value:
                continue
            try:
                if "/" not in value:
                    raise ValueError
                network = ipaddress.ip_network(value)
                if network.version != args.family:
                    raise ValueError
            except ValueError:
                raise SystemExit(
                    f"GeoIP: строка {number} не содержит CIDR IPv{args.family}"
                ) from None
            out_lines.append(f"{network}\n")
    sys.stdout.buffer.write("".join(out_lines).encode("utf-8"))
    return 0


def cmd_render_hosts_home(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py render-hosts-home")
    parser.add_argument("input")
    parser.add_argument("vm_ip")
    parser.add_argument("gateway")
    args = parser.parse_args(argv)

    found_dns = False
    out: list[str] = []
    with open(args.input, encoding="utf-8", errors="surrogateescape") as stream:
        for raw in stream:
            line = raw.rstrip("\n")
            if line.endswith("\r"):
                line = line[:-1]
            stripped = line.lstrip(" \t")
            first_token = stripped.split(None, 1)[0] if stripped else ""
            if first_token and _DNS_HOME_RE.match(first_token):
                if found_dns:
                    continue
                comment = ""
                body = line
                m_comment = re.search(r"[ \t]+#.*$", body)
                if m_comment:
                    comment = body[m_comment.start() :]
                    body = body[: m_comment.start()]
                tokens = body.strip().split()
                rebuilt = f"dns.home.arpa {args.vm_ip}"
                for tok in tokens[1:]:
                    if ":" in tok:
                        rebuilt += f" {tok}"
                out.append(rebuilt + comment)
                found_dns = True
                continue
            line = _DNS_LAN_RE.sub(lambda m: f"{m.group(1)}{args.vm_ip}{m.group(2)}", line)
            line = _GW_RE.sub(lambda m: f"{m.group(1)}{args.gateway}{m.group(2)}", line)
            out.append(line)
    payload = ("\n".join(out) + ("\n" if out else "")).encode("utf-8", errors="surrogateescape")
    sys.stdout.buffer.write(payload)
    return 0


def cmd_decode_user_data(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py decode-user-data")
    parser.add_argument("input")
    parser.add_argument("dest_root")
    parser.add_argument("manifest")
    args = parser.parse_args(argv)

    input_path = Path(args.input)
    dest_root = Path(args.dest_root)
    manifest_path = Path(args.manifest)
    if not input_path.is_file():
        print(f"ОШИБКА: нет user-data: {args.input}", file=sys.stderr)
        return 1
    dest_root.mkdir(parents=True, exist_ok=True)
    manifest_entries: list[str] = []

    path_val = ""
    perm_val = ""
    content_val = ""
    has_content = False

    def flush() -> int:
        nonlocal path_val, perm_val, content_val, has_content
        if not path_val:
            return 0
        if (
            not path_val.startswith("/")
            or path_val.startswith("//")
            or path_val.endswith("/")
            or "\\" in path_val
            or "\x00" in path_val
            or any(seg in ("", ".", "..") for seg in path_val[1:].split("/"))
        ):
            print(f"ОШИБКА: путь user-data не абсолютный: {path_val}", file=sys.stderr)
            return 1
        parts = PurePosixPath(path_val).parts
        if len(parts) < 2 or parts[0] != "/" or any(p in ("..", ".") for p in parts) or any(ch.isspace() for ch in path_val):
            print(f"ОШИБКА: недопустимый путь user-data: {path_val}", file=sys.stderr)
            return 1
        if not re.fullmatch(r"0[0-7]{3}", perm_val):
            print(f"ОШИБКА: режим файла {path_val}: {perm_val}", file=sys.stderr)
            return 1
        if not has_content:
            print(f"ОШИБКА: отсутствует content для {path_val}", file=sys.stderr)
            return 1
        rel_parts = parts[1:]
        resolved_root = dest_root.resolve()
        out_path = resolved_root.joinpath(*rel_parts).resolve()
        if resolved_root not in out_path.parents:
            print(f"ОШИБКА: недопустимый путь user-data: {path_val}", file=sys.stderr)
            return 1
        out_path.parent.mkdir(parents=True, exist_ok=True)
        if content_val:
            try:
                decoded = base64.b64decode(content_val, validate=True)
            except Exception:
                decoded = base64.b64decode(content_val)
            out_path.write_bytes(decoded)
        else:
            out_path.write_bytes(b"")
        manifest_entries.append(f"{perm_val} {path_val}\n")
        path_val = ""
        perm_val = ""
        content_val = ""
        has_content = False
        return 0

    with input_path.open(encoding="utf-8") as stream:
        for raw in stream:
            line = raw.rstrip("\r\n")
            if line.startswith("  - path: "):
                if flush() != 0:
                    return 1
                path_val = line[len("  - path: ") :].strip()
                if len(path_val) >= 2 and path_val[0] == path_val[-1] and path_val[0] in ("'", '"'):
                    path_val = path_val[1:-1]
            elif line.startswith("    permissions: "):
                perm_val = line[len("    permissions: ") :].strip().replace("'", "").replace('"', "")
            elif line.startswith("    content: "):
                has_content = True
                content_val = line[len("    content: ") :]
                if len(content_val) >= 2 and content_val[0] == "'" and content_val[-1] == "'":
                    content_val = content_val[1:-1]
    if flush() != 0:
        return 1
    if not manifest_entries:
        print("ОШИБКА: в user-data нет write_files", file=sys.stderr)
        return 1
    manifest_path.write_bytes("".join(manifest_entries).encode("utf-8"))
    return 0


def _read_manifest(manifest_path: Path) -> dict[str, str]:
    if manifest_path.is_symlink() or not manifest_path.is_file():
        return {}
    entries: dict[str, str] = {}
    try:
        with manifest_path.open(encoding="utf-8") as stream:
            for line in stream:
                m = _SHA256_LINE_RE.fullmatch(line.removesuffix("\n"))
                if not m or m.group(2) in entries:
                    return {}
                entries[m.group(2)] = m.group(1)
    except (OSError, UnicodeError):
        return {}
    return entries


def cmd_stock_manifest(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mosdns_kit.py stock-manifest")
    sub = parser.add_subparsers(dest="action", required=True)

    p_write = sub.add_parser("write")
    p_write.add_argument("root")
    p_write.add_argument("out")
    p_write.add_argument("relpaths", nargs="+")

    p_match = sub.add_parser("match")
    p_match.add_argument("manifest")
    p_match.add_argument("root")
    p_match.add_argument("relpath")

    args = parser.parse_args(argv)
    if args.action == "write":
        root = Path(args.root)
        lines: list[str] = []
        for rel in sorted(set(args.relpaths)):
            norm = PurePosixPath(rel).as_posix()
            target = root / Path(*PurePosixPath(norm).parts)
            if target.is_symlink() or not target.is_file():
                print(f"ОШИБКА: отсутствует стоковый файл: {target}", file=sys.stderr)
                return 1
            lines.append(f"{_sha256_file(target)}  {norm}\n")
        Path(args.out).write_bytes("".join(lines).encode("utf-8"))
        return 0

    manifest_path = Path(args.manifest)
    entries = _read_manifest(manifest_path)
    norm = PurePosixPath(args.relpath).as_posix()
    want = entries.get(norm)
    if not want:
        return 1
    target = Path(args.root) / Path(*PurePosixPath(norm).parts)
    if target.is_symlink() or not target.is_file():
        return 1
    try:
        return 0 if _sha256_file(target) == want else 1
    except OSError:
        return 1


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if not args:
        print("Использование: mosdns_kit.py <команда> ...", file=sys.stderr)
        return 2
    cmd, rest = args[0], args[1:]
    handlers = {
        "release-pin": cmd_release_pin,
        "extract-release": cmd_extract_release,
        "extract-tar": cmd_extract_tar,
        "listeners": cmd_listeners,
        "check-api": cmd_check_api,
        "parse-adguard": cmd_parse_adguard,
        "normalize-geoip": cmd_normalize_geoip,
        "render-hosts-home": cmd_render_hosts_home,
        "decode-user-data": cmd_decode_user_data,
        "stock-manifest": cmd_stock_manifest,
    }
    handler = handlers.get(cmd)
    if handler is None:
        print(f"ОШИБКА: неизвестная подкоманда mosdns_kit.py: {cmd}", file=sys.stderr)
        return 2
    return handler(rest)


if __name__ == "__main__":
    raise SystemExit(main())
