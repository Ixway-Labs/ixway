"""Image-scan exceptions are narrow, reviewed and expire."""
from datetime import date
import importlib.util
import json
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("scan_exceptions", ROOT / "deploy/wolfi/scan_exceptions.py")
exceptions = importlib.util.module_from_spec(spec)
spec.loader.exec_module(exceptions)


class ScanExceptionsTest(unittest.TestCase):
    today = date(2026, 12, 17)
    entry = {"vulnerability": "CVE-2026-1", "package": "glibc-2.44", "reason": "Fixed in the locked build.",
             "reviewed_by": ["example-reviewer"], "reviewed": "2026-12-17", "expires": "2027-01-16"}

    def render(self, today=None, **changes):
        return exceptions.config({"exceptions": [self.entry | changes]}, today or self.today)

    def test_an_exception_only_ignores_the_cpe_match_for_its_package(self):
        self.assertEqual(self.render(), {"ignore": [
            {"vulnerability": "CVE-2026-1", "match-type": "cpe-match", "package": {"name": "glibc-2.44"},
             "reason": "Fixed in the locked build."}]})
        self.assertEqual(exceptions.config({"exceptions": []}, self.today), {"ignore": []})

    def test_an_exception_fails_the_build_on_its_expiry_date(self):
        self.render(today=date(2027, 1, 15))
        for today in (date(2027, 1, 16), date(2027, 3, 1)):
            with self.subTest(today=today), self.assertRaisesRegex(ValueError, "expired on 2027-01-16"):
                self.render(today=today)

    def test_an_exception_needs_a_bounded_review(self):
        for changes in ({"expires": "2027-01-17"}, {"reviewed": "2026-12-18"}, {"reviewed_by": []},
                        {"reviewed_by": [""]}, {"reason": " "}, {"package": ""},
                        {"vulnerability": "*"}, {"vulnerability": "CVE-2026-1 "}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.render(**changes)
        with self.assertRaises(ValueError):
            exceptions.config({"exceptions": [{k: v for k, v in self.entry.items() if k != "reason"}]}, self.today)
        with self.assertRaises(ValueError):
            exceptions.config({"exceptions": [self.entry | {"fix-state": "unknown"}]}, self.today)

    def test_the_checked_in_record_is_well_formed(self):
        record = json.loads(exceptions.RECORD.read_text())
        for entry in record["exceptions"]:
            exceptions.check(entry, date.fromisoformat(entry["reviewed"]))


if __name__ == "__main__":
    unittest.main()
