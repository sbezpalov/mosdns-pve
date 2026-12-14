#!/usr/bin/env python3
"""Helper for optional Threat Intelligence feeds in mosdns-update-lists."""

from __future__ import annotations

import argparse
import hashlib
import ipaddress
import os
import re
import ssl
import stat
import sys
import time
from contextlib import contextmanager
from pathlib import Path
from typing import BinaryIO, Iterator
from urllib.parse import urlsplit

INCO_ENTERPRISE_CA_SHA256 = (
    "e5a84476a61983ff1444f0e5ba0db37bba372b140e8dbdd118e99296a6f6b237"
)

_PEM_CERT_RE = re.compile(
    r"-----BEGIN CERTIFICATE-----\s+.*?-----END CERTIFICATE-----",
    re.DOTALL,
)
_LABEL_RE = re.compile(r"^[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?$")
_ADGUARD_RULE_RE = re.compile(r"^\|\|([A-Za-z0-9._-]+)\^$")
_PLAIN_DOMAIN_RE = re.compile(r"^(?:domain:)?([A-Za-z0-9][A-Za-z0-9._-]*\.[A-Za-z0-9-]+)\.?$")
_HOSTS_LINE_RE = re.compile(r"^(?:0\.0\.0\.0|127\.0\.0\.1)[ \t]+([A-Za-z0-9._-]+)\.?$")
_LINE_END_RE = re.compile(r"\r\n|[\n\r\v\f\x1c-\x1e\x85\u2028\u2029]")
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
_EMPTY_DOMAINS = "# Пустой TI-фид доменов."
_EMPTY_IPS = "# Пусто после фильтрации частных диапазонов."
_CACHE_LINE_BYTES = 262  # domain: + 253-byte domain + CRLF

_NON_PUBLIC_V4 = (
    ipaddress.IPv4Network("0.0.0.0/8"),
    ipaddress.IPv4Network("10.0.0.0/8"),
    ipaddress.IPv4Network("100.64.0.0/10"),
    ipaddress.IPv4Network("127.0.0.0/8"),
    ipaddress.IPv4Network("169.254.0.0/16"),
    ipaddress.IPv4Network("172.16.0.0/12"),
    ipaddress.IPv4Network("192.0.0.0/24"),
    ipaddress.IPv4Network("192.0.2.0/24"),
    ipaddress.IPv4Network("192.168.0.0/16"),
    ipaddress.IPv4Network("198.18.0.0/15"),
    ipaddress.IPv4Network("198.51.100.0/24"),
    ipaddress.IPv4Network("203.0.113.0/24"),
    ipaddress.IPv4Network("224.0.0.0/4"),
    ipaddress.IPv4Network("240.0.0.0/4"),
)

_NON_PUBLIC_V6 = (
    ipaddress.IPv6Network("::/128"),
    ipaddress.IPv6Network("::1/128"),
    ipaddress.IPv6Network("::ffff:0:0/96"),
    ipaddress.IPv6Network("64:ff9b::/96"),
    ipaddress.IPv6Network("100::/64"),
    ipaddress.IPv6Network("2001:db8::/32"),
    ipaddress.IPv6Network("fc00::/7"),
    ipaddress.IPv6Network("fe80::/10"),
    ipaddress.IPv6Network("ff00::/8"),
)
_NON_PUBLIC_BOUNDS = {
    version: sorted((int(net.network_address), int(net.broadcast_address)) for net in prefixes)
    for version, prefixes in ((4, _NON_PUBLIC_V4), (6, _NON_PUBLIC_V6))
}


def _fail(msg: str) -> None:
    print(f"ОШИБКА: {msg}", file=sys.stderr)
    raise SystemExit(1)


def _warn(msg: str) -> None:
    print(f"ПРЕДУПРЕЖДЕНИЕ: {msg}", file=sys.stderr)


def _extract_cert_blocks(text: str) -> list[str]:
    return [m.group(0).strip() + "\n" for m in _PEM_CERT_RE.finditer(text)]


def _parse_pem_certs(text: str, source: str) -> list[tuple[str, bytes]]:
    if "PRIVATE KEY" in text:
        _fail(f"{source}: найден приватный ключ вместо сертификата")
    blocks = _extract_cert_blocks(text)
    if not blocks:
        _fail(f"{source}: не найдено ни одного PEM-сертификата")
    parsed: list[tuple[str, bytes]] = []
    for block in blocks:
        try:
            der = ssl.PEM_cert_to_DER_cert(block)
        except Exception as exc:  # noqa: BLE001 - stdlib ssl raises ValueError/SSLError
            _fail(f"{source}: некорректный сертификат PEM ({exc})")
        parsed.append((block, der))
    return parsed


