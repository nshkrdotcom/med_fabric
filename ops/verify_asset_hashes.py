#!/usr/bin/env python3
"""Check the actual published Exam asset inventory against its startup pins."""
import hashlib
from pathlib import Path
import re
import sys
root=Path(__file__).resolve().parents[1]
source=(root/'apps/exam/lib/mf_exam/exam_application.ex').read_text()
revision=re.search(r'@asset_revision\s+"([^"]+)"',source)
block=re.search(r'@asset_hashes\s*%\{([^}]+)\}',source,re.S)
try:
 assert revision and block,'asset pin declarations absent'
 assert revision[1]==(root/'apps/exam/VERSION').read_text().strip(),'asset revision differs from package'
 entries=re.findall(r'"([a-z_]+\.js)"\s*=>\s*"([0-9a-f]{64})"',block[1])
 assert len(entries)==3 and {x[0] for x in entries}=={'exam.js','acquisition.js','acquisition_worklet.js'},'asset inventory mismatch'
 for name,expected in entries:
  path=root/'apps/exam/priv/static'/name
  assert path.is_file() and not path.is_symlink(),name
  assert hashlib.sha256(path.read_bytes()).hexdigest()==expected,'hash mismatch: '+name
 print('PASS Exam asset revision and all 3 SHA-256 pins')
except (AssertionError,OSError) as error:
 print('FAIL Exam assets: '+str(error),file=sys.stderr);raise SystemExit(1)
