"""Emulate `mosdns config conv` for the block YAML used in offline fixtures."""

import json
import os
import re
import sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
api = re.search(r'^api:\n  http: "([^"]+)"', text, re.M)
plugins = []
for block in re.split(r"\n  - tag: [^\n]+\n", text)[1:]:
    kind = re.search(r"^    type: (udp_server|tcp_server)\s*$", block, re.M)
    address = re.search(r'^      listen: "([^"]+)"', block, re.M)
    entry = re.search(r"^      entry: (\S+)", block, re.M)
    if kind and address:
        plugins.append(
            {"type": kind[1], "args": {"listen": address[1], "entry": entry[1] if entry else None}}
        )
if os.environ.get("MOCK_PARSE_LOCAL_HOSTS") == "1" and re.search(
    r"^  - tag: hosts_local\n    type: hosts\n    args:\n      files:\n        - hosts-home\.txt$",
    text,
    re.M,
):
    plugins.append(
        {"tag": "hosts_local", "type": "hosts", "args": {"files": ["hosts-home.txt"]}}
    )
with Path(sys.argv[2]).open("x", encoding="utf-8") as stream:
    json.dump({"api": {"http": api[1] if api else None}, "plugins": plugins}, stream)
