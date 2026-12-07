#!/usr/bin/env python3
"""Keep the persisted mosdns cache only while its routing inputs match."""

import hashlib
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


ROUTING_FILES = (
    "bogus-ips.txt",
    "extra-ru.txt",
    "lists/ru-domains.txt",
    "lists/geoip-ru.txt",
)


def hash_config_tree(digest, binary, config_dir, config_file, work, parents=()):
    path = config_file.resolve(strict=True)
    if path in parents or len(parents) > 8:
        raise ValueError("циклический или слишком глубокий include")
    if not path.is_file():
        raise ValueError("конфигурация должна быть обычным файлом")
    contents = path.read_bytes()
    digest.update(b"config\0" + hashlib.sha256(contents).digest())

    # Use the same bytes for the fingerprint and native parsing. mosdns
    # resolves include paths relative to the service working directory.
    snapshot = work / ("input" + config_file.suffix)
    parsed = work / "config.json"
    snapshot.write_bytes(contents)
    subprocess.run(
        [binary, "config", "conv", "-i", snapshot, "-o", parsed], check=True,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30,
    )
    config = json.loads(parsed.read_bytes())
    parsed.unlink()
    includes = (config.get("include") or []) if isinstance(config, dict) else None
    if not isinstance(includes, list) or not all(isinstance(path, str) and path for path in includes):
        raise ValueError("некорректный список include")
    for include in includes:
        hash_config_tree(digest, binary, config_dir, config_dir / include, work, (*parents, path))


def route_digest(config_dir, config_file, binary):
    digest = hashlib.sha256()
    with tempfile.TemporaryDirectory(prefix="mosdns-cache-config-") as work:
        hash_config_tree(digest, binary, config_dir, config_file, Path(work))
    for relative in ROUTING_FILES:
        digest.update(relative.encode("ascii") + b"\0")
        try:
            contents = (config_dir / relative).read_bytes()
        except FileNotFoundError:
            digest.update(b"\0")
        else:
            digest.update(b"\1" + hashlib.sha256(contents).digest())
    return (digest.hexdigest() + "\n").encode("ascii")


def write_digest(stamp, digest):
    fd, temporary = tempfile.mkstemp(dir=stamp.parent, prefix=".cache-routes.")
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(digest)
        os.replace(temporary, stamp)
    finally:
        Path(temporary).unlink(missing_ok=True)


def prepare_cache(config_dir, config_file=None, binary="/usr/local/bin/mosdns"):
    state = config_dir / "state"
    if not state.is_dir():
        return

    stamp = state / "cache-routes.sha256"
    try:
        current = route_digest(config_dir, config_file or config_dir / "config.yaml", binary)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
        print("Не удалось вычислить отпечаток маршрутизации DNS. Запуск с пустым кешем.", file=sys.stderr)
        current = None
    if current is not None and stamp.is_file() and not stamp.is_symlink():
        try:
            with stamp.open("rb") as stream:
                if stream.read(len(current) + 1) == current:
                    return
        except OSError:
            pass

    # Remove the old data before publishing the new digest.
    cache = state / "public-cache.dump"
    if cache.is_symlink() or cache.is_file():
        cache.unlink(missing_ok=True)
        print("Сброшен сохранённый DNS-кэш для изменившейся маршрутизации.", file=sys.stderr)

    if current is None:
        stamp.unlink(missing_ok=True)
        return
    try:
        write_digest(stamp, current)
    except OSError as error:
        print(f"Не удалось сохранить отпечаток маршрутизации DNS: {error}", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3, 4):
        raise SystemExit(f"Использование: {sys.argv[0]} КАТАЛОГ_КОНФИГУРАЦИИ [ФАЙЛ_CONFIG_YAML [БИНАРНИК_MOSDNS]]")
    try:
        prepare_cache(*(Path(arg) for arg in sys.argv[1:]))
    except OSError as error:
        raise SystemExit(f"Не удалось подготовить сохранённый DNS-кэш: {error}") from None
