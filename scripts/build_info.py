#!/usr/bin/env python3
"""BUILD-INFO.json of a front end's release: what its packages are, from its own version and
project files (the public values: a release never has a Local.xcconfig).

  python3 scripts/build_info.py <product> <commit> > BUILD-INFO.json

<product>: apple, flutter, windows, desktop, server or extension (scripts/apply.py VERSIONS).
"""
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def apply(*args):
    return subprocess.check_output([sys.executable, str(ROOT / 'scripts/apply.py'), *args], text=True).strip()


def value(path, pattern):
    """A public value from a front end's own project file."""
    m = re.search(pattern, (ROOT / path).read_text(encoding='utf-8'), flags=re.M)
    if not m:
        sys.exit(f'build_info: {pattern} not found in {path}')
    return m.group(1)


product = sys.argv[1]
version = apply('version', product)
info = {'product': product, 'version': version}
if product in ('apple', 'flutter'):
    info['build_number'] = apply('version', product, 'build')
info.update({'source_commit': sys.argv[2] if len(sys.argv) > 2 else '', 'app_name': 'TwimShelf'})
if product == 'apple':
    path = 'Apple/Identity.xcconfig'
    bundle, share = value(path, r'^TL_BUNDLE_ID = (\S+)$'), value(path, r'^TL_SHARE = (YES|NO)$') == 'YES'
    info['macOS'] = {'minimum_version': '27.0', 'architecture': 'arm64', 'bundle_id': f'{bundle}.mac',
                     'signing': 'ad-hoc', 'notarized': False, 'share_extension': share}
    info['iOS'] = {'minimum_version': '18.0', 'architecture': 'arm64', 'bundle_id': f'{bundle}.ios',
                   'signing': 'unsigned; re-sign to install', 'share_extension': share}
elif product == 'flutter':
    path = 'flutter/app/ios/Flutter/Identity.xcconfig'
    info['iOS'] = {'bundle_id': value(path, r'^TL_FLUTTER_BUNDLE_ID = (\S+)$'), 'signing': 'unsigned; re-sign to install',
                   'share_extension': value(path, r'^TL_SHARE = (YES|NO)$') == 'YES'}
    info['android'] = {'package': value('flutter/app/android/app/build.gradle.kts', r'^ +applicationId = "([^"]+)"$')}
elif product == 'windows':
    info['windows'] = {'minimum_version': '10.0.22000', 'architecture': 'x64', 'signing': 'unsigned',
                       'send_to_menu': True}
elif product == 'desktop':
    info['linux'] = {'application_id': value('web/electron/package.json', r'^  "appId": "([^"]+)"'), 'frontend': 'React + Electron'}
elif product == 'server':
    info['docker'] = {'image': 'ghcr.io/<owner>/twimshelf', 'tags': [version, 'latest'], 'architectures': ['amd64', 'arm64']}
if product != 'extension':
    info['bundled_AI_models'] = False
print(json.dumps(info, indent=2))
