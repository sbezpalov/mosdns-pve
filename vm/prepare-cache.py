#!/usr/bin/env python3
"""Keep the persisted mosdns cache only while its routing inputs match."""

import hashlib
import os
import sys
import tempfile
from pathlib import Path


ROUTING_FILES = (
    "config.yaml",
    "conf.d/forward-local.yaml",
    "conf.d/forward-foreign.yaml",
    "bogus-ips.txt",
    "extra-ru.txt",
    "lists/ru-domains.txt",
    "lists/geoip-ru.txt",
)


def route_digest(config_dir):
    digest = hashlib.sha256()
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


def prepare_cache(config_dir):
    state = config_dir / "state"
    if not state.is_dir():
        return

    stamp = state / "cache-routes.sha256"
    current = route_digest(config_dir)
    if stamp.is_file() and not stamp.is_symlink():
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

    try:
        write_digest(stamp, current)
    except OSError as error:
        print(f"Не удалось сохранить отпечаток маршрутизации DNS: {error}", file=sys.stderr)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(f"Использование: {sys.argv[0]} КАТАЛОГ_КОНФИГУРАЦИИ")
    try:
        prepare_cache(Path(sys.argv[1]))
    except OSError as error:
        raise SystemExit(f"Не удалось подготовить сохранённый DNS-кэш: {error}") from None
