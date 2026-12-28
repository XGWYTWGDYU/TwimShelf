#!/usr/bin/env python3
"""Packs CUDA for the apps to download (core/src/ai/cuda.rs), from build.sh or build.ps1 cuda-pack.

  cuda_pack.py <folder with the libraries> <platform> <output folder>

Writes TwimShelf-cuda-<pack>-<platform>.zip and a .json of the same name beside it with the ZIP's
size and SHA-256, which the app reads first. Both go into the release cuda-<pack>.
"""
import hashlib
import json
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACK = (ROOT / 'core/engines/llama/cuda-pack.txt').read_text().strip()
# the names cuda.rs loads
FILES = {
    'windows': ['ggml-cuda.dll', 'cudart64_12.dll', 'cublas64_12.dll', 'cublasLt64_12.dll'],
    'linux': ['libggml-cuda.so', 'libcudart.so.12', 'libcublas.so.12', 'libcublasLt.so.12'],
}
LICENSE = """This archive contains:

- llama.cpp's CUDA backend (ggml-cuda), MIT License, https://github.com/ggml-org/llama.cpp
- NVIDIA's CUDA runtime (cudart) and cuBLAS, redistributed under the NVIDIA CUDA Toolkit End User
  License Agreement, https://docs.nvidia.com/cuda/eula/index.html
"""


def main():
    folder, platform, out = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
    names = FILES[platform.split('-')[0]]
    missing = [n for n in names if not (folder / n).is_file()]
    if missing:
        sys.exit(f'cuda_pack: missing in {folder}: {", ".join(missing)}')
    archive = out / f'TwimShelf-cuda-{PACK}-{platform}.zip'
    with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for n in names:
            z.write(folder / n, n)
        z.writestr('LICENSE.txt', LICENSE)
    digest = hashlib.sha256()
    with archive.open('rb') as f:
        while chunk := f.read(1 << 20):
            digest.update(chunk)
    size = archive.stat().st_size
    # GitHub's limit for a release's file
    if size >= 2 << 30:
        sys.exit(f'cuda_pack: {archive.name} is {size} bytes, more than a release can hold')
    info = {'file': archive.name, 'size': size, 'unpacked': sum((folder / n).stat().st_size for n in names), 'sha256': digest.hexdigest()}
    archive.with_suffix('.json').write_text(json.dumps(info) + '\n')
    print(f'{archive} ({size} bytes)')


if __name__ == '__main__':
    main()
