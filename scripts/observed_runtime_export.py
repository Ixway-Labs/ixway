"""Export only Linux Python standard library, shared libraries and timezone data.

Run INSIDE an already cached Linux builder image, with no network. No application
files, environment values, site-packages or credentials enter the archive.
The resulting scratch image is local qualification input, not a published image.
"""
import glob
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile

root = Path('/usr/local/lib/python3.11')
paths = {Path('/usr/local/bin/python3.11')}
for path in root.rglob('*'):
    if 'site-packages' not in path.parts and '__pycache__' not in path.parts:
        if path.is_file():
            paths.add(path)
for path in Path('/usr/share/zoneinfo').rglob('*'):
    if path.is_file():
        paths.add(path)
native = ['/usr/local/bin/python3.11'] + glob.glob(str(root / 'lib-dynload/*.so'))
for item in native:
    result = subprocess.run(['/usr/bin/ldd', item], check=True, text=True,
                            capture_output=True, env={'PATH': '/usr/bin:/bin'})
    for name in re.findall(r'(/[A-Za-z0-9_./+\-]+)', result.stdout):
        path = Path(name)
        if path.is_file():
            paths.add(path)
            paths.add(path.resolve())
for item in ['/etc/ld.so.cache', '/etc/localtime']:
    if Path(item).is_file():
        paths.add(Path(item))
        paths.add(Path(item).resolve())

with tarfile.open(fileobj=sys.stdout.buffer, mode='w|') as archive:
    for path in sorted(paths):
        # Materialize individual links rather than importing parent symlinks or
        # granting reads to another tree in the builder image.
        data = path.read_bytes()
        info = tarfile.TarInfo(str(path).lstrip('/'))
        info.size = len(data)
        info.mode = 0o755 if os.access(path, os.X_OK) else 0o644
        info.uid = info.gid = 0
        info.mtime = 0
        archive.addfile(info, io.BytesIO(data))
