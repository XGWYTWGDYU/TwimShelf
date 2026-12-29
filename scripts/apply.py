#!/usr/bin/env python3
"""Prepares the repository for building: where builds go, the Xcode project, and what the front ends'
own versions are.

  python3 scripts/apply.py            everything
  python3 scripts/apply.py native     the native Apple apps (Xcode's pre-build step)
  python3 scripts/apply.py flutter    the Flutter app (iOS and Android)
  python3 scripts/apply.py windows    the native Windows app
  python3 scripts/apply.py versions [--check]   Cargo.lock in step with the server's version
  python3 scripts/apply.py version apple [build]  a front end's own version (or build number)
  python3 scripts/apply.py where cache|apps|build         a build location (absolute path)

There is no configuration file. Each front end keeps its own values in its own project:
  Apple/Identity.xcconfig                     native: bundle ids, signing, share extensions
  flutter/app/ios/Flutter/Identity.xcconfig   Flutter iOS: the same
  flutter/app/android/app/build.gradle.kts    Android: applicationId
  web/electron/package.json                   the desktop app: appId
Both Identity.xcconfig files include Local.xcconfig (at the root of the repository, not in git)
when it is there: this computer's own team, signing identity, bundle ids and share extensions.

What it makes (none of it is in git):
  the native Xcode project, from project.yml by XcodeGen (on a Mac, when project.yml changed)
  windows/TwimShelf/product.json: what the native Windows app's setup installs (version from
      TwimShelf.csproj)
  the Xcode projects' Derived Data location (per-user project settings) and
      BuildLocation.xcconfig (the Rust core's cache for Xcode builds)
  links from the projects' build folders (build, .dart_tool, .gradle, .cxx, bin, obj, the Rust
      core libraries) into build/cache
Builds always go to build/ in the repository (build/cache for every cache, build/apps for packages);
build may itself be a link to a folder on another disk.
Each front end has its own version, in its own manifest (VERSIONS below), and is released on its own
(tag <product>-v<version>). `versions` keeps Cargo.lock's copy of the server's version in step
(commit it with server/Cargo.toml).
Only the Python standard library is used.
"""
import getpass, hashlib, json, os, plistlib, re, shutil, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STATE = ROOT / 'Apple/.applied.json'
BUILD = ROOT / 'build'   # every build's caches and packages; not configurable


def write(path, text):
    """Writes only when the content differs (no rebuilds for nothing); True when it did."""
    p = ROOT / path
    if p.exists() and p.read_text(encoding='utf-8') == text:
        return False
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text, encoding='utf-8')
    return True


def file_hash(path):
    p = ROOT / path
    return hashlib.sha256(p.read_bytes()).hexdigest() if p.exists() else ''


HEADER = '// Made by scripts/apply.py: do not edit.\n'


def locations():
    """Where builds go: build/ in the repository, which may be a link to a folder on another disk
    (never resolved here, so everything keeps naming the path in the repository)."""
    if is_link(BUILD) and not BUILD.is_dir():
        sys.exit(f'apply: {BUILD} is a link to {os.readlink(BUILD)}, which is not there (is its disk connected?)')
    return {'build': BUILD, 'cache': BUILD / 'cache', 'apps': BUILD / 'apps'}


def is_link(p):
    """A symbolic link, or on Windows a junction."""
    try:
        return p.is_symlink() or bool(getattr(os.lstat(p), 'st_reparse_tag', 0))
    except OSError:
        return False


def remove_link(p):
    if sys.platform == 'win32':
        os.rmdir(p)  # removes the link, never what it points to
    else:
        p.unlink()


def link(path, target):
    """`path` (in the source tree) becomes a link to `target` (in the cache). What a real folder
    already holds moves along; a link elsewhere (an older location) is pointed here."""
    p, t = ROOT / path, Path(target)
    t.mkdir(parents=True, exist_ok=True)
    if is_link(p):
        if Path(os.readlink(p).removeprefix('\\\\?\\')) == t:
            return
        remove_link(p)
    elif p.exists():
        for item in p.iterdir():
            dest = t / item.name
            if not dest.exists():
                shutil.move(str(item), str(dest))
        shutil.rmtree(p)
    p.parent.mkdir(parents=True, exist_ok=True)
    if sys.platform == 'win32':
        # a junction: it needs no special right, and CMake refuses to unpack archives through a
        # symbolic link (llama.cpp, media_kit)
        subprocess.check_call(['cmd', '/c', 'mklink', '/J', str(p), str(t)], stdout=subprocess.DEVNULL)
    else:
        os.symlink(t, p, target_is_directory=True)


