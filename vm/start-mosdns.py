#!/usr/bin/env python3
"""Run mosdns with the startup lock held until its configuration has been read."""

import errno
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