def _is_valid_domain(domain: str) -> bool:
    if not domain or len(domain) > 253 or "." not in domain or ".." in domain:
        return False
    try:
        ipaddress.IPv4Address(domain)
        return False
    except ValueError:
        pass
    labels = domain.split(".")
    if len(labels) < 2:
        return False
    return all(_LABEL_RE.match(label) is not None for label in labels)


def _strip_comment(line: str) -> str:
    for marker in ("#", ";"):
        idx = line.find(marker)
        if idx >= 0:
            line = line[:idx]
    return line.strip()


def _public_intervals(first: int, last: int, version: int) -> Iterator[tuple[int, int]]:
    start = first
    for excluded_first, excluded_last in _NON_PUBLIC_BOUNDS[version]:
        if excluded_last < start:
            continue
        if excluded_first > last:
            break
        if start < excluded_first:
            yield start, excluded_first - 1
        start = excluded_last + 1
        if start > last:
            return
    yield start, last


def _public_parts(
    net: ipaddress.IPv4Network | ipaddress.IPv6Network,
) -> Iterator[ipaddress.IPv4Network | ipaddress.IPv6Network]:
    first, last = int(net.network_address), int(net.broadcast_address)
    address_type = type(net.network_address)
    for start, end in _public_intervals(first, last, net.version):
        if (start, end) == (first, last):
            yield net
        else:
            yield from ipaddress.summarize_address_range(address_type(start), address_type(end))


def _merge_intervals(intervals: set[tuple[int, int]]) -> Iterator[tuple[int, int]]:
    ordered = iter(sorted(intervals))
    first_interval = next(ordered, None)
    if first_interval is None:
        return
    first, last = first_interval
    for start, end in ordered:
        if start > last + 1:
            yield first, last
            first, last = start, end
        else:
            last = max(last, end)
    yield first, last


def cmd_validate_url(args: argparse.Namespace) -> None:
    url = args.url
    if not url or url.startswith("-"):
        _fail("некорректный URL фида")
    if any(ch.isspace() or ord(ch) < 32 for ch in url):
        _fail("URL фида содержит пробелы или управляющие символы")
    try:
        parts = urlsplit(url)
    except ValueError:
        _fail("некорректный URL фида")
    if parts.scheme != "https":
        _fail("URL фида должен использовать https://")
    if parts.username is not None or parts.password is not None:
        _fail("встроенные учётные данные в URL фида запрещены")
    if not parts.hostname:
        _fail("в URL фида не указан хост")


def cmd_write_curl_auth(args: argparse.Namespace) -> None:
    token_path = args.token_file
    if os.path.islink(token_path):
        _fail(f"файл токена не должен быть символьной ссылкой: {token_path}")
    try:
        st = os.lstat(token_path)
    except OSError as exc:
        _fail(f"не удалось открыть файл токена {token_path}: {exc}")
    if not stat.S_ISREG(st.st_mode):
        _fail(f"файл токена не является обычным файлом: {token_path}")
    if os.name == "posix" and (stat.S_IMODE(st.st_mode) & 0o077) != 0:
        _fail(f"файл токена {token_path} должен иметь права только для владельца (0600 или 0400)")

    try:
        raw = Path(token_path).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        _fail(f"не удалось прочитать файл токена {token_path}: {exc}")

    token = raw.rstrip("\r\n")
    if not token or token != token.strip():
        _fail(f"файл токена {token_path} пуст или содержит лишние пробелы/переносы строк")
    if any(ch.isspace() or ord(ch) < 32 for ch in token):
        _fail(f"файл токена {token_path} содержит пробелы или управляющие символы")
    if token.lower().startswith("bearer "):
        _fail(f"в файле токена {token_path} нужен только сам токен без префикса 'Bearer '")

    escaped = token.replace("\\", "\\\\").replace('"', '\\"')
    out_dir = os.path.dirname(os.path.abspath(args.out))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)
    fd = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, f'header = "Authorization: Bearer {escaped}"\n'.encode("utf-8"))
    finally:
        os.close(fd)


