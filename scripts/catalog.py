#!/usr/bin/env python3
"""String catalog maintenance for TwimShelf. Each app keeps its own catalog; nothing is exported
from one app to another:

  apple          Apple/Resources/Localizable.xcstrings            (Apple/: Swift)
  flutter        flutter/app/assets/l10n/<language>.json          (flutter/app/lib: Dart)
  flutter-share  flutter/app/ios/ShareExtension/Localizable.xcstrings
                                                                  (the Flutter iOS share extension)
  web            web/packages/core/src/strings/<language>.json    (web/: TypeScript)
  windows        windows/TwimShelf/Strings/<language>.json        (windows/: C#, XAML)
  core           core/messages.json                               (core/: Rust, {name} placeholders)

  catalog.py add FILE.json --to apple,flutter,web,windows   merge entries into those catalogs
  catalog.py add FILE.json --core                           merge into core/messages.json
  catalog.py check            fail on hard-coded user-visible text and incomplete catalogs

Entry file format (add):  {"key": {"en": "...", "zh-Hans": "...", "zh-Hant": "...", "ja": "...",
                                    "comment": "optional"}}
A value may be {"one": "...", "other": "..."} for plural variations (the count is the argument).
App formats use %@ (text), %lld (whole number), %.1f (decimal), positional %1$@ when reordered.

`check`, for each app: every key has all four languages (not empty) with the same arguments; each
L("key") in its code is in its own catalog (keys built at run time, such as "place." + id,
'welcome.p$n.title' or `hub.tier.${t}`, are skipped and listed with `// i18n-keys: prefix.*`
comments); and no user-visible text is written into the code.

What `check` treats as hard-coded text: Han, kana or hangul characters in a string literal of
Swift code outside `#if DEBUG` blocks, of Dart code, and of core Rust code outside test modules;
in React and Windows code, anywhere outside comments (literals, JSX text, XAML attributes). Lines
marked `// i18n-exempt: <reason>` are skipped (data formats, such as the legacy 推文内容.txt
markers, or characters a parser recognizes); in React and Windows code, also a literal of several
lines whose first line or the line above is marked, and a whole file marked
`i18n-exempt-file: <reason>`. English UI literals cannot be told from identifiers mechanically;
review covers them.
"""
import json, os, re, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE = os.path.join(ROOT, "core/messages.json")
LANGS = ["en", "zh-Hans", "zh-Hant", "ja"]
CJK = re.compile(r"[\u3000-\u303f\uff00-\uffef\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af]")
SPEC = re.compile(r"%(?:(\d+)\$)?[-+ #0']*\d*(?:\.\d+)?(?:ll|l|h|hh|q|z|t|j)?([@dDiuUxXoOfFeEgGcsaA])")


# ---- catalogs ---------------------------------------------------------------------------------

class XcCatalog:
    """An Xcode string catalog (.xcstrings)."""

    def __init__(self, rel):
        self.rel, self.path = rel, os.path.join(ROOT, rel)

    def load(self):
        if not os.path.exists(self.path):
            return {"sourceLanguage": "en", "strings": {}, "version": "1.0"}
        with open(self.path, encoding="utf-8") as f:
            return json.load(f)

    def entries(self):
        """{key: {language: text or {plural form: text}}}"""
        out = {}
        for k, s in self.load()["strings"].items():
            out[k] = {l: xc_value(loc) for l, loc in s.get("localizations", {}).items() if l in LANGS}
        return out

    def add(self, entries):
        d = self.load()
        for k, e in entries.items():
            s = {"extractionState": "manual", "localizations": {l: to_loc(e[l]) for l in LANGS}}
            if e.get("comment"):
                s["comment"] = e["comment"]
            d["strings"][k] = s
        with open(self.path, "w", encoding="utf-8") as f:
            f.write(json.dumps(d, indent=2, ensure_ascii=False, sort_keys=True, separators=(",", " : ")) + "\n")
        return len(d["strings"])


class JsonCatalog:
    """One JSON file per language: {key: text or {plural form: text}}."""

    def __init__(self, rel):
        self.rel, self.path = rel, os.path.join(ROOT, rel)

    def file(self, lang):
        return os.path.join(self.path, lang + ".json")

    def tables(self):
        out = {}
        for l in LANGS:
            if os.path.exists(self.file(l)):
                with open(self.file(l), encoding="utf-8") as f:
                    out[l] = json.load(f)
            else:
                out[l] = {}
        return out

    def entries(self):
        out = {}
        for l, table in self.tables().items():
            for k, v in table.items():
                out.setdefault(k, {})[l] = v
        return out

    def add(self, entries):
        tables = self.tables()
        for l in LANGS:
            for k, e in entries.items():
                tables[l][k] = e[l]
            os.makedirs(self.path, exist_ok=True)
            with open(self.file(l), "w", encoding="utf-8") as f:
                f.write(json.dumps(tables[l], ensure_ascii=False, indent=2, sort_keys=True) + "\n")
        return len(tables["en"])