def hooks():
    """git runs .githooks (scripts/check_private.py: this computer's values stay out of git)."""
    if not (ROOT / '.git').exists() or not shutil.which('git'):
        return
    r = subprocess.run(['git', 'config', 'core.hooksPath'], cwd=ROOT, capture_output=True, text=True)
    if r.stdout.strip() != '.githooks':
        subprocess.run(['git', 'config', 'core.hooksPath', '.githooks'], cwd=ROOT, check=False)


def paths():
    """Every build of every app writes its caches under build/cache and its packages to build/apps."""
    loc = locations()
    cache = loc['cache']
    for d in (cache, loc['apps']):
        d.mkdir(parents=True, exist_ok=True)
    location = HEADER + f'TL_CACHE_DIR = {cache}\n'
    write('Apple/BuildLocation.xcconfig', location)
    # Xcode's Derived Data (products, intermediates, Swift package checkouts, index): the
    # project's own setting for this user (File › Project Settings › Derived Data), which Xcode
    # and xcodebuild both follow. Xcode reads it when it opens the project.
    for workspace, name in (('Apple/TwimShelf.xcodeproj/project.xcworkspace', 'native'),
                            ('flutter/app/ios/Runner.xcworkspace', 'flutter-ios')):
        if not (ROOT / workspace).exists():
            continue
        f = ROOT / workspace / 'xcuserdata' / f'{getpass.getuser()}.xcuserdatad' / 'WorkspaceSettings.xcsettings'
        settings = plistlib.loads(f.read_bytes()) if f.exists() else {}
        want = {'DerivedDataLocationStyle': 'AbsolutePath', 'DerivedDataCustomLocation': str(cache / 'xcode' / name)}
        if any(settings.get(k) != v for k, v in want.items()):
            settings.update(want)
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_bytes(plistlib.dumps(settings))
    write('flutter/app/ios/Flutter/BuildLocation.xcconfig', location)
    flutter = cache / 'flutter'
    for pkg in ('app', 'tl_core', 'tl_native', 'tl_llama'):
        link(f'flutter/{pkg}/.dart_tool', flutter / pkg / 'dart_tool')
    link('flutter/app/build', flutter / 'app' / 'build')
    link('flutter/app/android/.gradle', flutter / 'app' / 'gradle-project')
    # (not Pods: CocoaPods finds the Flutter files relative to where Pods really is, so it stays
    # beside its project; it is the installed dependency project, not build output)
    link('flutter/tl_llama/android/.cxx', flutter / 'tl_llama' / 'android-cxx')
    # the Rust core's libraries for the Flutter app (scripts/flutter/build_core.sh)
    libs = cache / 'core-libs'
    link('flutter/tl_core/apple', libs / 'apple')
    link('flutter/tl_core/android/src/main/jniLibs', libs / 'android')


def native_project(state):
    """Apple/TwimShelf.xcodeproj from Apple/project.yml (XcodeGen), when it is missing, project.yml changed or
    a file was added to or removed from Apple/ (XcodeGen lists every source file by name)."""
    if sys.platform != 'darwin':
        return
    names = sorted(str(p.relative_to(ROOT)) for p in (ROOT / 'Apple').rglob('*')
                   if p.is_file() and '.xcodeproj/' not in p.as_posix() and p.name not in ('.DS_Store', '.applied.json') and not p.name.endswith('.xcconfig'))
    stamp = hashlib.sha256((file_hash('Apple/project.yml') + '\n' + '\n'.join(names)).encode()).hexdigest()
    if (ROOT / 'Apple/TwimShelf.xcodeproj/project.pbxproj').exists() and state.get('project') == stamp:
        return
    if not shutil.which('xcodegen'):
        sys.exit('apply: the Xcode project is made from project.yml by XcodeGen: brew install xcodegen (scripts/build.sh --check)')
    subprocess.check_call(['xcodegen', 'generate', '--quiet'], cwd=ROOT / 'Apple')
    state['project'] = stamp
    print('apply: TwimShelf.xcodeproj made from project.yml')