def cmd_build_ca_bundle(args: argparse.Namespace) -> None:
    chunks: list[str] = []

    system_candidates = []
    if args.system_ca:
        system_candidates.append(args.system_ca)
    else:
        system_candidates.append("/etc/ssl/certs/ca-certificates.crt")
        default_ca = ssl.get_default_verify_paths().cafile
        if default_ca:
            system_candidates.append(default_ca)

    for candidate in system_candidates:
        if candidate and os.path.isfile(candidate):
            try:
                content = Path(candidate).read_text(encoding="utf-8", errors="replace").strip()
            except OSError:
                continue
            if content:
                chunks.append(content + "\n")
                break

    if args.trust_inco == "yes" and args.inco_ca:
        if os.path.islink(args.inco_ca) or not os.path.isfile(args.inco_ca):
            _warn(f"файл INCO Enterprise Root не найден: {args.inco_ca}; используются только системные корни")
        else:
            inco_text = Path(args.inco_ca).read_text(encoding="utf-8")
            parsed = _parse_pem_certs(inco_text, args.inco_ca)
            if len(parsed) != 1:
                _warn(f"{args.inco_ca}: ожидался ровно 1 сертификат; корень INCO не подключён")
            else:
                pem_block, der = parsed[0]
                fp = hashlib.sha256(der).hexdigest()
                if fp != INCO_ENTERPRISE_CA_SHA256:
                    _warn(
                        "отпечаток SHA-256 INCO Enterprise Root не совпал с закреплённым — "
                        "сертификат не добавлен; используются только системные корни"
                    )
                else:
                    chunks.append(pem_block)

    if args.extra_ca:
        if os.path.islink(args.extra_ca) or not os.path.isfile(args.extra_ca):
            _fail(f"THREAT_CA_FILE не найден или не является обычным файлом: {args.extra_ca}")
        extra_text = Path(args.extra_ca).read_text(encoding="utf-8")
        for pem_block, _ in _parse_pem_certs(extra_text, args.extra_ca):
            chunks.append(pem_block)

    if not chunks:
        _fail("не удалось собрать ни одного корневого сертификата для TI-фидов")

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("".join(chunks), encoding="utf-8")
    if os.name == "posix":
        os.chmod(out_path, 0o644)


