#!/usr/bin/env python3
"""Offline deterministic DNS routing and blocklist tracer for mosdns-pve.

Traces how a domain or IP/PTR query flows through config.yaml sequence "main"
without restarting mosdns, enabling querylog, or reading client query history.
"""

import argparse
import ipaddress
import json
import os
import re
import stat
import sys
from pathlib import Path


def read_regular_lines(path: Path):
    """Stream optional files with the same line limit as the MCP scanner."""
    try:
        flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_BINARY", 0)
        fd = os.open(path, flags)
    except FileNotFoundError:
        return
    except OSError as err:
        raise ValueError(f"не удалось открыть {path}: {err}") from err
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"{path} должен быть обычным файлом")
        with os.fdopen(fd, "rb") as handle:
            fd = -1
            limit = 1 << 20
            while raw := handle.readline(limit):
                if len(raw) == limit and not raw.endswith(b"\n"):
                    raise ValueError(f"{path}: превышен лимит буфера строки 1 МиБ")
                yield raw.decode("utf-8").rstrip("\r\n")
    except (OSError, UnicodeDecodeError) as err:
        raise ValueError(f"не удалось прочитать {path}: {err}") from err
    finally:
        if fd >= 0:
            os.close(fd)


def normalize_qname(raw: str) -> str:
    return raw.strip().rstrip(".").lower()


def strip_comment(line: str) -> str:
    if "#" in line:
        line = line.split("#", 1)[0]
    return line.strip()


def strip_zone_comment(line: str) -> str:
    in_quote = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_quote:
            escaped = True
            continue
        if ch == '"':
            in_quote = not in_quote
            continue
        if ch == ";" and not in_quote:
            return line[:idx].strip()
    return line.strip()


def match_domain_rule(qname: str, rule: str) -> bool:
    """Match a domain against a mosdns v5 domain_set rule."""
    if not rule:
        return False
    if ":" in rule:
        prefix, expr = rule.split(":", 1)
        prefix = prefix.lower()
    else:
        prefix, expr = "domain", rule

    if prefix == "domain":
        target = normalize_qname(expr)
        return bool(target) and (qname == target or qname.endswith("." + target))
    if prefix == "full":
        target = normalize_qname(expr)
        return bool(target) and qname == target
    if prefix == "keyword":
        needle = expr.strip().lower()
        return bool(needle) and needle in qname
    if prefix == "regexp":
        try:
            return re.search(expr, qname) is not None
        except re.error:
            return False
    return False


def find_domain_match(config_dir: Path, rel_files, qname: str):
    for rel in rel_files:
        path = config_dir / rel
        for lineno, raw in enumerate(read_regular_lines(path), 1):
            cleaned = strip_comment(raw)
            if not cleaned or cleaned.startswith("$"):
                continue
            token = cleaned.split()[0]
            if match_domain_rule(qname, token):
                return {"file": rel, "line": lineno, "rule": token}
    return None


def find_ip_match(config_dir: Path, rel_files, ip_obj):
    for rel in rel_files:
        path = config_dir / rel
        for lineno, raw in enumerate(read_regular_lines(path), 1):
            cleaned = strip_comment(raw)
            if not cleaned or cleaned.startswith("$"):
                continue
            token = cleaned.split()[0]
            try:
                net = ipaddress.ip_network(token, strict=False)
            except ValueError:
                continue
            if ip_obj.version == net.version and ip_obj in net:
                return {"file": rel, "line": lineno, "rule": token}
    return None