def xc_value(loc):
    if "stringUnit" in loc:
        return loc["stringUnit"]["value"]
    plural = loc.get("variations", {}).get("plural")
    if plural is not None:
        return {k: xc_value(v) for k, v in plural.items()}
    return ""


def unit(v):
    return {"stringUnit": {"state": "translated", "value": v}}


def to_loc(v):
    if isinstance(v, dict):
        return {"variations": {"plural": {k: unit(x) for k, x in v.items()}}}
    return unit(v)


def texts(value):
    """Every text of one language's value (each plural form)."""
    return list(value.values()) if isinstance(value, dict) else [value]


def kinds(fmt):
    """Argument kinds by position: {1: 'o', 2: 'i'} (o = object, i = integer, f = double)."""
    out, nxt = {}, 1
    for m in SPEC.finditer(fmt.replace("%%", "")):
        pos = int(m.group(1)) if m.group(1) else nxt
        if not m.group(1):
            nxt += 1
        c = m.group(2)
        out[pos] = "o" if c in "@s" else ("f" if c in "fFeEgGaA" else "i")
    return out


# ---- code ---------------------------------------------------------------------------------------

def walk(bases, suffixes, skip=()):
    for base in bases:
        for dp, _, fs in os.walk(os.path.join(ROOT, base)):
            if any(part in skip for part in dp.split(os.sep)):
                continue
            for name in sorted(fs):
                if name.endswith(suffixes):
                    yield os.path.join(dp, name)


LIT = re.compile(r'"(?:[^"\\\n]|\\.)*"')


def code_lines(path, rust=False):
    """(line number, code without comments) outside DEBUG blocks / test modules."""
    lines = open(path, encoding="utf-8").read().split("\n")
    depth_debug, stack = 0, []
    in_block = False
    test_depth = None
    brace = 0
    for i, raw in enumerate(lines, 1):
        line = raw
        if in_block:
            if "*/" in line:
                line = line.split("*/", 1)[1]
                in_block = False
            else:
                continue
        st = line.strip()
        if not rust:
            if st.startswith("#if"):
                stack.append("DEBUG" in st and "!DEBUG" not in st)
                if stack[-1]:
                    depth_debug += 1
                continue
            if st.startswith("#else") and stack:
                if stack[-1]:
                    depth_debug -= 1
                stack[-1] = False
                continue
            if st.startswith("#endif") and stack:
                if stack.pop():
                    depth_debug -= 1
                continue
            if depth_debug > 0:
                continue
        else:
            if test_depth is None and re.match(r"\s*#\[cfg\(test\)\]", line):
                test_depth = "pending"
                continue
            if test_depth == "pending" and re.search(r"\bmod\b.*\{", line):
                test_depth = brace
            b = line.count("{") - line.count("}")
            if test_depth not in (None, "pending"):
                brace += b
                if brace <= test_depth:
                    test_depth = None
                continue
            brace += b
        if "i18n-exempt" in raw:
            continue
        # strip // comments outside literals
        out, j, inq = "", 0, False
        while j < len(line):
            c = line[j]
            if c == '"' and (j == 0 or line[j - 1] != "\\"):
                inq = not inq
            if not inq and line.startswith("//", j):
                break
            if not inq and line.startswith("/*", j):
                if "*/" in line[j:]:
                    j = line.index("*/", j) + 2
                    continue
                in_block = True
                break
            out += c
            j += 1
        yield i, out


def scan_swift(path):
    """(keys used: [(line, key)], hard-coded text: [(line, text)])"""
    keys, text = [], []
    for n, code in code_lines(path):
        for m in re.finditer(r'\bL\(\s*"([^"\\]+)"', code):
            keys.append((n, m.group(1)))
        for m in LIT.finditer(code):
            if CJK.search(m.group(0)):
                text.append((n, m.group(0)[:60]))
    return keys, text


# Match comments and Dart literals together, so comment markers inside literals
# stay intact. Include raw, single-quoted and multiline strings.
DART_TOKEN = re.compile(
    r"//[^\n]*|/\*.*?\*/|r?(?:\"\"\".*?\"\"\"|'''.*?'''|\"(?:[^\"\\]|\\.)*\"|'(?:[^'\\]|\\.)*')",
    re.DOTALL,
)


