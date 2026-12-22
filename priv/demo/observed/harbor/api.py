#!/usr/bin/env python3
"""Harbor demo product: newline-free JSON CLI, persisted local-date schedules."""
import argparse
import calendar
import json
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo


def connect(path):
    db = sqlite3.connect(path)
    db.row_factory = sqlite3.Row
    db.executescript('''CREATE TABLE IF NOT EXISTS schedules (
      id TEXT PRIMARY KEY, account TEXT NOT NULL, zone TEXT NOT NULL,
      local_time TEXT NOT NULL, cadence TEXT NOT NULL, month_day INTEGER);
      CREATE TABLE IF NOT EXISTS deliveries (
      schedule_id TEXT NOT NULL, instant TEXT NOT NULL, local_date TEXT NOT NULL,
      PRIMARY KEY(schedule_id, instant));''')
    return db


def create(db, item):
    ZoneInfo(item['zone'])
    datetime.strptime(item['local_time'], '%H:%M')
    if item['cadence'] not in ('daily', 'monthly'):
        raise ValueError('cadence must be daily or monthly')
    if item['cadence'] == 'monthly' and not 1 <= item.get('month_day', 0) <= 31:
        raise ValueError('monthly schedule requires month_day 1..31')
    db.execute('INSERT INTO schedules VALUES (?,?,?,?,?,?)', tuple(item.get(k) for k in
               ('id', 'account', 'zone', 'local_time', 'cadence', 'month_day')))
    db.commit()
    return item


def run(db, start, end):
    start, end = (datetime.fromisoformat(x.replace('Z', '+00:00')) for x in (start, end))
    if start.tzinfo is None or end.tzinfo is None or end <= start:
        raise ValueError('ordered timezone-aware UTC bounds required')
    if end - start > timedelta(days=35):
        raise ValueError('window exceeds 35 days')
    if start.second or start.microsecond or end.second or end.microsecond:
        raise ValueError('minute-aligned bounds required')
    created = []
    for schedule in db.execute('SELECT * FROM schedules ORDER BY id').fetchall():
        cursor = start.astimezone(timezone.utc)
        while cursor < end:
            local = cursor.astimezone(ZoneInfo(schedule['zone']))
            due_day = min(schedule['month_day'] or 1, calendar.monthrange(local.year, local.month)[1])
            if local.strftime('%H:%M') == schedule['local_time'] and (
                    schedule['cadence'] == 'daily' or local.day == due_day):
                row = (schedule['id'], cursor.isoformat(), local.date().isoformat())
                result = db.execute('INSERT OR IGNORE INTO deliveries VALUES (?,?,?)', row)
                if result.rowcount:
                    created.append(dict(zip(('schedule_id', 'instant', 'local_date'), row)))
            cursor += timedelta(minutes=1)
    db.commit()
    return created


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--db', required=True)
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('init')
    create_parser = sub.add_parser('create')
    create_parser.add_argument('--json', required=True)
    seed = sub.add_parser('seed')
    seed.add_argument('--file', default='harbor/sources/schedules.json')
    runner = sub.add_parser('run')
    runner.add_argument('--start', required=True)
    runner.add_argument('--end', required=True)
    sub.add_parser('deliveries')
    args = parser.parse_args()
    try:
        with connect(args.db) as db:
            if args.command == 'init':
                output = {'initialized': True}
            elif args.command == 'create':
                output = create(db, json.loads(args.json))
            elif args.command == 'seed':
                output = [create(db, item) for item in json.loads(Path(args.file).read_text())]
            elif args.command == 'run':
                output = run(db, args.start, args.end)
            else:
                output = [dict(row) for row in db.execute('SELECT * FROM deliveries ORDER BY schedule_id, instant')]
        print(json.dumps({'ok': True, 'result': output}, sort_keys=True))
    except (ValueError, KeyError, sqlite3.Error, OSError) as error:
        print(json.dumps({'ok': False, 'error': str(error)}))
        raise SystemExit(1)


if __name__ == '__main__':
    main()
