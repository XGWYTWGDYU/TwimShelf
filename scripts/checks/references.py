#!/usr/bin/env python3
"""Source files named in the documents and in comments exist: a file that moves takes its mentions
with it. Checked are paths from the root of the repository (core/src/x.rs, scripts/x.py) and bare
names of Swift, Rust and C# files (MacPlayer.swift). Exits non-zero with every stale one."""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOP = r'(?:core|server|Apple|flutter|web|windows|extension|docker|docs|scripts|\.github)'
CODE = r'(?:swift|rs|cs|dart|ts|tsx|mjs|cjs|js|py|sh|ps1|h|cpp|yml|md|xcconfig)'
PATH = re.compile(rf'(?<![\w./~$}}-])({TOP}(?:/[\w.+-]+)*/[\w.+-]+\.{CODE})(?![\w/])')
NAME = re.compile(r'(?<![\w./*<-])([A-Za-z][\w+-]*\.(?:swift|rs|cs))(?![\w(/])')
TEXT = {'.md', '.swift', '.rs', '.cs', '.dart', '.ts', '.tsx', '.cjs', '.mjs', '.js', '.css', '.py', '.sh', '.ps1', '.h', '.cpp', '.yml', '.xcconfig', '.kt', '.kts', '.txt'}
# made by a build, never in git
MADE = {'flutter/app/android/key.properties'}
# a web address
HOSTS = {'rustup.rs'}
# a text of a test, not a mention
SKIP = {'core/src/record.rs', 'core/src/diagnostics/code.rs'}


def main():
    files = subprocess.check_output(['git', 'ls-files', '-co', '--exclude-standard'], cwd=ROOT, text=True).splitlines()
    files = [f for f in files if (ROOT / f).is_file()]
    known, names = set(files) | MADE, {Path(f).name for f in files}
    stale = []
    for f in files:
        if Path(f).suffix not in TEXT or f in SKIP or f == 'scripts/checks/references.py':
            continue
        for n, line in enumerate((ROOT / f).read_text(encoding='utf-8', errors='replace').splitlines(), 1):
            # in code only what a comment says; a document says it anywhere
            text = line if f.endswith(('.md', '.txt')) else ''.join(re.findall(r'(?://|#|/\*|^\s*\*|""")(.*)', line)[:1])
            for m in PATH.finditer(text):
                # (a path may start at the folder the file is in: web/README.md says app/src/…)
                if m[1] not in known and not any(str(p / m[1]) in known for p in Path(f).parents):
                    stale.append(f'{f}:{n}: {m[1]}')
            for m in NAME.finditer(text):
                if m[1] not in names and m[1] not in HOSTS:
                    stale.append(f'{f}:{n}: {m[1]}')
    if stale:
        print('\n'.join(stale))
        sys.exit(f'{len(stale)} mentions of files that do not exist')
    print(f'references: {len(files)} files, every source file they name exists')


if __name__ == '__main__':
    main()