def scan_dart(path):
    source = open(path, encoding="utf-8").read()
    lines = source.splitlines()
    literals = []

    def token(match):
        value = match.group(0)
        if value.startswith(("//", "/*")):
            return "".join("\n" if char == "\n" else " " for char in value)
        number = source.count("\n", 0, match.start()) + 1
        if not any("i18n-exempt" in line for line in lines[number - 1:number + value.count("\n")]):
            literals.append((number, value))
        return value
    code = DART_TOKEN.sub(token, source)
    code = "".join(
        "".join("\n" if char == "\n" else " " for char in line)
        if "i18n-exempt" in original else line
        for original, line in zip(source.splitlines(), code.splitlines(keepends=True))
    )
    keys = []
    for m in re.finditer(r"\bL\(\s*([\"'])([^\"'\\]+)\1", code):
        if "$" not in m.group(2):   # built at run time ('welcome.p$n.title'): listed with `i18n-keys:`
            keys.append((code.count("\n", 0, m.start()) + 1, m.group(2)))
    text = [(n, lit[:60]) for n, lit in literals if CJK.search(lit)]
    return keys, text


# Comments and literals together, so markers inside one do not start the other.
TS_TOKEN = re.compile(r"//[^\n]*|/\*.*?\*/|\"(?:[^\"\\\n]|\\.)*\"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`", re.DOTALL)
CS_TOKEN = re.compile(r"//[^\n]*|/\*.*?\*/|\"\"\".*?\"\"\"|@\"(?:[^\"]|\"\")*\"|\"(?:[^\"\\\n]|\\.)*\"|'(?:[^'\\\n]|\\.)*'", re.DOTALL)
XAML_COMMENT = re.compile(r"<!--.*?-->", re.DOTALL)
# L('key', …) in the React code (also "key" and `key`), L("key", …) in the Windows app's
WEB_L = re.compile(r"(?<![\w.$])L\(\s*(['\"`])([^'\"`\\]+)\1")
CS_L = re.compile(r"(?<![\w.])L\(\s*\"([^\"\\]+)\"")


def without_comments(path):
    """The file's code with comments blanked (line numbers kept), or None for a file marked
    `i18n-exempt-file: <reason>`. Lines marked `i18n-exempt` are blanked too, and so is a
    literal of several lines when the line it starts on or the one above is marked (a raw
    string cannot carry a comment on its own lines)."""
    source = open(path, encoding="utf-8-sig").read()
    if "i18n-exempt-file:" in source:
        return None
    lines = source.split("\n")
    blank = lambda m: "".join("\n" if c == "\n" else " " for c in m.group(0))

    def token_code(m):
        t = m.group(0)
        if t.startswith(("//", "/*")):
            return blank(m)
        if "\n" in t:
            first = source.count("\n", 0, m.start())
            if any("i18n-exempt" in lines[i] for i in (first - 1, first) if i >= 0):
                return blank(m)
        return t
    if path.endswith(".xaml"):
        code = XAML_COMMENT.sub(blank, source)
    else:
        token = TS_TOKEN if path.endswith((".ts", ".tsx")) else CS_TOKEN
        code = token.sub(token_code, source)
    return "\n".join("" if "i18n-exempt" in raw else line
                     for raw, line in zip(source.split("\n"), code.split("\n")))


def scanner_for(call):
    def scan(path):
        keys, text = [], []
        code = without_comments(path)
        if code is None:
            return keys, text
        for n, line in enumerate(code.split("\n"), 1):
            for m in call.finditer(line):
                key = m.groups()[-1]
                if "${" not in key:   # built at run time: listed with `i18n-keys:`
                    keys.append((n, key))
            if CJK.search(line):
                text.append((n, line.strip()[:60]))
        return keys, text
    return scan


# ---- the apps ---------------------------------------------------------------------------------

APPS = {
    "apple": (XcCatalog("Apple/Resources/Localizable.xcstrings"),
              lambda: walk(["Apple/Shared", "Apple/iOS", "Apple/macOS", "Apple/ShareExtension"], (".swift",)),
              scan_swift),
    "flutter-share": (XcCatalog("flutter/app/ios/ShareExtension/Localizable.xcstrings"),
                      lambda: walk(["flutter/app/ios/ShareExtension"], (".swift",)),
                      scan_swift),
    "flutter": (JsonCatalog("flutter/app/assets/l10n"),
                lambda: walk(["flutter/app/lib"], (".dart",)),
                scan_dart),
    "web": (JsonCatalog("web/packages/core/src/strings"),
            lambda: walk(["web/app/src", "web/packages/core/src"], (".ts", ".tsx"), skip=("generated",)),
            scanner_for(WEB_L)),
    "windows": (JsonCatalog("windows/TwimShelf/Strings"),
                lambda: walk(["windows"], (".cs", ".xaml"), skip=("bin", "obj")),
                scanner_for(CS_L)),
}


