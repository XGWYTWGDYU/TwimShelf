#!/usr/bin/env python3
"""BUILD-INFO.json of a front end's release: what its packages are, from its own version and
config.yaml.

  python3 scripts/build_info.py <product> <commit> > BUILD-INFO.json

<product>: apple, flutter, windows, desktop, server or extension (scripts/apply.py VERSIONS).
"""
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def apply(*args):
    return subprocess.check_output([sys.executable, str(ROOT / 'scripts/apply.py'), *args], text=True).strip()


def get(key):
    return apply('get', key)


product = sys.argv[1]
version = apply('version', product)
info = {'product': product, 'version': version}
if product in ('apple', 'flutter'):
    info['build_number'] = apply('version', product, 'build')
info.update({'source_commit': sys.argv[2] if len(sys.argv) > 2 else '', 'app_name': 'TwimShelf'})
if product == 'apple':
    bundle = get('native.bundle_id')
    info['macOS'] = {'minimum_version': '27.0', 'architecture': 'arm64', 'bundle_id': f'{bundle}.mac',
                     'signing': 'ad-hoc', 'notarized': False, 'share_extension': get('native.share_extension_mac') == 'true'}
    info['iOS'] = {'minimum_version': '18.0', 'architecture': 'arm64', 'bundle_id': f'{bundle}.ios',
                   'signing': 'unsigned; re-sign to install', 'share_extension': get('native.share_extension_ios') == 'true'}
elif product == 'flutter':
    info['iOS'] = {'bundle_id': get('flutter.apple_bundle_id'), 'signing': 'unsigned; re-sign to install',
                   'share_extension': get('flutter.share_extension_ios') == 'true'}
    info['android'] = {'package': get('flutter.android_package')}
elif product == 'windows':
    info['windows'] = {'minimum_version': '10.0.22000', 'architecture': 'x64', 'signing': 'unsigned',
                       'send_to_menu': get('windows.share_extension') == 'true'}
elif product == 'desktop':
    info['linux'] = {'application_id': get('desktop.app_id'), 'frontend': 'React + Electron'}
elif product == 'server':
    info['docker'] = {'image': 'ghcr.io/<owner>/twimshelf', 'tags': [version, 'latest'], 'architectures': ['amd64', 'arm64']}
if product != 'extension':
    info['bundled_AI_models'] = False
print(json.dumps(info, indent=2))
