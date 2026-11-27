#!/usr/bin/env python3
"""Sign every bundled Mach-O without changing Python package sources."""
import os, subprocess, sys
from pathlib import Path
MAGIC={b'\xfe\xed\xfa\xce',b'\xce\xfa\xed\xfe',b'\xfe\xed\xfa\xcf',b'\xcf\xfa\xed\xfe',b'\xca\xfe\xba\xbe',b'\xbe\xba\xfe\xca',b'\xca\xfe\xba\xbf',b'\xbf\xba\xfe\xca'}
root=Path(sys.argv[1]); identity=sys.argv[2] if len(sys.argv)>2 else '-'
for p in root.rglob('*'):
    if p.is_symlink() or not p.is_file():continue
    with p.open('rb') as f: magic=f.read(4)
    if magic in MAGIC:
        subprocess.run(['/usr/bin/codesign','--force','--sign',identity,str(p)],check=True,stdout=subprocess.DEVNULL)