def windows():
    """The native Windows app (windows/TwimShelf): what its setup installs (product.json, beside the
    program as payload.json), and its build folders and the core's library in build/cache. Nothing
    where the sources have no Windows app (the Docker image copies only what it builds)."""
    if not (ROOT / 'windows/TwimShelf/TwimShelf.csproj').exists():
        return
    product = {'id': 'TwimShelf', 'name': 'TwimShelf', 'publisher': 'TwimShelf',
               'executable': 'TwimShelf.exe', 'file': 'TwimShelf', 'version': version('windows'),
               'sendTo': True}
    write('windows/TwimShelf/product.json', json.dumps(product, indent=2, ensure_ascii=False) + '\n')
    cache = locations()['cache']
    link('windows/TwimShelf/bin', cache / 'windows' / 'bin')
    link('windows/TwimShelf/obj', cache / 'windows' / 'obj')
    link('windows/TwimShelf/lib', cache / 'core-libs' / 'windows')


# Each front end's own version, in its own manifest: (file, pattern with the version as its first
# group and the build number, where there is one, as its second). Raise it there to release that
# front end (tag <product>-v<version>, see .github/workflows/build.yml).
VERSIONS = {
    'apple': ('Apple/project.yml', r'^    MARKETING_VERSION: (\S+)\n    CURRENT_PROJECT_VERSION: (\d+)$'),
    'flutter': ('flutter/app/pubspec.yaml', r'^version: ([^+\s]+)\+(\d+)$'),
    'windows': ('windows/TwimShelf/TwimShelf.csproj', r'^    <Version>([^<]+)</Version>$'),
    'desktop': ('web/electron/package.json', r'^  "version": "([^"]+)"'),
    'server': ('server/Cargo.toml', r'^version = "([^"]+)"'),
    'extension': ('extension/manifest.json', r'^  "version": "([^"]+)"'),
}


def version(product, build=False):
    """A front end's version (or build number) from its manifest."""
    path, pattern = VERSIONS[product]
    p = ROOT / path
    m = re.search(pattern, p.read_text(encoding='utf-8'), flags=re.M) if p.exists() else None
    if not m:
        sys.exit(f'apply: no version found in {path}')
    if build:
        if m.lastindex < 2:
            sys.exit(f'apply: {product} has no build number')
        return m.group(2)
    return m.group(1)


# Cargo.lock carries the server's version too (cargo --locked refuses a lock that differs)
LOCKED = ('Cargo.lock', r'^(name = "tl-server"\nversion = ")([^"]*)(")')


def versions(check=False):
    """Every front end's version can be read, and Cargo.lock has the server's (written unless
    `check`). Only the files that are here: the Docker image builds with a part of the repository.
    The differences, for `check`."""
    for product, (path, _) in VERSIONS.items():
        if (ROOT / path).exists():
            version(product)
    p = ROOT / LOCKED[0]
    if not p.exists() or not (ROOT / VERSIONS['server'][0]).exists():
        return []
    want = version('server')
    text = p.read_text(encoding='utf-8')
    m = re.search(LOCKED[1], text, flags=re.M)
    if not m:
        sys.exit(f'apply: no version found in {LOCKED[0]}')
    if m.group(2) == want:
        return []
    if not check:
        with open(p, 'w', encoding='utf-8', newline='') as f:
            f.write(text[:m.start(2)] + want + text[m.end(2):])
    return [f'{LOCKED[0]}: tl-server {m.group(2)}, server/Cargo.toml says {want}']


def main():
    which = sys.argv[1] if len(sys.argv) > 1 else 'all'
    if which not in ('all', 'native', 'flutter', 'windows', 'where', 'version', 'versions'):
        sys.exit(__doc__)
    if which == 'where':
        print(locations()[sys.argv[2]])
        return
    if which == 'version':
        if len(sys.argv) < 3 or sys.argv[2] not in VERSIONS:
            sys.exit('usage: apply.py version ' + '|'.join(VERSIONS) + ' [build]')
        print(version(sys.argv[2], build=sys.argv[3:4] == ['build']))
        return
    if which == 'versions':
        stale = versions(check='--check' in sys.argv)
        if stale and '--check' in sys.argv:
            sys.exit('\n'.join(stale) + '\nrun: python3 scripts/apply.py versions')
        return
    versions()
    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    if which in ('all', 'native'):
        native_project(state)
    paths()
    hooks()
    if which in ('all', 'windows'):
        windows()
    STATE.parent.mkdir(parents=True, exist_ok=True)
    STATE.write_text(json.dumps(state, indent=2))


if __name__ == '__main__':
    main()
