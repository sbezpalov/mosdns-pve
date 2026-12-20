"""Exercise the Markdown layout of the kit and standalone MCP release."""

import shutil
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / ".github/scripts"))
from package_docs import prepare_docs


class ReleaseDocsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.pkg = Path(temp.name)

    def test_kit(self):
        doc = self.pkg / "README.md"
        doc.write_text("[guide](mcp/README.md) [rules](AGENTS.md)", encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "mcp/README.md"):
            prepare_docs(self.pkg, ".", "https://example.org/blob/v1")
        (self.pkg / "mcp").mkdir()
        (self.pkg / "mcp/README.md").touch()
        prepare_docs(self.pkg, ".", "https://example.org/blob/v1")
        self.assertEqual(doc.read_text(encoding="utf-8"),
                         "[guide](mcp/README.md) [rules](https://example.org/blob/v1/AGENTS.md)")

    def test_standalone_mcp(self):
        for name in ("README.md", "mosdns-mcp.env.example"):
            shutil.copy(ROOT / "mcp" / name, self.pkg)
        prepare_docs(self.pkg, "mcp", "https://example.org/blob/v1")
        text = (self.pkg / "README.md").read_text(encoding="utf-8")
        self.assertIn("](https://example.org/blob/v1/README.md#ads-filter)", text)
        self.assertIn("](mosdns-mcp.env.example)", text)
        self.assertNotIn("](../", text)


if __name__ == "__main__":
    unittest.main()
