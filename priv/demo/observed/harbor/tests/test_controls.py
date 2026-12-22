"""Ordinary product controls; boundary qualification belongs to independent QA."""
import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('harbor', Path(__file__).parents[1] / 'api.py')
harbor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(harbor)


class Controls(unittest.TestCase):
    def test_daily_persistence_and_retry(self):
        with tempfile.TemporaryDirectory() as directory:
            path = str(Path(directory) / 'control.sqlite')
            with harbor.connect(path) as db:
                harbor.create(db, dict(id='control', account='a01', zone='America/New_York',
                                       local_time='09:00', cadence='daily'))
                self.assertEqual(len(harbor.run(db, '2026-10-20T00:00Z', '2026-10-22T00:00Z')), 2)
            with harbor.connect(path) as db:
                self.assertEqual(harbor.run(db, '2026-10-20T00:00Z', '2026-10-22T00:00Z'), [])
                self.assertEqual(db.execute('SELECT count(*) FROM deliveries').fetchone()[0], 2)

    def test_monthly_regular_date(self):
        with harbor.connect(':memory:') as db:
            harbor.create(db, dict(id='monthly', account='a02', zone='Europe/London',
                                   local_time='09:15', cadence='monthly', month_day=15))
            self.assertEqual(len(harbor.run(db, '2026-10-14T00:00Z', '2026-10-17T00:00Z')), 1)


if __name__ == '__main__':
    unittest.main()