@contextmanager
def _open_regular(path: str) -> Iterator[BinaryIO]:
    if not stat.S_ISREG(os.stat(path).st_mode):
        raise ValueError("файл не является обычным файлом")
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_BINARY", 0)
    with os.fdopen(os.open(path, flags), "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError("файл не является обычным файлом")
        yield stream


def _read_limited(paths: list[str], max_bytes: int) -> Iterator[tuple[str, str]]:
    remaining = max_bytes
    limit_error = f"размер загруженных TI-фидов превысил лимит {max_bytes} байт"
    if remaining < 0:
        _fail(limit_error)
    for path in paths:
        data = bytearray()
        try:
            with _open_regular(path) as stream:
                if os.fstat(stream.fileno()).st_size > remaining:
                    _fail(limit_error)
                while True:
                    chunk = stream.read(min(65536, remaining + 1))
                    if not chunk:
                        break
                    if len(chunk) > remaining:
                        _fail(limit_error)
                    data.extend(chunk)
                    remaining -= len(chunk)
        except (OSError, ValueError) as exc:
            _fail(f"не удалось прочитать TI-фид {path}: {exc}")
        try:
            text = data.decode("utf-8-sig")
        except UnicodeDecodeError:
            _fail(f"файл TI-фида {path} не является корректным UTF-8 текстом")
        del data
        yield path, text


def _iter_lines(text: str) -> Iterator[str]:
    # Те же разделители строк, что у str.splitlines(), без списка всех строк.
    start = 0
    for separator in _LINE_END_RE.finditer(text):
        yield text[start:separator.start()]
        start = separator.end()
    if start < len(text):
        yield text[start:]


def _check_not_html(path: str, text: str) -> None:
    checked = 0
    for raw_line in _iter_lines(text):
        line = raw_line.strip().lower()
        if not line:
            continue
        if line.startswith(("<!doctype", "<html", "<head", "<body")):
            _fail(f"вместо списка из {path} получена HTML-страница")
        checked += 1
        if checked >= 5:
            break


def cmd_normalize_domains(args: argparse.Namespace) -> None:
    if args.max_entries < 0:
        _fail("лимит записей доменного TI-фида должен быть неотрицательным")
    files = _read_limited(args.inputs, args.max_bytes)
    domains: set[str] = set()

    for path, text in files:
        _check_not_html(path, text)
        data_lines = 0
        valid_lines = 0
        for raw_line in _iter_lines(text):
            line = raw_line.strip()
            if not line or line.startswith(("#", "!", ";", "@@")):
                continue
            cleaned = _strip_comment(line)
            if not cleaned:
                continue
            data_lines += 1

            domain = ""
            m_ag = _ADGUARD_RULE_RE.match(cleaned)
            if m_ag:
                domain = m_ag.group(1).strip(".").lower()
            else:
                m_hosts = _HOSTS_LINE_RE.match(cleaned)
                if m_hosts:
                    candidate = m_hosts.group(1).strip(".").lower()
                    if candidate in _HOSTS_SKIP:
                        continue
                    domain = candidate
                else:
                    m_plain = _PLAIN_DOMAIN_RE.match(cleaned)
                    if m_plain:
                        domain = m_plain.group(1).lower()

            if domain and _is_valid_domain(domain):
                domains.add(domain)
                if len(domains) > args.max_entries:
                    _fail(f"TI-фид доменов превышает лимит {args.max_entries} уникальных доменов")
                valid_lines += 1

        if data_lines > 0 and valid_lines == 0:
            _fail(f"TI-фид доменов {path} не содержит ни одного валидного домена")

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    if domains:
        body = "".join(f"domain:{d}\n" for d in sorted(domains))
    else:
        body = _EMPTY_DOMAINS + "\n"
    out_path.write_text(body, encoding="utf-8")


def cmd_normalize_ips(args: argparse.Namespace) -> None:
    if args.max_entries < 0:
        _fail("лимит записей TI IP-фида должен быть неотрицательным")
    drop_private = args.drop_private == "yes"
    intervals: dict[int, set[tuple[int, int]]] = {4: set(), 6: set()}

    for path, text in _read_limited(args.inputs, args.max_bytes):
        _check_not_html(path, text)
        for lineno, raw_line in enumerate(_iter_lines(text), start=1):
            cleaned = _strip_comment(raw_line)
            if not cleaned:
                continue

            if "-" in cleaned and "/" not in cleaned:
                left, _, right = cleaned.partition("-")
                try:
                    start_ip = ipaddress.ip_address(left.strip())
                    end_ip = ipaddress.ip_address(right.strip())
                    if start_ip.version != end_ip.version or int(start_ip) > int(end_ip):
                        raise ValueError("invalid range")
                except ValueError:
                    _fail(f"TI IP-фид {path}:{lineno}: некорректный диапазон {cleaned!r}")
                version = start_ip.version
                first, last = int(start_ip), int(end_ip)
            elif "/" in cleaned:
                try:
                    network = ipaddress.ip_network(cleaned, strict=False)
                except ValueError:
                    _fail(f"TI IP-фид {path}:{lineno}: некорректный CIDR {cleaned!r}")
                version = network.version
                first, last = int(network.network_address), int(network.broadcast_address)
            else:
                try:
                    addr = ipaddress.ip_address(cleaned)
                except ValueError:
                    _fail(f"TI IP-фид {path}:{lineno}: некорректный адрес {cleaned!r}")
                version = addr.version
                first = last = int(addr)
            if "%" in cleaned:
                if drop_private and next(_public_intervals(first, last, version), None) is None:
                    continue
                _fail(f"TI IP-фид {path}:{lineno}: mosdns не поддерживает идентификаторы зоны IPv6 в правилах")
            intervals[version].add((first, last))

    lines = []
    for version, address_type in ((4, ipaddress.IPv4Address), (6, ipaddress.IPv6Address)):
        for first, last in _merge_intervals(intervals[version]):
            parts = _public_intervals(first, last, version) if drop_private else ((first, last),)
            for start, end in parts:
                for net in ipaddress.summarize_address_range(address_type(start), address_type(end)):
                    if len(lines) >= args.max_entries:
                        _fail(f"TI IP-фид превышает лимит {args.max_entries} диапазонов")
                    lines.append(f"{net}\n")

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("".join(lines) if lines else _EMPTY_IPS + "\n", encoding="utf-8")


def cmd_write_cache(args: argparse.Namespace) -> None:
    """Write only to the unpublished metadata directory of the current update."""
    urls_hash = hashlib.sha256(sys.stdin.buffer.read()).hexdigest()
    try:
        with _open_regular(args.file) as source, open(args.out, "xb") as target:
            size = os.fstat(source.fileno()).st_size
            prefix = f"# mosdns-ti-cache-v3 {urls_hash} {args.raw_bytes} {size}".encode("ascii")
            checksum = hashlib.sha256(prefix + b"\n")
            target.write(prefix + b" " + b"0" * 64 + b"\n")
            while chunk := source.read(65536):
                checksum.update(chunk)
                target.write(chunk)
            if source.tell() != size:
                raise ValueError("размер списка изменился при чтении")
            target.seek(len(prefix) + 1)
            target.write(checksum.hexdigest().encode("ascii"))
    except (OSError, ValueError) as exc:
        _fail(f"не удалось сохранить копию фида: {exc}")


def _cache_metadata(args: argparse.Namespace, source: BinaryIO, size: int, urls: bytes) -> tuple[int, bytes, bytes]:
    header = source.readline(_CACHE_LINE_BYTES + 1)
    digest = hashlib.sha256(urls).hexdigest().encode("ascii")
    if header.startswith(b"# mosdns-ti-cache-"):
        if not header.endswith(b"\n"):
            raise ValueError("некорректный заголовок сохранённой копии")
        fields = header.split()
        if len(fields) < 3 or fields[2] != digest:
            raise ValueError("изменились адреса источников")
        if fields[1] in (b"mosdns-ti-cache-v2", b"mosdns-ti-cache-v3"):
            has_checksum = fields[1] == b"mosdns-ti-cache-v3"
            if len(fields) != (6 if has_checksum else 5) or not all(field.isdigit() for field in fields[3:5]):
                raise ValueError("некорректный заголовок сохранённой копии")
            raw_size, payload_size = map(int, fields[3:5])
            if raw_size > args.max_bytes:
                raise ValueError("исходная загрузка превышает текущий лимит байтов")
            if size != len(header) + payload_size:
                raise ValueError("размер сохранённого списка не совпадает с заголовком")
            if has_checksum:
                return payload_size, b" ".join(fields[:5]) + b"\n", fields[5]
            return payload_size, b"", b""
        if fields[1] != b"mosdns-ti-cache-v1" or len(fields) != 3:
            raise ValueError("некорректный заголовок сохранённой копии")
        size -= len(header)
    else:
        with _open_regular(args.legacy_urls) as source_list:
            if source_list.read(len(urls) + 3) not in (urls, urls + b"\n", urls + b"\r\n"):
                raise ValueError("изменились адреса источников")
        source.seek(0)
    if size > args.max_bytes:
        raise ValueError("сохранённый список превышает текущий лимит байтов")
    return size, b"", b""


def _copy_cache_rules(args: argparse.Namespace, source: BinaryIO, target: BinaryIO,
                      remaining: int, prefix: bytes, expected: bytes) -> None:
    count = 0
    checksum = hashlib.sha256(prefix)
    for raw_line in iter(lambda: source.readline(_CACHE_LINE_BYTES + 1), b""):
        checksum.update(raw_line)
        remaining -= len(raw_line)
        if remaining < 0 or len(raw_line) > _CACHE_LINE_BYTES:
            raise ValueError("сохранённый список превышает допустимый размер")
        rule = raw_line.decode("utf-8").strip()
        if not rule or rule.startswith("#"):
            continue
        rules = (raw_line,)
        if args.kind == "domains":
            if not rule.startswith("domain:") or not _is_valid_domain(rule[7:]):
                raise ValueError("некорректная доменная запись в сохранённом списке")
        else:
            try:
                network = ipaddress.ip_network(rule)
            except ValueError:
                raise ValueError("некорректный CIDR в сохранённом списке") from None
            if args.drop_private == "yes":
                rules = (
                    raw_line if part == network else f"{part}{os.linesep}".encode("ascii")
                    for part in _public_parts(network)
                )
        for line in rules:
            count += 1
            if count > args.max_entries:
                raise ValueError("сохранённый список превышает текущий лимит записей")
            target.write(line)
    if remaining:
        raise ValueError("размер сохранённого списка изменился при чтении")
    if expected and checksum.hexdigest().encode("ascii") != expected:
        raise ValueError("не совпала контрольная сумма сохранённой копии")
    if not count:
        empty = _EMPTY_DOMAINS if args.kind == "domains" else _EMPTY_IPS
        target.write((empty + os.linesep).encode("utf-8"))


def cmd_restore_cache(args: argparse.Namespace) -> None:
    import shutil
    import tempfile

    urls = sys.stdin.buffer.read()
    try:
        with _open_regular(args.file) as source:
            metadata = os.fstat(source.fileno())
            age = time.time() - metadata.st_mtime
            if age < 0:
                raise ValueError("время записи сохранённой копии в будущем")
            if args.max_days <= 0 or age > args.max_days * 86400:
                raise ValueError("истёк срок хранения")
            size, prefix, expected = _cache_metadata(args, source, metadata.st_size, urls)
            output = Path(args.out)
            with tempfile.TemporaryFile(dir=output.parent) as staged:
                _copy_cache_rules(args, source, staged, size, prefix, expected)
                staged.seek(0)
                with output.open("wb") as target:
                    shutil.copyfileobj(staged, target)
    except (OSError, ValueError) as exc:
        _warn(f"сохранённая копия threat-{args.kind} пропущена ({exc})")
        raise SystemExit(1) from None
    print(int(age))


def cmd_curl_with_limit(args: argparse.Namespace) -> None:
    import resource
    import signal

    try:
        soft, hard = resource.getrlimit(resource.RLIMIT_FSIZE)
        limit = min(value for value in (args.max_bytes, soft, hard) if value != resource.RLIM_INFINITY)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, hard))
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        os.execvp("curl", ["curl", *args.options])
    except (OSError, OverflowError, ValueError) as exc:
        _fail(f"не удалось запустить curl с лимитом файла: {exc}")