def add(path, targets, core=False):
    with open(path, encoding="utf-8") as f:
        entries = json.load(f)
    for k, e in entries.items():
        missing = [l for l in LANGS if l not in e]
        if missing:
            sys.exit(f"{k}: missing {missing}")
    if core:
        d = json.load(open(CORE, encoding="utf-8")) if os.path.exists(CORE) else {}
        for k, e in entries.items():
            d[k] = {l: e[l] for l in ["zh-Hans", "en", "zh-Hant", "ja"]}
        with open(CORE, "w", encoding="utf-8") as f:
            f.write(json.dumps(d, indent=1, ensure_ascii=False, sort_keys=True) + "\n")
        print(f"{len(entries)} core messages merged ({len(d)} total)")
        return
    if not targets:
        sys.exit("add: say which catalogs with --to " + ",".join(APPS))
    for t in targets:
        if t not in APPS:
            sys.exit(f"add: no catalog {t!r} (one of {', '.join(APPS)})")
        total = APPS[t][0].add(entries)
        print(f"{t}: {len(entries)} entries merged ({total} total)")


def check_catalog(name, catalog, entries, problems):
    for k, langs in entries.items():
        base = None
        for l in LANGS:
            if l not in langs:
                problems.append(f"{catalog.rel}: {k} has no {l}")
                continue
            for v in texts(langs[l]):
                if not str(v).strip() and not k.endswith((".aliases", ".separator")):
                    problems.append(f"{catalog.rel}: {k} empty in {l}")
                kk = kinds(str(v))
                if base is None:
                    base = kk
                elif kk != base and not (l != "en" and set(kk.items()) <= set(base.items())):
                    problems.append(f"{catalog.rel}: {k} {l} arguments {kk} differ from {base}")


def check():
    problems, notes = [], []
    counts = []
    for name, (catalog, files, scan) in APPS.items():
        entries = catalog.entries()
        check_catalog(name, catalog, entries, problems)
        used, dynamic = set(), set()
        for p in files():
            rel = os.path.relpath(p, ROOT)
            keys, text = scan(p)
            for n, key in keys:
                if key.endswith("."):   # a prefix: "place." + id
                    continue
                used.add(key)
                if key not in entries:
                    problems.append(f"{rel}:{n}: key {key!r} not in {catalog.rel}")
            for n, t in text:
                problems.append(f"{rel}:{n}: hard-coded text {t}")
            # keys built at run time (prefix + name) are listed with `i18n-keys:` comments
            for line in open(p, encoding="utf-8-sig"):
                for m in re.finditer(r"i18n-keys:\s*([\w.\-*, ]+)", line):
                    dynamic |= {x.strip() for x in m.group(1).split(",") if x.strip()}
        unused = sorted(k for k in entries if k not in used and k not in dynamic
                        and not any(k.startswith(x.rstrip("*")) for x in dynamic if x.endswith("*")))
        if unused:
            notes.append(f"note: {name}: {len(unused)} keys not referenced literally: {', '.join(unused[:12])}{' …' if len(unused) > 12 else ''}")
        counts.append(f"{name} {len(entries)}")
    # core
    core = json.load(open(CORE, encoding="utf-8")) if os.path.exists(CORE) else {}
    core_used = set()
    for p in walk(["core"], (".rs",), skip=("target", "tests")):
        if os.path.basename(p) in ("tests.rs", "messages.rs"):
            continue
        rel = os.path.relpath(p, ROOT)
        for n, code in code_lines(p, rust=True):
            for m in re.finditer(r'(?<![\w_])tr!\(\s*"([^"\\]+)"', code):
                core_used.add(m.group(1))
                if m.group(1) not in core:
                    problems.append(f"{rel}:{n}: core key {m.group(1)!r} not in messages.json")
            for m in LIT.finditer(code):
                if CJK.search(m.group(0)):
                    problems.append(f"{rel}:{n}: hard-coded text {m.group(0)[:60]}")
    for k, v in core.items():
        for l in ["zh-Hans", "en", "zh-Hant", "ja"]:
            if not v.get(l, "").strip():
                problems.append(f"messages.json: {k} has no {l}")
    core_unused = sorted(k for k in core if k not in core_used)
    if core_unused:
        notes.append(f"note: core: {len(core_unused)} keys not referenced literally: {', '.join(core_unused[:12])}")
    counts.append(f"core {len(core)}")
    for p in problems:
        print(p)
    for n in notes:
        print(n)
    print(f"{len(problems)} problems; keys: {', '.join(counts)}")
    sys.exit(1 if problems else 0)


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["add"] and len(a) >= 2:
        targets = []
        if "--to" in a:
            i = a.index("--to")
            targets = [t for t in a[i + 1].split(",") if t] if i + 1 < len(a) else []
        add(a[1], targets, core="--core" in a)
    elif a[:1] == ["check"]:
        check()
    else:
        print(__doc__)
        sys.exit(2)
