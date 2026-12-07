#!/usr/bin/env python3
"""Checks the localization tables against the keys used in Sources/ (run by build.sh before compiling).

Keys are the English texts: `L("text")`, `L("text", context: "ctx")` (table key "text##ctx"), and the `en:` fields of the
button name tables, which are shown through `L(x.en)`. Fails (exit 1) when
  - a key used in the code is missing from a non-English table, or a table has a key the code does not use;
  - a translation has other format specifiers than its key (%@, %1$@ ...; %% counts too);
  - `L(` is called with a first argument that is not a string literal, other than the table fields listed below;
  - a key or context is not plain text (an interpolation inside the literal) or a .strings file fails `plutil -lint`.
English has no table content: en.lproj exists so macOS counts English as a localization, its file holds a comment only.
"""
import glob
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if len(sys.argv) > 1:
    ROOT = os.path.abspath(sys.argv[1])

# Documented non-literal first arguments: the `en` field of a table row (the row's text is the key).
TABLE_FIELD_CALLS = re.compile(r'L\((?:\$0|\w+)\.en\)|L\(en\)')
# Where those rows are declared: (file, regex of the declaration up to the opening bracket) or a labelled `en:` field.
TABLE_FILES = {
    'Sources/ButtonActions.swift': None,                                     # ButtonAction(id: ..., en: "...", ...)
    'Sources/UI/SettingsViews.swift': r'buttonRows[^=\n]*= \[',              # (0x03, "Wheel click"), ...
    'Sources/Macros.swift': r'mouseButtonNames[^=\n]*= \[',                  # (1, "left"), ...
}

errors = []


def parse_lit(s, i):
    """s[i] is the opening quote. Returns (index after the closing quote, raw text, has_interpolation)."""
    i += 1
    start = i
    interp = False
    while True:
        c = s[i]
        if c == '\\':
            if s[i + 1] == '(':
                interp = True
                j, depth = i + 2, 1
                while depth:
                    if s[j] == '"':
                        j, _, _ = parse_lit(s, j)
                        continue
                    depth += (s[j] == '(') - (s[j] == ')')
                    j += 1
                i = j
                continue
            i += 2
            continue
        if c == '"':
            return i + 1, s[start:i], interp
        i += 1


def decode(raw):
    out, i = [], 0
    while i < len(raw):
        c = raw[i]
        if c != '\\':
            out.append(c)
            i += 1
            continue
        n = raw[i + 1]
        if n == 'u':
            j = raw.index('}', i)
            out.append(chr(int(raw[i + 3:j], 16)))
            i = j + 1
            continue
        out.append({'n': '\n', 't': '\t', 'r': '\r', '0': '\0'}.get(n, n))
        i += 2
    return ''.join(out)


def ws(s, i):
    while s[i] in ' \t\r\n':
        i += 1
    return i


used = {}   # table key -> first "file:line"
for path in sorted(glob.glob(ROOT + '/Sources/*.swift') + glob.glob(ROOT + '/Sources/UI/*.swift')):
    rel = os.path.relpath(path, ROOT)
    if rel == 'Sources/Language.swift':
        continue
    s = open(path, encoding='utf-8').read()

    def where(pos):
        return '%s:%d' % (rel, s.count('\n', 0, pos) + 1)

    for m in re.finditer(r'(?<![A-Za-z0-9_.])L\(', s):
        i = m.end()
        if s[i] != '"':
            if not TABLE_FIELD_CALLS.match(s, m.start()):
                errors.append('%s: L( with a non-literal first argument: %s' % (where(m.start()), s[m.start():m.start() + 40].split('\n')[0]))
            continue
        e, raw, interp = parse_lit(s, i)
        if interp:
            errors.append('%s: interpolation inside an L key (use %%@ and pass the value): "%s"' % (where(m.start()), raw))
            continue
        key = decode(raw)
        j = ws(s, e)
        if s.startswith(', context:', j):
            j = ws(s, j + len(', context:'))
            if s[j] != '"':
                errors.append('%s: context is not a literal' % where(m.start()))
                continue
            _, craw, cinterp = parse_lit(s, j)
            if cinterp:
                errors.append('%s: context is not plain text' % where(m.start()))
                continue
            key += '##' + decode(craw)
        used.setdefault(key, where(m.start()))

    if rel in TABLE_FILES:
        pattern = TABLE_FILES[rel]
        if pattern is None:
            spans = [(0, len(s))]
            rows = re.finditer(r'\ben: ("(?:[^"\\]|\\.)*")', s)
        else:
            sm = re.search(pattern, s)
            if not sm:
                errors.append('%s: table declaration not found (%s)' % (rel, pattern))
                continue
            end = s.index(']\n', sm.end())
            rows = re.finditer(r'\((?:0x[0-9A-Fa-f]+|\d+), ("(?:[^"\\]|\\.)*")\)', s[sm.end():end])
            rows = [(sm.end(), r) for r in rows]
        if pattern is None:
            for r in rows:
                used.setdefault(decode(r.group(1)[1:-1]), where(r.start()))
        else:
            for base, r in rows:
                used.setdefault(decode(r.group(1)[1:-1]), where(base + r.start()))

SPEC = re.compile(r'%(?:(\d+)\$)?@')


def specifiers(text):
    return sorted(m.group(0) for m in SPEC.finditer(text)), text.count('%%')


def stray_percent(text):
    """A lone % in a text that is formatted (has specifiers) would be eaten by String(format:)."""
    rest = SPEC.sub('', text.replace('%%', ''))
    return '%' in rest


tables = sorted(glob.glob(ROOT + '/Resources/*.lproj/Localizable.strings'))
if not tables:
    errors.append('no Resources/*.lproj/Localizable.strings found')
for t in tables:
    lang = os.path.basename(os.path.dirname(t))[:-len('.lproj')]
    lint = subprocess.run(['plutil', '-lint', t], capture_output=True, text=True)
    if lint.returncode != 0:
        errors.append('%s: plutil -lint failed: %s' % (lang, lint.stdout.strip() + lint.stderr.strip()))
        continue
    conv = subprocess.run(['plutil', '-convert', 'json', '-o', '-', t], capture_output=True, text=True)
    table = json.loads(conv.stdout)
    if lang == 'en':
        if table:
            errors.append('en: table must hold no keys (English is the key), found %d' % len(table))
        continue
    for key in used:
        if key not in table:
            errors.append('%s: missing key "%s" (used at %s)' % (lang, key, used[key]))
    for key, value in table.items():
        if key not in used:
            errors.append('%s: key not used in the code: "%s"' % (lang, key))
            continue
        ks, vs = specifiers(key), specifiers(value)
        if ks != vs:
            errors.append('%s: format specifiers differ for "%s": key %s, translation %s' % (lang, key, ks, vs))
        elif ks[0] and (stray_percent(key) or stray_percent(value)):
            errors.append('%s: a lone %% in a formatted text, write %%%%: "%s"' % (lang, key))
        elif len(ks[0]) > 1 and not all('$' in x for x in ks[0]):
            errors.append('%s: several arguments need positional specifiers (%%1$@): "%s"' % (lang, key))
        if value == '':
            errors.append('%s: empty translation for "%s"' % (lang, key))

if errors:
    print('check-strings: %d problem(s)' % len(errors), file=sys.stderr)
    for e in errors:
        print('  ' + e, file=sys.stderr)
    sys.exit(1)
print('check-strings: %d keys, %d tables ok' % (len(used), len(tables)))