def main() -> None:
    parser = argparse.ArgumentParser(description="Threat intelligence feed helper")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_url = sub.add_parser("validate-url", add_help=False)
    p_url.add_argument("url")

    p_auth = sub.add_parser("write-curl-auth", add_help=False)
    p_auth.add_argument("--token-file", required=True)
    p_auth.add_argument("--out", required=True)

    p_ca = sub.add_parser("build-ca-bundle", add_help=False)
    p_ca.add_argument("--out", required=True)
    p_ca.add_argument("--system-ca", default="")
    p_ca.add_argument("--inco-ca", default="")
    p_ca.add_argument("--trust-inco", choices=("yes", "no"), default="yes")
    p_ca.add_argument("--extra-ca", default="")

    p_dom = sub.add_parser("normalize-domains", add_help=False)
    p_dom.add_argument("--out", required=True)
    p_dom.add_argument("--max-bytes", type=int, default=16 * 1024 * 1024)
    p_dom.add_argument("--max-entries", type=int, default=250000)
    p_dom.add_argument("inputs", nargs="+")

    p_ip = sub.add_parser("normalize-ips", add_help=False)
    p_ip.add_argument("--out", required=True)
    p_ip.add_argument("--drop-private", choices=("yes", "no"), default="yes")
    p_ip.add_argument("--max-bytes", type=int, default=16 * 1024 * 1024)
    p_ip.add_argument("--max-entries", type=int, default=250000)
    p_ip.add_argument("inputs", nargs="+")

    p_write = sub.add_parser("write-cache", add_help=False)
    p_write.add_argument("--file", required=True)
    p_write.add_argument("--out", required=True)
    p_write.add_argument("--raw-bytes", required=True, type=int)

    p_cache = sub.add_parser("restore-cache", add_help=False)
    p_cache.add_argument("--file", required=True)
    p_cache.add_argument("--legacy-urls", required=True)
    p_cache.add_argument("--out", required=True)
    p_cache.add_argument("--kind", required=True, choices=("domains", "ips"))
    p_cache.add_argument("--drop-private", required=True, choices=("yes", "no"))
    p_cache.add_argument("--max-days", required=True, type=int)
    p_cache.add_argument("--max-bytes", required=True, type=int)
    p_cache.add_argument("--max-entries", required=True, type=int)

    p_curl = sub.add_parser("curl-with-limit", add_help=False)
    p_curl.add_argument("max_bytes", type=int)
    p_curl.add_argument("options", nargs=argparse.REMAINDER)

    args = parser.parse_args()
    handlers = {
        "validate-url": cmd_validate_url,
        "write-curl-auth": cmd_write_curl_auth,
        "build-ca-bundle": cmd_build_ca_bundle,
        "normalize-domains": cmd_normalize_domains,
        "normalize-ips": cmd_normalize_ips,
        "write-cache": cmd_write_cache,
        "restore-cache": cmd_restore_cache,
        "curl-with-limit": cmd_curl_with_limit,
    }
    handlers[args.cmd](args)


if __name__ == "__main__":
    main()
