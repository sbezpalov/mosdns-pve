#!/usr/bin/env python3
"""Keep the persisted mosdns cache only while its routing inputs match."""

import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path


CACHE_DUMP = Path("state/public-cache.dump")
FILE_MATCHERS = {"qname", "cname", "resp_ip", "client_ip", "ptr_ip"}
AUTO_ROUTE_LISTS = {"lists/ru-domains.txt", "lists/geoip-ru.txt"}
# Only standalone literal assignments can be interpreted without running sh.
PROFILE_ASSIGNMENT = re.compile(
    r"(?:export[ \t]+)?([A-Za-z_][A-Za-z_0-9]*)="
    r"""('[^']*'|"[^"$`\\]*"|[^\s"'$`\\;|&()<>]*)(?:[ \t]+#.*)?"""
)


def should_preserve_auto_lists(config_dir: Path) -> bool:
    """Return True if update-lists.conf sets FLUSH_CACHE_ON_LIST_UPDATE=no."""
    conf = config_dir / "update-lists.conf"
    try:
        with open_regular(conf) as stream:
            text = stream.read().decode("utf-8")
    except (OSError, ValueError):
        return False
    preserve = False
    for raw in text.split("\n"):
        line = raw.removesuffix("\r").strip(" \t")
        if not line or line.startswith("#"):
            continue
        assignment = PROFILE_ASSIGNMENT.fullmatch(line)
        if assignment is None:
            return False
        key, value = assignment.groups()
        if key == "FLUSH_CACHE_ON_LIST_UPDATE":
            preserve = value.lower() in ("no", "'no'", '"no"')
    return preserve


def open_regular(path):
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_BINARY", 0)
    stream = os.fdopen(os.open(path, flags), "rb")
    if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
        stream.close()
        raise ValueError("вход маршрутизации должен быть обычным файлом")
    return stream


def strings(value):
    if isinstance(value, str):
        return [value]
    if value is None:
        return []
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        raise ValueError("некорректный список строк конфигурации")
    return value


def hash_config_tree(digest, binary, config_dir, config_file, work, parents=()):
    path = config_file.resolve(strict=True)
    if path in parents or len(parents) > 8:
        raise ValueError("циклический или слишком глубокий include")
    with open_regular(path) as stream:
        contents = stream.read()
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
    if not isinstance(config, dict):
        raise ValueError("некорректная конфигурация")
    # mosdns splits scalar include on commas, leaving list elements literal.
    includes = config.get("include")
    if isinstance(includes, str):
        includes = includes.split(",") if includes else []
    for include in strings(includes):
        yield from hash_config_tree(digest, binary, config_dir, config_dir / include, work, (*parents, path))
    yield from config.get("plugins") or []


def exec_reference(rule):
    parts = rule.get("exec", "").split(None, 1)
    if not parts:
        return "", ""
    command = parts[0]
    argument = parts[1].strip() if len(parts) > 1 else ""
    if command.startswith("$"):
        return "call", command[1:]
    if command == "mark":
        return "mark", ""
    if command in {"jump", "goto"}:
        return command, argument
    return "", ""


def upstream_marks(plugins, sequences, calls, cached):
    # A mark set before a sequence call survives entry into a fallback branch.
    # Only inspect the caller prefix leading to the cache. Filters applied to
    # the returned answer do not affect the cached value.
    callers = {}
    setters = set()
    for tag, edges in calls.items():
        for index, (op, target) in enumerate(edges):
            if op == "mark":
                setters.add(tag)
            if target:
                callers.setdefault(target, []).append((tag, index))
    for tag, plugin in plugins.items():
        if plugin["type"] == "fallback":
            args = plugin["args"]
            for branch in ("primary", "secondary"):
                callers.setdefault(args[branch], []).append((tag, 0))
    # A conditional call can delegate the mark to a nested sequence. Track
    # both the call condition and the files read by that helper.
    pending = list(setters)
    while pending:
        for tag, _ in callers.get(pending.pop(), ()):
            if tag not in setters:
                setters.add(tag)
                pending.append(tag)
    pending = list(cached)
    visited = set()
    prefixes = {}
    while pending:
        target = pending.pop()
        if target in visited:
            continue
        visited.add(target)
        for tag, end in callers.get(target, ()):
            pending.append(tag)
            prefixes[tag] = max(prefixes.get(tag, 0), end)
    for tag, end in prefixes.items():
        for index, (op, target) in enumerate(calls.get(tag, ())[:end]):
            if op == "mark" or target in setters:
                yield sequences[tag][index], target


