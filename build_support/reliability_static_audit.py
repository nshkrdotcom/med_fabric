#!/usr/bin/env python3
"""Conservative source audit; unresolved target interfaces deliberately fail."""
import argparse
import ast
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

p = argparse.ArgumentParser()
p.add_argument('--sdk', type=Path, required=True)
p.add_argument('--fabric', type=Path, default=Path(__file__).resolve().parents[1])
p.add_argument('--messages', type=Path)
a = p.parse_args()
roots = (a.sdk, a.fabric)
failures = 0

def report(status, name, detail=''):
    global failures
    print(f'{status}: {name}' + (f' — {detail}' if detail else ''))
    failures += status == 'FAIL'

def files(root):
    return sorted(p for p in root.rglob('*') if p.is_file() and not any(
        x in {'.git', '_build', 'deps', '__pycache__', 'node_modules'}
        for x in p.relative_to(root).parts))

expected = {'med_ex': '0.7.1', 'med_ex_opus': '0.4.1', 'med_ex_rtc': '0.3.3',
            'mf_exam': '0.6.1', 'mf_handheld': '0.6.1', 'mf_preview': '0.6.1'}
versions = [(a.sdk/'VERSION', '0.7.1'),
            (a.sdk/'extensions/med_ex_opus/VERSION', '0.4.1'),
            (a.sdk/'extensions/med_ex_rtc/VERSION', '0.3.3'),
            (a.fabric/'VERSION', '0.6.1')]
versions += [(a.fabric/d/'VERSION', '0.6.1') for d in (
    'apps/exam', 'apps/handheld', 'apps/preview', 'core/domain', 'core/store', 'core/interop')]
for path, version in versions:
    report('PASS' if path.is_file() and path.read_text().strip() == version else 'FAIL',
           str(path), version)
matrices = [json.loads((r/'build_support/release_matrix.json').read_text()) for r in roots]
for r, matrix in zip(roots, matrices):
    packages = {p['name']: p for p in matrix['packages']}
    good = {n: d['version'] for n, d in packages.items()} == expected
    good &= all(d['requirement'] == '~> '+expected[n] for n,d in packages.items())
    deps = {'mf_exam':['med_ex'], 'mf_handheld':['med_ex'],
            'mf_preview':['med_ex','med_ex_opus','med_ex_rtc']}
    good &= all(set(d['dependencies']) == set(deps.get(n, [])) for n,d in packages.items())
    report('PASS' if good else 'FAIL', r.name+' matrix package closure')
report('PASS' if matrices[0] == matrices[1] else 'FAIL', 'release matrix equality')
for d in ('apps/exam', 'apps/handheld', 'apps/preview', 'core/domain', 'core/store'):
    path = a.fabric/d/'mix.exs'
    report('PASS' if '~> 0.7.1' in path.read_text() else 'FAIL', d+' SDK requirement')
result = subprocess.run([sys.executable, str(a.fabric/'ops/verify_asset_hashes.py')],
                        capture_output=True, text=True)
report('PASS' if result.returncode == 0 else 'FAIL', 'Exam asset revision and pins', result.stdout.strip() or result.stderr.strip())
sql = a.fabric/'core/store/priv/sql/001_schema_v3.sql'
report('PASS' if sql.is_file() else 'FAIL', 'SQL baseline file', hashlib.sha256(sql.read_bytes()).hexdigest())
report('BLOCKED', 'actual installed SQL fingerprint', 'requires PostgreSQL and completed schema')
all_files = [(r,p) for r in roots for p in files(r)]
projects = [str(p.relative_to(r)) for r,p in all_files if p.name == 'mix.exs']
report('PASS' if len(projects) == 17 else 'FAIL', 'Mix project inventory', str(len(projects)))
for ext, kind in [('.py','Python AST'), ('.json','JSON parse'), ('.sh','shell syntax'), ('.js','JS syntax'), ('.mjs','MJS syntax')]:
    count = 0; bad=[]; skipped=[]
    for r,path in all_files:
        if path.suffix != ext: continue
        count += 1
        try:
            if ext == '.py': ast.parse(path.read_bytes(), filename=str(path))
            elif ext == '.json': json.loads(path.read_text())
            elif ext == '.sh':
                shell = 'sh' if path.read_bytes().splitlines()[0:1] == [b'#!/bin/sh'] else 'bash'
                subprocess.run([shell,'-n',str(path)],check=True,capture_output=True)
            else:
                if not shutil.which('node'): skipped.append(str(path)); continue
                # Browser files with import/export are modules even without package.json.
                text = path.read_text(); module = ext == '.mjs' or bool(re.search(r'^\s*(?:import|export)\s',text,re.M))
                cmd = ['node','--check']+(['--input-type=module'] if module else [])
                subprocess.run(cmd,input=text,text=True,check=True,capture_output=True)
        except (ValueError, SyntaxError, OSError, subprocess.CalledProcessError) as e:
            bad.append(f'{r.name}/{path.relative_to(r)}: {str(e)}')
    report('FAIL' if bad else 'NOT RUN' if skipped else 'PASS',kind,f'{count} files; '+ '; '.join(bad or skipped))
source = [(r,p,p.read_text(errors='replace')) for r,p in all_files if p.suffix in ('.ex','.exs')]
for label, pattern in [
    ('legacy CanonicalJSON.decode/1 (simple direct calls)',r'CanonicalJSON\.decode\([^,()\n]+\)'),
    ('old install_new definitions',r'\bdefp?\s+install_new\('),
    ('old Objects.link direct calls',r'\bObjects\.link\('),
    ('target typed Postgres API not yet substituted',r'\bPostgres\.transaction\('),
    ('target Control retirement',r'DeviceRootLock\.Control'),
    ('target control_ids retirement',r'\bcontrol_ids\b'),
    ('target control_class retirement',r'\bcontrol_class\b'),
    ('target database_busy retirement',r'\bdatabase_busy\b'),
    ('target preview_slot retirement',r'\bpreview_slot\b'),
    ('target finish_expiry retirement',r'\bfinish_expiry\b'),
]:
    hits=[f'{r.name}/{p.relative_to(r)}:{i}' for r,p,s in source for i,line in enumerate(s.splitlines(),1) if re.search(pattern,line)]
    report('FAIL' if hits else 'PASS',label,f'{len(hits)} matching lines'+(' (lexical candidates, not individually adjudicated): '+', '.join(hits[:12]) if hits else ''))
report('NOT RUN', 'full Elixir-aware arity, callback, import, struct and warning checks', 'no parser or BEAM compiler')
report('NOT RUN', 'native C compile, fixture regeneration, installed package contents, doc link verification', 'requires completed source and qualification environment')
if a.messages:
    for name in ('med_ex-commit-message.txt','med_fabric-commit-message.txt'):
        lines=(a.messages/name).read_text().splitlines()
        m=max(map(len,lines),default=0)
        report('PASS' if m<=80 and len(lines)>2 and lines[1]=='' else 'FAIL',name,f'maximum {m} characters')
else: report('NOT RUN','commit message length','pass --messages DIRECTORY')
report('BLOCKED','runtime and release acceptance','remaining source work and unavailable pinned runtime')
raise SystemExit(bool(failures))