def find_host_match(config_dir: Path, rel_files, qname: str, qtype: str):
    best = None
    priority = (0, 0)
    ambiguous = False
    for rel in rel_files:
        path = config_dir / rel
        for lineno, raw in enumerate(read_regular_lines(path), 1):
            cleaned = strip_comment(raw)
            if not cleaned or cleaned.startswith("$"):
                continue
            parts = cleaned.split()
            if len(parts) < 2:
                continue
            rule = parts[0]
            if ":" not in rule:
                rule = "full:" + rule
            if not match_domain_rule(qname, rule):
                continue
            prefix, expr = rule.split(":", 1)
            kind = prefix.lower()
            rank = {"full": 4, "domain": 3, "regexp": 2, "keyword": 1}[kind]
            candidate = (rank, len(normalize_qname(expr)) if kind == "domain" else 0)
            if candidate < priority:
                continue
            if candidate > priority:
                ambiguous = False
            elif kind in ("regexp", "keyword") and best["rule"] != parts[0]:
                ambiguous = True
            priority = candidate
            ips = []
            for tok in parts[1:]:
                try:
                    ip = ipaddress.ip_address(tok)
                except ValueError:
                    continue
                if qtype == "A" and ip.version == 4:
                    ips.append(str(ip))
                elif qtype == "AAAA" and ip.version == 6:
                    ips.append(str(ip))
            best = {"file": rel, "line": lineno, "rule": parts[0], "answers": ips}
    if ambiguous:
        raise ValueError(f"неоднозначные правила hosts для {qname}: совпало несколько шаблонов одного приоритета")
    return best


def find_arbitrary_match(config_dir: Path, rel_files, qname: str, qtype: str):
    target_fqdn = qname + "."
    for rel in rel_files:
        path = config_dir / rel
        for lineno, raw in enumerate(read_regular_lines(path), 1):
            cleaned = strip_zone_comment(raw)
            if not cleaned or cleaned.startswith("$"):
                continue
            fields = cleaned.split(None, 1)
            if len(fields) != 2:
                continue
            owner = fields[0].lower()
            if not owner.endswith("."):
                owner += "."
            if owner != target_fqdn:
                continue
            # TTL and class are optional in either order. Keep RDATA intact.
            fields = fields[1].split(None, 1)
            for _ in range(2):
                if len(fields) != 2 or not (fields[0].isdigit() or fields[0].upper() == "IN"):
                    break
                fields = fields[1].split(None, 1)
            if len(fields) != 2:
                continue
            rtype, rdata = fields[0].upper(), fields[1]
            if rtype == qtype:
                return {"file": rel, "line": lineno, "type": rtype, "rdata": rdata}
    return None


def parse_ptr_ip(qname: str):
    if qname.endswith(".in-addr.arpa"):
        labels = qname[:-len(".in-addr.arpa")].split(".")
        if len(labels) == 4 and all(p.isdigit() for p in labels):
            try:
                return ipaddress.IPv4Address(".".join(reversed(labels)))
            except ValueError:
                return None
    if qname.endswith(".ip6.arpa"):
        labels = qname[:-len(".ip6.arpa")].split(".")
        if len(labels) == 32 and all(len(p) == 1 for p in labels):
            hex_nibbles = "".join(reversed(labels))
            groups = [hex_nibbles[i:i + 4] for i in range(0, 32, 4)]
            try:
                return ipaddress.IPv6Address(":".join(groups))
            except ValueError:
                return None
    return None


def is_aaaa_blocked(config_dir: Path) -> bool:
    for raw in read_regular_lines(config_dir / "conf.d" / "aaaa-policy.yaml"):
        cleaned = strip_comment(raw)
        if re.search(r"\breject\s+0\b", cleaned):
            return True
    return False


