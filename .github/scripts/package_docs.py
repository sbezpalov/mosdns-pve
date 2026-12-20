"""Keep bundled Markdown links local and pin repository-only links to the release."""

import os
import posixpath
import re
import sys
from pathlib import Path
from urllib.parse import quote, unquote


def prepare_docs(package, source, base_url):
    external = {"AGENTS.md", ".ai/README.md", "CONTRIBUTING.md", "tests/test_dns_offline.py"}
    if source == "mcp":
        external = {"README.md", "docs/adr/0001-mcp-api-auth-and-tls.md"}
    for doc in package.rglob("*.md"):
        parent = doc.relative_to(package).parent.as_posix()

        def replace(match):
            link = match[1]
            path, _, fragment = link.partition("#")
            if not path or ":" in path:
                return match[0]
            target = posixpath.normpath(posixpath.join(parent, unquote(path)))
            if not target.startswith(("../", "/")) and (package / target).is_file():
                return match[0]
            # In the standalone MCP archive mcp/README.md moves up one level.
            repo_path = posixpath.normpath(posixpath.join(source, target))
            if repo_path not in external or not Path(repo_path).is_file():
                raise ValueError(f"{doc}: broken link {link}")
            anchor = f"#{fragment}" if fragment else ""
            return f"]({base_url}/{quote(repo_path)}{anchor})"

        text = doc.read_text(encoding="utf-8")
        updated = re.sub(r"\]\(([^)\s]+)\)", replace, text)
        if updated != text:
            doc.write_bytes(updated.encode("utf-8"))


if __name__ == "__main__":
    url = f"https://github.com/{os.environ['GITHUB_REPOSITORY']}/blob/{os.environ['GITHUB_REF_NAME']}"
    prepare_docs(Path(sys.argv[1]), sys.argv[2], url)
