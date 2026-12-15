#!/usr/bin/env python3
"""Run mosdns with the startup lock held until its configuration has been read."""

import errno
import ipaddress
import json
import os
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path


STARTUP_FD = 5
STARTUP_TIMEOUT = 30


def wait_for_load(pidfd, fifo):
    process = select.poll()
    process.register(pidfd, select.POLLIN)
    deadline = time.monotonic() + STARTUP_TIMEOUT
    while time.monotonic() < deadline:
        if process.poll(0):
            return False
        try:
            fd = os.open(fifo, os.O_WRONLY | os.O_NONBLOCK)
        except OSError as error:
            if error.errno != errno.ENXIO:
                raise
            process.poll(25)
            continue
        with os.fdopen(fd, "wb") as stream:
            stream.write(b"127.0.0.1/32\n")
        return True
    raise TimeoutError("mosdns не завершил чтение конфигурации")


def hold_lock(pidfd, fifo, stage, ready_file):
    try:
        loaded = wait_for_load(pidfd, fifo)
    except OSError as error:
        print(f"ОШИБКА: {error}", file=sys.stderr)
        # Если чтение не завершилось, освобождаем блокировку только после остановки процесса.
        try:
            signal.pidfd_send_signal(pidfd, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except OSError as error:
            print(f"ОШИБКА: не удалось остановить mosdns: {error}", file=sys.stderr)
        process = select.poll()
        process.register(pidfd, select.POLLIN)
        process.poll()
    else:
        if loaded and ready_file is not None:
            try:
                ready_file.touch(exist_ok=False)
            except OSError as error:
                print(f"ПРЕДУПРЕЖДЕНИЕ: не удалось отметить готовность восстановления: {error}", file=sys.stderr)
    finally:
        shutil.rmtree(stage, ignore_errors=True)
        os.close(STARTUP_FD)
        os._exit(0)


def validate_ads_exceptions(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError(f"{path}: требуется обычный файл")
    label = re.compile(r"[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?", re.I | re.ASCII)
    with path.open(encoding="utf-8") as lines:
        for number, line in enumerate(lines, 1):
            rule = line.partition("#")[0].strip()
            if not rule:
                continue
            name = rule.removeprefix("full:")
            if (not rule.startswith("full:") or len(name) > 253 or "." not in name
                    or not all(label.fullmatch(part) for part in name.split("."))):
                raise ValueError(f"{path}:{number}: ожидается full:имя.домен")


def proxy_settings(path):
    if path.is_symlink():
        raise ValueError("dns-proxy.conf: символьная ссылка недопустима")
    if not path.exists():
        return None
    if not path.is_file() or path.stat().st_size > 4096:
        raise ValueError("dns-proxy.conf: ожидается обычный файл до 4096 байт")
    settings = {}
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep or key in settings or key not in {
            "DNS_PROXY_MODE", "DNS_PROXY_ADDR", "DNS_PROXY_THRESHOLD_MS",
        }:
            raise ValueError(f"dns-proxy.conf:{number}: некорректное или повторное поле")
        settings[key] = value
    mode = settings.get("DNS_PROXY_MODE")
    if mode == "direct":
        return None
    if mode != "proxy-fallback":
        raise ValueError("DNS_PROXY_MODE должен быть direct или proxy-fallback")
    endpoint = settings.get("DNS_PROXY_ADDR", "")
    host, _, port = endpoint.rpartition(":")
    try:
        ip = ipaddress.IPv4Address(host)
        if ip.is_unspecified or ip.is_multicast:
            raise ValueError
    except ValueError:
        raise ValueError("DNS_PROXY_ADDR должен иметь формат IPv4:порт") from None
    if not re.fullmatch(r"[1-9][0-9]{0,4}", port) or int(port) > 65535:
        raise ValueError("некорректный порт DNS_PROXY_ADDR")
    delay = settings.get("DNS_PROXY_THRESHOLD_MS", "800")
    if not re.fullmatch(r"[1-9][0-9]{0,3}", delay) or int(delay) > 5000:
        raise ValueError("DNS_PROXY_THRESHOLD_MS должен быть в диапазоне 1..5000")
    return endpoint, int(delay)


def proxy_chain(foreign, endpoint, delay):
    plugins = foreign["plugins"]
    groups = {}
    for plugin in plugins:
        tag = plugin.get("tag")
        if tag:
            if tag in groups:
                raise ValueError("повтор тега плагина в конфигурации proxy-fallback")
            groups[tag] = plugin
    route = groups["forward_foreign"]
    if route["type"] != "fallback":
        raise ValueError("ожидался стандартный fallback forward_foreign")
    added = []
    for tag, scheme in (("forward_doh", "https://"), ("forward_dot", "tls://")):
        group = groups[tag]
        args = group["args"]
        if group["type"] != "forward" or args.get("socks5") or args.get("enable_http3") or not args["upstreams"]:
            raise ValueError(f"несовместимая группа {tag}")
        for up in args["upstreams"]:
            if not up["addr"].startswith(scheme) or up.get("socks5") or up.get("enable_http3"):
                raise ValueError(f"нужен прямой TCP-канал для {tag}")
        # Сохраняем dial_addr, имя для TLS и настройки каждого резолвера.
        proxy_tag = "proxy_" + tag
        added.append({"tag": proxy_tag, "type": "forward",
                      "args": {**args, "socks5": endpoint}})
        added.append({"tag": "seq_" + proxy_tag, "type": "sequence", "args": [
            {"exec": "$" + proxy_tag}, {"matches": "!rcode 0 3", "exec": "drop_resp"},
        ]})
    added.append({"tag": "seq_direct_foreign", "type": "sequence", "args": [
        {"exec": "$direct_foreign"}, {"matches": "!rcode 0 3", "exec": "drop_resp"},
    ]})
    added.append({"tag": "proxy_foreign", "type": "fallback", "args": {
        "primary": "seq_proxy_forward_doh", "secondary": "seq_proxy_forward_dot", "threshold": 1200,
    }})
    added.append({"tag": "forward_foreign", "type": "fallback", "args": {
        "primary": "seq_direct_foreign", "secondary": "proxy_foreign", "threshold": delay,
    }})
    # forward_foreign replaces the original route. All other tags must be free.
    reserved = {p["tag"] for p in added} - {"forward_foreign"}
    reserved.add("direct_foreign")
    if not reserved.isdisjoint(groups):
        raise ValueError("занят тег, необходимый для proxy-fallback")
    pos = plugins.index(route) + 1
    route["tag"] = "direct_foreign"
    plugins[pos:pos] = added


def prepare_proxy(binary, directory, data, stage, account):
    settings = proxy_settings(directory / "conf.d/dns-proxy.conf")
    if settings is None:
        return
    rel = "conf.d/forward-foreign.yaml"
    includes = data.get("include")
    # mosdns_kit.py разворачивает include при подготовке пробных слушателей.
    if not includes:
        try:
            proxy_chain(data, *settings)
        except (KeyError, TypeError, AttributeError) as error:
            raise ValueError("несовместимый формат встроенных групп DNS") from error
        return
    if isinstance(includes, str):
        includes = includes.split(",")
    if not isinstance(includes, list) or includes.count(rel) != 1:
        raise ValueError("для proxy-fallback нужен один include conf.d/forward-foreign.yaml")
    target = stage / "foreign.json"
    subprocess.run([binary, "config", "conv", "-i", directory / rel, "-o", target],
                   check=True, stdout=subprocess.DEVNULL, timeout=STARTUP_TIMEOUT)
    foreign = json.loads(target.read_bytes())
    try:
        proxy_chain(foreign, *settings)
    except (KeyError, TypeError, AttributeError) as error:
        raise ValueError("несовместимый формат forward-foreign.yaml") from error
    target.write_text(json.dumps(foreign), encoding="utf-8")
    target.chmod(0o640)
    if account:
        os.chown(target, 0, account.pw_gid)
    includes[includes.index(rel)] = str(target)
    data["include"] = includes


def start(binary, directory, config, trial_port=None, ready_file=None):
    import pwd

    os.fstat(STARTUP_FD)
    config = config.absolute()
    expected_api = "127.0.0.1:9099"
    if trial_port is not None:
        port = int(trial_port)
        if not 1 <= port <= 65535:
            raise ValueError("некорректный порт API пробного запуска")
        expected_api = f"127.0.0.1:{port}"
    account = pwd.getpwnam("mosdns") if trial_port is None and os.geteuid() == 0 else None
    stage = Path(tempfile.mkdtemp(prefix=".startup.", dir=config.parent))
    try:
        runtime_config = stage / "config.json"
        subprocess.run(
            [binary, "config", "conv", "-i", config, "-o", runtime_config],
            check=True, stdout=subprocess.DEVNULL, timeout=STARTUP_TIMEOUT,
        )
        data = json.loads(runtime_config.read_text(encoding="utf-8"))
        if any(plugin.get("tag") == "ads_exceptions" for plugin in data.get("plugins") or []):
            validate_ads_exceptions(Path(directory) / "ads-exceptions.txt")
        api = data.get("api")
        if not isinstance(api, dict) or api.get("http") != expected_api:
            raise ValueError(f"API mosdns должен слушать только {expected_api}")
        prepare_proxy(binary, Path(directory), data, stage, account)
        fifo = stage / "loaded"
        os.mkfifo(fifo, 0o640)
        # mosdns читает include до корневого списка plugins и загружает plugins по порядку.
        data["plugins"] = (data.get("plugins") or []) + [
            {"type": "ip_set", "args": {"files": [str(fifo)]}},
        ]
        runtime_config.write_text(json.dumps(data), encoding="utf-8")
        runtime_config.chmod(0o640)
        if account:
            for path in (stage, runtime_config, fifo):
                os.chown(path, 0, account.pw_gid)
            stage.chmod(0o750)
            fifo.chmod(0o640)
        pidfd = os.pidfd_open(os.getpid())
        # После exec mosdns не ждёт наших детей. Промежуточный процесс завершается до exec.
        starter = os.fork()
        if starter == 0:
            try:
                if os.fork() == 0:
                    hold_lock(pidfd, fifo, stage, ready_file)
            except OSError:
                os._exit(1)
            os._exit(0)
        _, status = os.waitpid(starter, 0)
        if status != 0:
            raise OSError("не удалось запустить ожидание загрузки конфигурации")
    except BaseException:
        shutil.rmtree(stage, ignore_errors=True)
        raise

    # OpenRC и tini по-прежнему отслеживают исходный PID, который становится mosdns.
    os.close(pidfd)
    os.close(STARTUP_FD)
    if account:
        os.initgroups(account.pw_name, account.pw_gid)
        os.setgid(account.pw_gid)
        os.setuid(account.pw_uid)
    os.execv(binary, [binary, "start", "-c", runtime_config, "-d", directory])


if __name__ == "__main__":
    if len(sys.argv) not in (4, 5) and not (len(sys.argv) == 6 and sys.argv[4] == "--ready-file"):
        raise SystemExit(
            f"Использование: {sys.argv[0]} БИНАРНИК КАТАЛОГ CONFIG_YAML [ПРОБНЫЙ_API_PORT | --ready-file ПУТЬ]"
        )
    try:
        if len(sys.argv) == 6:
            start(sys.argv[1], sys.argv[2], Path(sys.argv[3]), ready_file=Path(sys.argv[5]).absolute())
        else:
            start(sys.argv[1], sys.argv[2], Path(sys.argv[3]), *sys.argv[4:])
    except (OSError, subprocess.SubprocessError, ValueError) as error:
        raise SystemExit(f"ОШИБКА: не удалось запустить mosdns: {error}") from None