def explain(config_dir: Path, raw_target: str, qtype: str = "A", resp_ip: str = None):
    qtype = (qtype or "A").upper()
    raw_target = raw_target.strip()
    ptr_ip = None

    try:
        ip_direct = ipaddress.ip_address(raw_target)
        qname = ip_direct.reverse_pointer.lower()
        qtype = "PTR"
        ptr_ip = ip_direct
    except ValueError:
        qname = normalize_qname(raw_target)
        if not qname:
            raise ValueError("пустое имя домена или IP-адрес")
        ptr_ip = parse_ptr_ip(qname)
        if ptr_ip is not None and qtype == "A":
            qtype = "PTR"

    result = {
        "qname": qname,
        "qtype": qtype,
        "verdict": "",
        "route": "",
        "rcode": "",
        "matched": None,
        "notes": [],
    }

    # 1. PTR routing
    if ptr_ip is not None:
        m_ptr_net = find_ip_match(config_dir, ["ptr-nets.txt"], ptr_ip)
        if m_ptr_net:
            m_ptr = find_arbitrary_match(config_dir, ["generated/ptr-home.txt"], qname, qtype)
            if m_ptr:
                result.update(verdict="LOCAL_PTR", route="ptr_local", rcode="NOERROR", matched=m_ptr)
                result["notes"].append(f"Сеть PTR совпала с {m_ptr_net['file']}:{m_ptr_net['line']} ({m_ptr_net['rule']})")
                return result
            m_ad = find_domain_match(config_dir, ["ad-zones.txt"], qname)
            if m_ad:
                result.update(verdict="AD_PTR", route="forward_ad", rcode="UPSTREAM", matched=m_ad)
                return result
            result.update(verdict="LOCAL_PTR_NXDOMAIN", route="ptr_local", rcode="NXDOMAIN", matched=m_ptr_net)
            result["notes"].append("Локальной PTR-записи нет в generated/ptr-home.txt")
            return result

        if qtype == "PTR":
            m_ad = find_domain_match(config_dir, ["ad-zones.txt"], qname)
            if m_ad:
                result.update(verdict="AD_PTR", route="forward_ad", rcode="UPSTREAM", matched=m_ad)
                return result

        m_priv = find_ip_match(config_dir, ["private-nets.txt"], ptr_ip)
        if m_priv:
            route = "forward_router" if (config_dir / "conf.d" / "forward-router.yaml").is_file() else "forward_local"
            result.update(verdict="PRIVATE_PTR", route=route, rcode="UPSTREAM", matched=m_priv)
            return result

    # 2. Local zones
    m_local_zone = find_domain_match(config_dir, ["local-zones.txt"], qname)
    if m_local_zone:
        m_arb = find_arbitrary_match(config_dir, ["local-records.txt"], qname, qtype)
        if m_arb:
            result.update(verdict="LOCAL_RECORD", route="local_records", rcode="NOERROR", matched=m_arb)
            return result
        m_host = find_host_match(config_dir, ["hosts-home.txt", "generated/hosts-node.txt"], qname, qtype)
        if m_host and m_host["answers"]:
            result.update(verdict="LOCAL_HOST", route="hosts_local", rcode="NOERROR", matched=m_host)
            return result
        if m_host and not m_host["answers"]:
            result.update(verdict="LOCAL_NODATA", route="hosts_local", rcode="NOERROR", matched=m_host)
            result["notes"].append(f"Имя есть в {m_host['file']}:{m_host['line']}, но без записи типа {qtype}")
            return result
        known = find_domain_match(config_dir, ["generated/local-names.txt"], qname)
        if known:
            result.update(verdict="LOCAL_NODATA", route="seq_local_zone", rcode="NOERROR", matched=known)
            return result
        if (config_dir / "generated/local-names.txt").is_file() or qtype == "A":
            result.update(verdict="LOCAL_NXDOMAIN", route="seq_local_zone", rcode="NXDOMAIN", matched=m_local_zone)
            result["notes"].append("Имя входит в локальную зону, но отсутствует в hosts-home.txt")
        else:
            result.update(verdict="LOCAL_NODATA", route="seq_local_zone", rcode="NOERROR", matched=m_local_zone)
            result["notes"].append(f"Запрос {qtype} для неизвестного имени в локальной зоне даёт пустой NOERROR")
        return result

    # 3. Split-Horizon hosts-override (if present)
    m_ovr = find_host_match(config_dir, ["hosts-override.txt"], qname, qtype) if qtype in ("A", "AAAA") else None
    if m_ovr:
        result.update(verdict="SPLIT_HORIZON", route="hosts_override", rcode="NOERROR", matched=m_ovr)
        if not m_ovr["answers"]:
            result["notes"].append(f"В hosts-override.txt нет адреса типа {qtype}. Ответ пустой (NODATA).")
        return result

    # 4. AD zones (before AAAA policy and blocklists)
    m_ad = find_domain_match(config_dir, ["ad-zones.txt"], qname)
    if m_ad:
        result.update(verdict="AD_FORWARD", route="forward_ad", rcode="UPSTREAM", matched=m_ad)
        return result

    # 5. AAAA policy
    if qtype == "AAAA" and is_aaaa_blocked(config_dir):
        result.update(
            verdict="AAAA_BLOCKED",
            route="aaaa_policy",
            rcode="NOERROR",
            matched={"file": "conf.d/aaaa-policy.yaml", "line": 0, "rule": "reject 0"},
        )
        return result

    # 6. Blocklists & allowlist
    allow_match = find_domain_match(config_dir, ["allow-domains.txt", "extra-allow.txt"], qname)
    force_match = find_domain_match(config_dir, ["force-block.txt"], qname)
    if force_match:
        result.update(verdict="BLOCKED_FORCE", route="force_block", rcode="NXDOMAIN", matched=force_match)
        if allow_match:
            result["notes"].append(
                f"Совпадает и с белым списком {allow_match['file']}:{allow_match['line']} ({allow_match['rule']}), "
                "но force-block.txt всегда имеет приоритет"
            )
        return result

    threat_match = find_domain_match(config_dir, ["lists/threat-domains.txt"], qname)
    if threat_match:
        if allow_match:
            result["notes"].append(
                f"Разблокировано белым списком {allow_match['file']}:{allow_match['line']} ({allow_match['rule']}) "
                f"поверх {threat_match['file']}:{threat_match['line']} ({threat_match['rule']})"
            )
        else:
            result.update(verdict="BLOCKED_THREAT", route="threat_domains", rcode="NXDOMAIN", matched=threat_match)
            return result

    ads_path = config_dir / "lists/ads-domains.txt"
    marker = b"# ADS_FILTER=off\n"
    try:
        if ads_path.is_file() and ads_path.stat().st_size == len(marker) and ads_path.read_bytes() == marker:
            result["notes"].append("ADS_FILTER=off")
    except OSError:
        pass
    ads_match = find_domain_match(config_dir, ["extra-block.txt", "lists/ads-domains.txt"], qname)
    if ads_match:
        manual = ads_match["file"] == "extra-block.txt"
        exception = None if manual or allow_match else find_domain_match(config_dir, ["ads-exceptions.txt"], qname)
        if allow_match:
            result["notes"].append(
                f"Разблокировано белым списком {allow_match['file']}:{allow_match['line']} ({allow_match['rule']}) "
                f"поверх {ads_match['file']}:{ads_match['line']} ({ads_match['rule']})"
            )
        elif exception and exception["rule"].lower() == "full:" + qname:
            result["notes"].append(f"Исключение для рекламы ads-exceptions.txt:{exception['line']} ({exception['rule']})")
        else:
            if manual:
                result["notes"].append("Ручной запрет extra-block.txt")
            route = "block_domains" if manual else "ads_domains"
            result.update(verdict="BLOCKED_ADS", route=route, rcode="NXDOMAIN", matched=ads_match)
            return result

    # 7. Upstream routing (RU vs Foreign)
    ru_match = find_domain_match(config_dir, ["lists/ru-domains.txt", "extra-ru.txt"], qname)
    if ru_match:
        result.update(verdict="ROUTE_RU", route="ru_resolve (forward_local -> forward_foreign)", rcode="UPSTREAM", matched=ru_match)
    else:
        result.update(verdict="ROUTE_FOREIGN", route="forward_foreign (DoH -> DoT)", rcode="UPSTREAM", matched=None)

    # 8. Optional response IP evaluation
    if resp_ip:
        ip_obj = ipaddress.ip_address(resp_ip.strip())
        if ru_match:
            m_bogus = find_ip_match(config_dir, ["bogus-ips.txt"], ip_obj)
            if m_bogus:
                result["notes"].append(
                    f"Ответ {ip_obj} попал в {m_bogus['file']}:{m_bogus['line']} ({m_bogus['rule']}) "
                    "-> локальный ответ отбрасывается, переход на forward_foreign"
                )
        else:
            m_geo = find_ip_match(config_dir, ["lists/geoip-ru.txt"], ip_obj)
            if m_geo:
                result["notes"].append(
                    f"Ответ {ip_obj} попал в {m_geo['file']}:{m_geo['line']} ({m_geo['rule']}) "
                    "-> перепроверка через recheck_ru (forward_local)"
                )
        m_tip = find_ip_match(config_dir, ["lists/threat-ips.txt"], ip_obj)
        if m_tip:
            if allow_match:
                result["notes"].append(
                    f"IP {ip_obj} есть в {m_tip['file']}:{m_tip['line']} ({m_tip['rule']}), "
                    f"но домен защищён {allow_match['file']}:{allow_match['line']}"
                )
            else:
                result["verdict"] = "BLOCKED_THREAT_IP"
                result["rcode"] = "NXDOMAIN"
                result["matched"] = m_tip
                result["notes"].append(f"Ответ {ip_obj} заблокирован IP-фидом {m_tip['file']}:{m_tip['line']}")

    return result


