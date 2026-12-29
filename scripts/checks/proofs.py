#!/usr/bin/env python3
"""The Kani proofs in the core still compile. Ordinary builds and tests skip them (`cfg(kani)`), so a
rule that is moved or renamed can leave its proof behind unnoticed. This compiles them against a
stand-in for Kani, which need not be installed; proving them is core/verification/README.md."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / 'core'
STAND_IN = 'pub fn any<T>() -> T { unimplemented!() }\npub fn assume(_: bool) {}\n'


def main():
    lib = (CORE / 'verification/src/lib.rs').read_text()
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        proofs = 0
        for f in (CORE / 'src').rglob('*.rs'):
            text = f.read_text(encoding='utf-8')
            proofs += text.count('#[kani::proof]')
            to = tmp / 'src' / f.relative_to(CORE / 'src')
            to.parent.mkdir(parents=True, exist_ok=True)
            # (the attributes only mean something to Kani itself; the lines keep their numbers)
            to.write_text(re.sub(r'#\[kani::[^\]]*\]', '', text), encoding='utf-8')
        crate = tmp / 'verification'
        (crate / 'src').mkdir(parents=True)
        (crate / 'src/lib.rs').write_text(lib)
        shutil.copy(CORE / 'verification/Cargo.lock', crate)
        manifest = (CORE / 'verification/Cargo.toml').read_text()
        (crate / 'Cargo.toml').write_text(manifest.replace('[dependencies]\n', '[dependencies]\nkani = { path = "../kani" }\n'))
        (tmp / 'kani/src').mkdir(parents=True)
        (tmp / 'kani/src/lib.rs').write_text(STAND_IN)
        (tmp / 'kani/Cargo.toml').write_text('[package]\nname = "kani"\nversion = "0.0.0"\nedition = "2021"\n')
        target = ROOT / 'build/cache/proofs-target'
        env = {**os.environ, 'RUSTFLAGS': '--cfg kani -A warnings', 'CARGO_TARGET_DIR': str(target)}
        r = subprocess.run(['cargo', 'check', '--quiet', '--manifest-path', str(crate / 'Cargo.toml')], cwd=ROOT, env=env)
    if r.returncode:
        sys.exit('proofs: they no longer compile (the paths above are copies of core/src)')
    print(f'proofs: {proofs} compile')


if __name__ == '__main__':
    main()
