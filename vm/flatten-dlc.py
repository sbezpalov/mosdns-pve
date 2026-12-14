#!/usr/bin/env python3
"""Convert v2fly domain-list-community rules without extracting the archive."""

import gzip
import io
import re
import sys
import tarfile
from collections import defaultdict
from pathlib import Path


MAX_ARCHIVE_BYTES = 32 * 1024 * 1024
SITE_NAME = re.compile(r"[a-z0-9!-]+", re.ASCII | re.IGNORECASE)
ATTRIBUTE = re.compile(r"[a-z0-9!]+", re.ASCII | re.IGNORECASE)
RULE_TYPES = {"domain", "full", "keyword", "regexp"}
NO_ATTRIBUTES = frozenset()


def site_name(name):
    if not SITE_NAME.fullmatch(name):
        raise ValueError(f"invalid category name: {name!r}")
    return name.lower()


def read_categories(filename):
    with gzip.open(filename, "rb") as stream:
        tar_data = stream.read(MAX_ARCHIVE_BYTES + 1)
    if len(tar_data) > MAX_ARCHIVE_BYTES:
        raise ValueError("archive exceeds 32 MiB after decompression")

    categories = {}
    source_root = None
    with tarfile.open(fileobj=io.BytesIO(tar_data), mode="r:") as archive:
        for member in archive:
            parts = member.name.split("/")
            if len(parts) != 3 or parts[1] != "data":
                continue
            root, _, category = parts
            name = site_name(category)
            if source_root is None:
                source_root = root
            if root != source_root or name in categories:
                raise ValueError(f"ambiguous category: {member.name!r}")
            if member.type not in (tarfile.REGTYPE, tarfile.AREGTYPE) or member.sparse:
                raise ValueError(f"category is not a regular file: {member.name!r}")
            with archive.extractfile(member) as stream:
                categories[name] = stream.read().decode("utf-8")
    return categories


def attributes(tokens, prefix):
    if not tokens:
        return NO_ATTRIBUTES
    values = frozenset(token[len(prefix):].lower() for token in tokens if token.startswith(prefix))
    if any(not ATTRIBUTE.fullmatch(value) for value in values):
        raise ValueError(f"invalid attributes: {tokens!r}")
    return values or NO_ATTRIBUTES


def parse_categories(categories):
    entries = defaultdict(set, ((name, set()) for name in categories))
    includes = defaultdict(list)
    for name, content in categories.items():
        for number, line in enumerate(content.splitlines(), start=1):
            fields = line.partition("#")[0].split()
            if not fields:
                continue
            token, *flags = fields
            kind, sep, value = token.partition(":")
            kind, value = (kind.lower(), value) if sep else ("domain", kind)
            try:
                if kind == "include":
                    if any(not flag.startswith("@") for flag in flags):
                        raise ValueError("only attributes are allowed on an include")
                    positive = [flag for flag in flags if not flag.startswith("@-")]
                    includes[name].append((site_name(value), attributes(positive, "@"), attributes(flags, "@-")))
                else:
                    if kind not in RULE_TYPES or not value:
                        raise ValueError(f"invalid domain rule: {token!r}")
                    if any(not flag.startswith(("@", "&")) for flag in flags):
                        raise ValueError("expected an attribute or affiliation")
                    if kind != "regexp":
                        value = value.lower()
                    entry = (f"{kind}:{value}", attributes(flags, "@"))
                    entries[name].add(entry)
                    for flag in flags:
                        if flag.startswith("&"):
                            entries[site_name(flag[1:])].add(entry)
            except ValueError as error:
                raise ValueError(f"{name}:{number}: {error}") from error
    return entries, includes


def flatten(entries, includes, root):
    visited = set()
    rules = set()

    # Keep one iterator per active category instead of copying the entire
    # inclusion path and consuming a Python call frame for each edge.
    active = {}
    stack = [(iter([(site_name(root), NO_ATTRIBUTES, NO_ATTRIBUTES)]), NO_ATTRIBUTES, NO_ATTRIBUTES)]
    while stack:
        children, required, denied = stack[-1]
        child = next(children, None)
        if child is None:
            stack.pop()
            if stack:
                active.popitem()
            continue
        name, wanted, banned = child
        if name in active:
            raise ValueError(f"cyclic include: {' -> '.join((*active, name))}")
        if name not in entries:
            raise ValueError(f"unknown category: {name!r}")
        if wanted:
            required = required | wanted
        if banned:
            denied = denied | banned
        key = (name, required, denied)
        if key in visited:
            continue
        visited.add(key)
        rules.update(rule for rule, attrs in entries[name] if required <= attrs and not denied & attrs)
        active[name] = None
        stack.append((iter(includes[name]), required, denied))
    return sorted(rules)


def main(argv):
    if len(argv) not in (4, 6):
        raise SystemExit(f"Usage: {argv[0]} ARCHIVE RU_CATEGORY RU_OUTPUT [ADS_CATEGORY ADS_OUTPUT]")
    _, filename, ru_category, ru_output = argv[:4]
    try:
        entries, includes = parse_categories(read_categories(filename))
        outputs = [(flatten(entries, includes, ru_category), ru_output)]
        if len(argv) == 6:
            outputs.append((flatten(entries, includes, argv[4]), argv[5]))
        for rules, output in outputs:
            with Path(output).open("w", encoding="utf-8", newline="\n") as result:
                result.writelines(f"{rule}\n" for rule in rules)
    except (ValueError, OSError, EOFError, RecursionError, tarfile.TarError) as error:
        raise SystemExit(f"domain-list-community: {error}") from error


if __name__ == "__main__":
    main(sys.argv)
