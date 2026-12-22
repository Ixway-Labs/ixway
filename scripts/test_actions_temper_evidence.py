"""Evidence boundaries for append-only CI history; no Mix or GitHub required."""

import json
from pathlib import Path
import tempfile
import unittest

from temper_evidence import baseline, export


class TemperEvidenceTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.history = self.root / "history"
        self.history.mkdir()
        self.marker = self.root / "baseline.json"
        self.output = self.root / "evidence"

    def test_exports_only_appended_bytes_and_new_partition_including_suite_and_failure_tail(self):
        path = self.history / "history-1.jsonl"
        inherited = b'{"run_id":"old"}\n'
        fresh = b'{"run_id":"new","status":"failed"}\n{"kind":"suite"}\n{"partial":'
        path.write_bytes(inherited)
        baseline(self.history, self.marker)
        path.write_bytes(inherited + fresh)
        (self.history / "history-2.jsonl").write_bytes(b'{"run_id":"probe"}\n')
        (self.history / "report.txt").write_text("inherited report")
        stress = self.root / "stress"
        stress.mkdir()
        (stress / "seed-41000.log").write_text("original failed attempt")

        export(self.history, self.marker, self.output, stress)

        self.assertEqual((self.output / path.name).read_bytes(), fresh)
        self.assertEqual((self.output / "history-2.jsonl").read_bytes(), b'{"run_id":"probe"}\n')
        self.assertEqual((self.output / "stress/seed-41000.log").read_text(), "original failed attempt")
        self.assertFalse((self.output / "report.txt").exists())
        self.assertEqual(path.read_bytes(), inherited + fresh)

    def test_cold_cache_exports_all_new_history(self):
        baseline(self.history, self.marker)
        (self.history / "history-0.jsonl").write_bytes(b"new\n")
        export(self.history, self.marker, self.output)
        self.assertEqual((self.output / "history-0.jsonl").read_bytes(), b"new\n")

    def test_unchanged_history_fails_freshness_but_keeps_stress_evidence(self):
        (self.history / "history-0.jsonl").write_bytes(b"old\n")
        baseline(self.history, self.marker)
        stress = self.root / "stress"
        stress.mkdir()
        (stress / "attempt.log").write_text("failed before recording")
        with self.assertRaisesRegex(ValueError, "no fresh"):
            export(self.history, self.marker, self.output, stress)
        self.assertEqual(json.loads((self.output / "recording.json").read_text())["bytes"], 0)
        self.assertTrue((self.output / "stress/attempt.log").exists())
        self.assertFalse((self.output / "history-0.jsonl").exists())

    def test_missing_baseline_is_not_a_cold_cache(self):
        (self.history / "history-0.jsonl").write_bytes(b"old\n")
        with self.assertRaises(FileNotFoundError):
            export(self.history, self.marker, self.output)
        self.assertFalse((self.output / "history-0.jsonl").exists())
        self.assertEqual(json.loads((self.output / "recording.json").read_text()),
                         {"recording_error": "FileNotFoundError"})

    def test_replaced_truncated_and_missing_history_refuse_to_export_inherited_results(self):
        for replacement in (b"short", b"replaced-and-longer-than-original", None):
            with self.subTest(replacement=replacement):
                output = self.root / f"evidence-{len(replacement) if replacement else 0}"
                path = self.history / "history-0.jsonl"
                path.write_bytes(b"original history\n")
                baseline(self.history, self.marker)
                if replacement is None:
                    path.unlink()
                else:
                    path.write_bytes(replacement)
                with self.assertRaises(ValueError):
                    export(self.history, self.marker, output)
                self.assertFalse((output / path.name).exists())
                self.assertTrue((output / "recording.json").exists())

    def test_integrity_failure_preserves_stress_logs_without_exporting_inherited_history(self):
        path = self.history / "history-0.jsonl"
        path.write_bytes(b"original\n")
        baseline(self.history, self.marker)
        path.write_bytes(b"rewritten\n")
        stress = self.root / "stress"
        stress.mkdir()
        (stress / "attempt.log").write_text("failed attempt")
        with self.assertRaisesRegex(ValueError, "changed"):
            export(self.history, self.marker, self.output, stress)
        self.assertEqual((self.output / "stress/attempt.log").read_text(), "failed attempt")
        self.assertFalse((self.output / path.name).exists())


if __name__ == "__main__":
    unittest.main()