def routing_files(config_dir, plugins, preserve_auto_lists=False):
    dump = (config_dir / CACHE_DUMP).resolve()
    caches = {
        tag for tag, plugin in plugins.items()
        if plugin["type"] == "cache" and (config_dir / (plugin.get("args") or {}).get("dump_file", "")).resolve() == dump
    }
    sequences = {tag: plugin.get("args") or [] for tag, plugin in plugins.items() if plugin["type"] == "sequence"}
    calls = {tag: [exec_reference(rule) for rule in rules] for tag, rules in sequences.items()}
    pending = [tag for tag, edges in calls.items() if any(op == "call" and target in caches for op, target in edges)]
    jump_callers = {}
    goto_callers = {}
    for caller, edges in calls.items():
        for op, target in edges:
            if op == "jump":
                jump_callers.setdefault(target, set()).add(caller)
            elif op == "goto":
                goto_callers.setdefault(target, set()).add(caller)
    visited = set()
    files = set()
    rules = []
    for rule, helper in upstream_marks(plugins, sequences, calls, pending):
        rules.append(rule)
        if helper:
            pending.append(helper)
    # The cache wraps the rest of its sequence. Follow the branches that can
    # produce its response. A jump can return into the caller while a cache
    # fill is still running; a goto chain transfers execution into the cached
    # sequence after evaluating earlier matchers or marks.
    while pending or rules:
        if rules:
            for match in strings(rules.pop().get("matches")):
                parts = match.strip().removeprefix("!").lstrip().split(None, 1)
                if not parts:
                    continue
                matcher = parts[0]
                value = parts[1] if len(parts) > 1 else ""
                if matcher.startswith("$"):
                    pending.append(matcher[1:])
                elif matcher in FILE_MATCHERS:
                    words = value.split()
                    pending.extend(word[1:] for word in words if word.startswith("$"))
                    files.update(word[1:] for word in words if word.startswith("&"))
            continue
        tag = pending.pop()
        if tag in visited or tag not in plugins:
            continue
        visited.add(tag)
        plugin = plugins[tag]
        kind = plugin["type"]
        args = plugin.get("args")
        if kind == "sequence":
            pending.extend(target for _, target in calls[tag] if target)
            pending.extend(jump_callers.get(tag, ()))
            pending.extend(goto_callers.get(tag, ()))
            rules.extend(sequences[tag])
        elif kind == "fallback":
            pending.extend((args["primary"], args["secondary"]))
        elif kind in {"domain_set", "ip_set", "hosts", "arbitrary"}:
            args = args or {}
            files.update(strings(args.get("files")))
            pending.extend(strings(args.get("sets")))
    if preserve_auto_lists:
        files -= AUTO_ROUTE_LISTS
    return sorted(files)


def route_digest(config_dir, config_file, binary, preserve_auto_lists=False):
    digest = hashlib.sha256()
    if preserve_auto_lists:
        digest.update(b"preserve-auto-lists\0")
    with tempfile.TemporaryDirectory(prefix="mosdns-cache-config-") as work:
        plugins = {
            plugin["tag"]: plugin for plugin in hash_config_tree(digest, binary, config_dir, config_file, Path(work))
            if plugin.get("tag")
        }
    for name in routing_files(config_dir, plugins, preserve_auto_lists=preserve_auto_lists):
        checksum = hashlib.sha256()
        with open_regular(config_dir / name) as stream:
            for block in iter(lambda: stream.read(128 * 1024), b""):
                checksum.update(block)
        digest.update(b"file\0" + name.encode("utf-8") + b"\0" + checksum.digest())
    return (digest.hexdigest() + "\n").encode("ascii")


def write_digest(stamp, digest):
    fd, temporary = tempfile.mkstemp(dir=stamp.parent, prefix=".cache-routes.")
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(digest)
        os.replace(temporary, stamp)
    finally:
        Path(temporary).unlink(missing_ok=True)


def prepare_cache(config_dir, config_file=None, binary="/usr/local/bin/mosdns", preserve_auto_lists=None):
    state = config_dir / "state"
    if not state.is_dir():
        return

    # The state directory may point at a volume. The dump itself must be
    # a regular file, even when its routing stamp still matches.
    cache = config_dir / CACHE_DUMP
    try:
        mode = cache.lstat().st_mode
    except FileNotFoundError:
        pass
    else:
        if stat.S_ISLNK(mode):
            cache.unlink()
            print("Удалена символическая ссылка вместо файла DNS-кеша.", file=sys.stderr)
        elif not stat.S_ISREG(mode):
            raise ValueError("public-cache.dump должен быть обычным файлом")

    if preserve_auto_lists is None:
        preserve_auto_lists = should_preserve_auto_lists(config_dir)

    stamp = state / "cache-routes.sha256"
    try:
        current = route_digest(
            config_dir,
            config_file or config_dir / "config.yaml",
            binary,
            preserve_auto_lists=preserve_auto_lists,
        )
    except (OSError, RuntimeError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError):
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
    if cache.is_symlink() or cache.is_file():
        cache.unlink(missing_ok=True)
        print("Сброшен сохранённый DNS-кэш для изменившейся маршрутизации.", file=sys.stderr)

    # A directory can never match the stamp on the next start. Keep its contents.
    if not stamp.is_symlink() and stamp.is_dir():
        print("Вместо cache-routes.sha256 найден каталог. Запуск с пустым кешем.", file=sys.stderr)
        return
    if current is None:
        stamp.unlink(missing_ok=True)
        return
    try:
        write_digest(stamp, current)
    except OSError as error:
        # A later rollback must not trust a new dump under the previous stamp.
        stamp.unlink(missing_ok=True)
        print(f"Не удалось сохранить отпечаток маршрутизации DNS: {error}", file=sys.stderr)


if __name__ == "__main__":
    raw_args = sys.argv[1:]
    flag_preserve = None
    pos_args = []
    for item in raw_args:
        if item == "--preserve-auto-lists":
            flag_preserve = True
        else:
            pos_args.append(item)
    if len(pos_args) not in (1, 2, 3):
        raise SystemExit(
            f"Использование: {sys.argv[0]} [--preserve-auto-lists] КАТАЛОГ_КОНФИГУРАЦИИ [ФАЙЛ_CONFIG_YAML [БИНАРНИК_MOSDNS]]"
        )
    try:
        cfg_dir = Path(pos_args[0])
        cfg_file = Path(pos_args[1]) if len(pos_args) >= 2 else None
        mosdns_bin = pos_args[2] if len(pos_args) >= 3 else "/usr/local/bin/mosdns"
        prepare_cache(cfg_dir, cfg_file, mosdns_bin, preserve_auto_lists=flag_preserve)
    except (OSError, ValueError) as error:
        raise SystemExit(f"Не удалось подготовить сохранённый DNS-кэш: {error}") from None
