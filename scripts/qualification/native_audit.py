#!/usr/bin/env python3
"""Run the exact product core's chain/receipt auditor through a SELECT-only login.

The product-native collector owns this process. It never shares a target cookie,
starts the gateway, creates a database or migrates a schema. Dependencies must
already be prepared for the independently pinned source checkout.
"""
import argparse
import os
from pathlib import Path
import subprocess
from verify import load, require


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--core-dir', type=Path, required=True)
    parser.add_argument('--rds-ca', type=Path)
    args = parser.parse_args()
    capture = load(Path(os.environ['IXBENCH_CAPTURE']), maximum=1_073_741_824)
    candidate = capture['manifest']['candidate']
    source = args.core_dir.resolve()
    revision = subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=source, text=True).strip()
    require(revision == (candidate['core_revision'] or candidate['source_revision']), 'Native auditor source differs from the measured core')
    require(subprocess.check_output(['git', 'status', '--porcelain'], cwd=source, text=True) == '', 'Native auditor source must be clean')
    require(os.environ.get('IXWAY_QUALIFICATION_DATABASE_URL'), 'Dedicated native SELECT observer credential missing')
    env = {**os.environ, 'MIX_ENV': 'test', 'ERL_FLAGS': '+S 2:2', 'IXBENCH_NATIVE_DATABASE_URL': os.environ['IXWAY_QUALIFICATION_DATABASE_URL']}
    if os.environ.get('IXWAY_QUALIFICATION_RDS_CA'):
        env['IXBENCH_NATIVE_RDS_CA'] = os.environ['IXWAY_QUALIFICATION_RDS_CA']
    if args.rds_ca:
        env['IXBENCH_NATIVE_RDS_CA'] = str(args.rds_ca.resolve())
    result = subprocess.run(['mix', 'run', '--no-start', str(Path(__file__).with_suffix('.exs').resolve())], cwd=source, env=env, timeout=180)
    require(result.returncode == 0, 'Native source auditor did not complete')


if __name__ == '__main__':
    main()
