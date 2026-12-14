import io
import runpy
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "vm" / "flatten-dlc.py"


class FlattenDlcTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.directory = Path(work.name)
        self.archive = self.directory / "fixture.tar.gz"
        self.ru = self.directory / "ru.txt"
        self.ads = self.directory / "ads.txt"

    def write_archive(self, files, extra=()):
        with tarfile.open(self.archive, "w:gz") as archive:
            for name, text in files.items():
                data = text.encode("utf-8")
                member = tarfile.TarInfo(f"fixture/data/{name}")
                member.size = len(data)
                archive.addfile(member, io.BytesIO(data))
            for member in extra:
                archive.addfile(member)

    def convert(self):
        return subprocess.run(
            [sys.executable, SCRIPT, self.archive, "category-ru", self.ru, "category-ads-all", self.ads],
            cwd=self.directory,
            capture_output=True,
            text=True,
            encoding="utf-8",
        )

    def test_inclusions_filters_and_affiliations(self):
        self.write_archive({
            "category-ru": "include:base\n",
            "category-ads-all": "include:base @ads @-skip\ninclude:affiliated\n",
            "base": "bank.example\nfull:ads.example @ads\ninclude:nested @ads\n",
            "nested": "tracker.example @ads\nignored.example @ads @skip\nnoattr.example\n",
            "affiliate-source": "other.example &affiliated\n",
        })
        result = self.convert()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.ru.read_bytes(), (
            b"domain:bank.example\ndomain:ignored.example\ndomain:tracker.example\nfull:ads.example\n"
        ))
        self.assertEqual(self.ads.read_bytes(), (
            b"domain:other.example\ndomain:tracker.example\nfull:ads.example\n"
        ))

    def test_unfiltered_rules_share_immutable_attributes(self):
        parse = runpy.run_path(str(SCRIPT))["parse_categories"]
        entries, _ = parse({"base": "one.example\ntwo.example &other\nthree.example @ads\n"})
        rules = dict(entries["base"])
        empty = rules["domain:one.example"]
        self.assertIsInstance(empty, frozenset)
        self.assertFalse(empty)
        self.assertIs(empty, rules["domain:two.example"])
        self.assertEqual(rules["domain:three.example"], {"ads"})

    def test_category_link_is_rejected(self):
        link = tarfile.TarInfo("fixture/data/category-ads-all")
        link.type = tarfile.SYMTYPE
        link.linkname = "category-ru"
        self.write_archive({"category-ru": "ru.example\n"}, [link])
        result = self.convert()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not a regular file", result.stderr)
        self.assertFalse(self.ru.exists())

    def test_archive_members_are_not_materialized(self):
        extra = tarfile.TarInfo("fixture/../unexpected.txt")
        self.write_archive({"category-ru": "ru.example\n", "category-ads-all": "ads.example\n"}, [extra])
        result = self.convert()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.directory / "unexpected.txt").exists())
        self.assertFalse((self.directory / "fixture").exists())

    def test_ru_only_without_ads_category(self):
        self.write_archive({"category-ru": "ru.example\n"})
        subprocess.run([sys.executable, str(SCRIPT), str(self.archive), "category-ru", str(self.ru)], check=True)
        self.assertEqual(self.ru.read_bytes(), b"domain:ru.example\n")
        self.assertFalse(self.ads.exists())

    def test_invalid_ads_include_preserves_both_outputs(self):
        self.ru.write_bytes(b"domain:old.ru\n")
        self.ads.write_bytes(b"domain:old.ads\n")
        self.write_archive({"category-ru": "new.ru\n", "category-ads-all": "include:missing\n"})
        result = self.convert()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unknown category", result.stderr)
        self.assertEqual(self.ru.read_bytes(), b"domain:old.ru\n")
        self.assertEqual(self.ads.read_bytes(), b"domain:old.ads\n")

    def test_missing_and_cyclic_includes_fail(self):
        for rule, expected_error in (
            ("include:missing", "unknown category"),
            ("include:category-ru @ads", "cyclic include"),
        ):
            with self.subTest(rule=rule):
                self.write_archive({"category-ru": rule, "category-ads-all": "ads.example\n"})
                result = self.convert()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(expected_error, result.stderr)

    def test_deep_includes_and_shared_categories(self):
        depth = 1200
        files = {f"c{i}": f"include:c{i + 1}\n" for i in range(depth)}
        files.update({
            "category-ru": "include:c0 @ru\ninclude:c0 @other\n",
            "category-ads-all": "include:c0 @-ru\n",
            f"c{depth}": "a.example @ru\nb.example @other\nc.example\n",
        })
        self.write_archive(files)
        result = self.convert()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.ru.read_bytes(), b"domain:a.example\ndomain:b.example\n")
        self.assertEqual(self.ads.read_bytes(), b"domain:b.example\ndomain:c.example\n")

        files[f"c{depth}"] = "include:c1199\n"
        self.write_archive(files)
        result = self.convert()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cyclic include", result.stderr)
        self.assertEqual(self.ru.read_bytes(), b"domain:a.example\ndomain:b.example\n")
        self.assertEqual(self.ads.read_bytes(), b"domain:b.example\ndomain:c.example\n")


if __name__ == "__main__":
    unittest.main()