def format_human(res: dict) -> str:
    lines = [
        f"Запрос:   {res['qname']} ({res['qtype']})",
        f"Вердикт:  {res['verdict']} [{res['rcode']}]",
        f"Маршрут:  {res['route']}",
    ]
    m = res.get("matched")
    if m:
        loc = m["file"] if not m.get("line") else f"{m['file']}:{m['line']}"
        detail = m.get("rule") or m.get("rdata") or ""
        if m.get("answers"):
            detail = f"{detail} -> {', '.join(m['answers'])}"
        lines.append(f"Правило:  {loc} ({detail})")
    for note in res.get("notes") or []:
        lines.append(f"Деталь:   {note}")
    return "\n".join(lines)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(
        prog="explain-domain.py",
        description="Офлайн-диагностика маршрутизации и блокировок mosdns-pve без querylog",
    )
    parser.add_argument("config_dir", help="каталог конфигурации mosdns (/etc/mosdns)")
    parser.add_argument("target", help="доменное имя или IP-адрес (для PTR)")
    parser.add_argument("record_type", nargs="?", help="тип записи (по умолчанию A)")
    parser.add_argument("answer_ip", nargs="?", help="IP из ответа для проверки по спискам")
    parser.add_argument("--type", "-t", dest="qtype", help="тип записи: A, AAAA, PTR, SRV, TXT, HTTPS")
    parser.add_argument("--resp-ip", default=None, help="проверить ответный IP по geoip-ru, bogus-ips и threat-ips")
    parser.add_argument("--json", action="store_true", dest="as_json", help="вывести результат в JSON")
    args = parser.parse_intermixed_args(argv)
    if args.record_type is not None and args.qtype is not None:
        parser.error("тип записи указан дважды")
    if args.answer_ip is not None and args.resp_ip is not None:
        parser.error("IP из ответа указан дважды")

    try:
        res = explain(Path(args.config_dir), args.target, qtype=args.qtype or args.record_type or "A",
                      resp_ip=args.resp_ip or args.answer_ip)
    except ValueError as err:
        print(f"ошибка: {err}", file=sys.stderr)
        return 2

    if args.as_json:
        print(json.dumps(res, ensure_ascii=False))
    else:
        print(format_human(res))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
