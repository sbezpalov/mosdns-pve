#!/usr/bin/env python3
"""Read mosdns listeners and prepare an isolated loopback configuration for a trial."""

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path


SERVER_TRANSPORTS = {
    "udp_server": "udp",
    "tcp_server": "tcp",
    "http_server": "tcp",
    "quic_server": "udp",
}


def read_config(binary, path):
    with tempfile.TemporaryDirectory(prefix="mosdns-include-") as work:
        parsed = Path(work) / "config.json"
        subprocess.run(
            [binary, "config", "conv", "-i", path, "-o", parsed],
            check=True, stdout=subprocess.DEVNULL, timeout=30,
        )
        return json.loads(parsed.read_bytes())


def plugins_in_order(binary, directory, config, parents):
    # mosdns v5 загружает include относительно рабочего каталога до локальных plugins.
    for include in config.get("include") or []:
        path = (directory / include).resolve(strict=True)
        if path in parents:
            raise ValueError(f"циклический include: {path}")
        if len(parents) == 8:
            raise ValueError(f"слишком глубокий include: {path}")
        nested = read_config(binary, path)
        yield from plugins_in_order(binary, directory, nested, (*parents, path))
    yield from config.get("plugins") or []


def listeners(plugins):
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
            kind == "tcp_server" and not listen.startswith("@") and not (args.get("cert") or args.get("key"))
        )
        if plain:
            plain_transports.add(transport)
        found.append((args, transport, plain))
    if plain_transports != {"udp", "tcp"}:
        raise ValueError("в конфигурации нужны обычные DNS-слушатели UDP и TCP")
    return found


def dns_endpoints(servers):
    for args, transport, plain in servers:
        if not plain:
            continue
        listen = args.get("listen") or "127.0.0.1:53"
        host, separator, port = listen.rpartition(":")
        if not separator or not re.fullmatch(r"[0-9]{1,5}", port) or not 0 < int(port) <= 65535:
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        if host.startswith("[") and host.endswith("]"):
            host = host[1:-1]
        host = {"": "127.0.0.1", "0.0.0.0": "127.0.0.1", "::": "::1"}.get(host, host)
        if not re.fullmatch(r"[A-Za-z0-9._%:-]+", host):
            raise ValueError(f"некорректный адрес DNS-слушателя {transport}: {listen}")
        print(transport, host, int(port))


def prepare_trial(config, plugins, servers, dns_port, api_port, plan_file):
    if not all(0 < port <= 65535 for port in (dns_port, api_port)) or dns_port == api_port:
        raise ValueError("некорректные порты пробного запуска")
    api = config.get("api")
    if not isinstance(api, dict) or not api.get("http"):
        raise ValueError("в конфигурации нет api.http для пробного запуска")
    api["http"] = f"127.0.0.1:{api_port}"
    primary = set()
    extra_ports = (port for port in range(dns_port + 1, 65536) if port != api_port)
    plan = [("tcp", api_port, 0)]
    for args, transport, plain in servers:
        if plain and transport not in primary:
            port = dns_port
            primary.add(transport)
        else:
            port = next(extra_ports, None)
            if port is None:
                raise ValueError("не хватает портов для пробного запуска")
        args["listen"] = f"127.0.0.1:{port}"
        plan.append((transport, port, int(plain)))

    config.pop("include", None)
    config["plugins"] = plugins
    if plan_file:
        Path(plan_file).write_text(
            "".join(f"{proto} {port} {probe}\n" for proto, port, probe in plan),
            encoding="ascii", newline="\n",
        )
    print(json.dumps(config))


def main():
    mode, binary, parsed, directory, *arguments = sys.argv[1:]
    sys.stdout.reconfigure(newline="\n")
    directory = Path(directory).resolve()
    config = json.loads(Path(parsed).read_bytes())
    plugins = list(plugins_in_order(binary, directory, config, ()))
    servers = listeners(plugins)
    if mode == "trial":
        dns, api, plan = arguments
        prepare_trial(config, plugins, servers, int(dns), int(api), plan)
    elif mode == "endpoints":
        dns_endpoints(servers)
    else:
        raise ValueError("неизвестный режим проверки слушателей")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, subprocess.SubprocessError) as error:
        raise SystemExit(f"ОШИБКА: {error}") from None
