#!/usr/bin/env python3
"""Checks the localization tables against the keys used in Sources/ (run by build.sh before compiling).

Keys are the English texts: `L("text")`, `L("text", context: "ctx")` (table key "text##ctx"), a literal key passed straight
to `localized("text", context: nil | "ctx", [args])` / `localizedPlural("one", "other", count: n)`, and the `en:` fields of the
button name tables, which are shown through `L(x.en)`. Comments (// and /* */) in the Swift files and the tables are ignored. Fails (exit 1) when
  - a key used in the code is missing from a non-English table, or a table has a key the code does not use;
  - a translation has other format specifiers than its key (%@, %1$@ ...; %% counts too);
  - `L(` is called with a first argument that is not a string literal, other than the table fields listed below;
  - a key or context is not plain text (an interpolation inside the literal) or a .strings file fails `plutil -lint`;
  - a table has the same key twice (plutil's JSON keeps the last one, so the raw file is scanned);
  - the number of arguments of an `L(` call differs from what its key's specifiers need, or a key without specifiers
    holds `%%` (a text without arguments is never formatted: it would show `%%`);
  - a table-driven row (button names ...) is not parsed: its table holds more string literals than rows found.
`Lp("one key", "other key", count: n)` is the plural call: both keys take the count as their one argument, and Russian's
few form is the key "<other key>##few" (only the ru table has them).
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


def strip_comments(s, swift=True):
    """The text with // and /* */ comments blanked out (same length, newlines kept, so positions and line numbers hold).
    Comment markers inside string literals are text."""
    out, i, n = [], 0, len(s)
    while i < n:
        c = s[i]
        if c == '"':
            if swift:
                j, _, _ = parse_lit(s, i)
            else:   # a .strings value: no interpolation, backslash escapes only
                j = i + 1
                while s[j] != '"':
                    j += 2 if s[j] == '\\' else 1
                j += 1
            out.append(s[i:j])
            i = j
        elif s.startswith('//', i):
            j = s.find('\n', i)
            j = n if j < 0 else j
            out.append(' ' * (j - i))
            i = j
        elif s.startswith('/*', i):
            depth, j = 1, i + 2
            while depth and j < n:
                if s.startswith('/*', j):
                    depth, j = depth + 1, j + 2
                elif s.startswith('*/', j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(re.sub(r'[^\n]', ' ', s[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return ''.join(out)


def skip_arg_text(s, i):
    """From i inside a call (or array), to the `)` / `]` that closes it. Returns (index of that bracket, number of
    top-level arguments; a trailing comma does not add one)."""
    depth, count, nonempty = 0, 0, False
    while True:
        c = s[i]
        if c == '"':
            i, _, _ = parse_lit(s, i)
            nonempty = True
            continue
        if c in '([{':
            depth += 1
            nonempty = True
        elif c in ')]}':
            if depth == 0:
                return i, count + (1 if nonempty else 0)
            depth -= 1
        elif c == ',' and depth == 0:
            count += 1 if nonempty else 0
            nonempty = False
        elif c not in ' \t\r\n':
            nonempty = True
        i += 1


used = {}        # table key -> first "file:line"
used_few = {}    # Russian few-form keys ("<other>##few") -> "file:line"
calls = []       # (table key, number of arguments passed, "file:line")
for path in sorted(glob.glob(ROOT + '/Sources/*.swift') + glob.glob(ROOT + '/Sources/UI/*.swift')):
    rel = os.path.relpath(path, ROOT)
    if rel == 'Sources/Language.swift':
        continue
    s = strip_comments(open(path, encoding='utf-8').read())

    def where(pos):
        return '%s:%d' % (rel, s.count('\n', 0, pos) + 1)

    # L("key"), Lp("one", "other", count: n) and the functions behind them with a literal key: localized("key",
    # context: nil | "ctx", [args]) and localizedPlural("one", "other", count: n). A `func L(` declaration is no call.
    for m in re.finditer(r'(?<![A-Za-z0-9_.])(L(p?)|localized(Plural)?)\s*\(', s):
        if re.search(r'\bfunc\s+$', s[:m.start()]):
            continue
        direct = m.group(1).startswith('localized')   # called with a context and an argument array
        plural = bool(m.group(2) or m.group(3))
        i = ws(s, m.end())
        if s[i] != '"':
            if not direct and not TABLE_FIELD_CALLS.match(s, m.start()):
                errors.append('%s: L( with a non-literal first argument: %s' % (where(m.start()), s[m.start():m.start() + 40].split('\n')[0]))
            continue   # localized(key, ...) with a variable is the helper's own plumbing
        e, raw, interp = parse_lit(s, i)
        if interp:
            errors.append('%s: interpolation inside an L key (use %%@ and pass the value): "%s"' % (where(m.start()), raw))
            continue
        key = decode(raw)
        j = ws(s, e)
        if plural:
            # Lp("one", "other", count: n)
            if not s.startswith(',', j) or s[ws(s, j + 1)] != '"':
                if direct:
                    continue   # localizedPlural(one, variable, ...): the helper's own plumbing
                errors.append('%s: Lp needs two literal keys' % where(m.start()))
                continue
            k = ws(s, j + 1)
            e2, raw2, interp2 = parse_lit(s, k)
            if interp2:
                errors.append('%s: interpolation inside an Lp key: "%s"' % (where(m.start()), raw2))
                continue
            other = decode(raw2)
            k = ws(s, e2)
            if not re.match(r',\s*count:', s[k:]):
                errors.append('%s: Lp(one, other, count: n) expected' % where(m.start()))
                continue
            nargs = 1   # the count is the one argument (`language:` and the like are not format arguments)
            used.setdefault(key, where(m.start()))
            used.setdefault(other, where(m.start()))
            used_few.setdefault(other + '##few', where(m.start()))
            calls.append((key, nargs, where(m.start())))
            calls.append((other, nargs, where(m.start())))
            continue
        ctx = re.match(r',\s*context:\s*', s[j:])
        if ctx:
            j = ws(s, j + ctx.end())
            if s.startswith('nil', j) and direct:
                j = ws(s, j + 3)
            elif s[j] != '"':
                errors.append('%s: context is not a literal' % where(m.start()))
                continue
            else:
                e, craw, cinterp = parse_lit(s, j)
                if cinterp:
                    errors.append('%s: context is not plain text' % where(m.start()))
                    continue
                key += '##' + decode(craw)
                j = ws(s, e)
        used.setdefault(key, where(m.start()))
        if direct:   # , [args])
            ab = re.match(r',\s*\[', s[j:])
            if not ab:
                errors.append('%s: localized( with a literal key: the arguments are not an array literal' % where(m.start()))
                continue
            _, nargs = skip_arg_text(s, j + ab.end())
        else:
            _, nargs = skip_arg_text(s, j + 1 if s[j] == ',' else j)   # j is at the `,` before the first argument or at the closing `)`
        calls.append((key, nargs, where(m.start())))

    if rel in TABLE_FILES:
        pattern = TABLE_FILES[rel]
        if pattern is None:
            span_text, base = s, 0
            found = [(r.start(), r.group(1)) for r in re.finditer(r'\ben: ("(?:[^"\\]|\\.)*")', s)]
            expected = len(re.findall(r'\bButtonAction\(', s))
            what = 'ButtonAction( rows'
        else:
            sm = re.search(pattern, s)
            if not sm:
                errors.append('%s: table declaration not found (%s)' % (rel, pattern))
                continue
            end = s.index(']\n', sm.end())
            span_text, base = s[sm.end():end], sm.end()
            found = [(base + r.start(), r.group(1)) for r in
                     re.finditer(r'\((?:0x[0-9A-Fa-f]+|\d+), ("(?:[^"\\]|\\.)*")\)', span_text)]
            expected, k = 0, 0
            while k < len(span_text):
                if span_text[k] == '"':
                    k, _, _ = parse_lit(span_text, k)
                    expected += 1
                else:
                    k += 1
            what = 'string literals'
        if len(found) != expected:
            errors.append('%s: %d table rows parsed but the table holds %d %s: a row has a shape the checker does not read'
                          % (rel, len(found), expected, what))
        for pos, lit in found:
            key = decode(lit[1:-1])
            used.setdefault(key, where(pos))
            calls.append((key, 0, where(pos)))

SPEC = re.compile(r'%(?:(\d+)\$)?@')


def specifiers(text):
    return sorted(m.group(0) for m in SPEC.finditer(text)), text.count('%%')


def args_needed(text):
    """How many arguments String(format:) reads for the text: the %@ count, or the highest %N$@ index."""
    nums = [int(m.group(1)) for m in SPEC.finditer(text) if m.group(1)]
    if nums:
        return max(nums)
    return len(SPEC.findall(text))


def stray_percent(text):
    """A lone % in a text that is formatted (has specifiers) would be eaten by String(format:)."""
    rest = SPEC.sub('', text.replace('%%', ''))
    return '%' in rest


seen_calls = set()
for key, nargs, at in calls:
    base = key.split('##')[0]
    need = args_needed(base)
    if nargs != need and (key, nargs) not in seen_calls:
        errors.append('%s: "%s" takes %d argument(s) but the call passes %d' % (at, key, need, nargs))
    elif need == 0 and '%%' in base and (key, 'pct') not in seen_calls:
        errors.append('%s: "%s" has no specifier, so it is never formatted: %%%% would show as it is, write a single %%' % (at, key))
    seen_calls.add((key, nargs))
    if need == 0:
        seen_calls.add((key, 'pct'))

tables = sorted(glob.glob(ROOT + '/Resources/*.lproj/Localizable.strings'))
if not tables:
    errors.append('no Resources/*.lproj/Localizable.strings found')
for t in tables:
    lang = os.path.basename(os.path.dirname(t))[:-len('.lproj')]
    lint = subprocess.run(['plutil', '-lint', t], capture_output=True, text=True)
    if lint.returncode != 0:
        errors.append('%s: plutil -lint failed: %s' % (lang, lint.stdout.strip() + lint.stderr.strip()))
        continue
    # every "key" = "value"; entry of the file, wherever it stands on its line (comments blanked out first)
    raw_keys = re.findall(r'"((?:[^"\\]|\\.)*)"\s*=\s*"(?:[^"\\]|\\.)*"\s*;',
                          strip_comments(open(t, encoding='utf-8').read(), swift=False))
    for dup in sorted({k for k in raw_keys if raw_keys.count(k) > 1}):
        errors.append('%s: key twice in the table (the last one would win): "%s"' % (lang, dup))
    conv = subprocess.run(['plutil', '-convert', 'json', '-o', '-', t], capture_output=True, text=True)
    table = json.loads(conv.stdout)
    if lang == 'en':
        if table:
            errors.append('en: table must hold no keys (English is the key), found %d' % len(table))
        continue
    if lang == 'ru':
        for key in used_few:
            if key not in table:
                errors.append('ru: missing few-form key "%s" (used at %s)' % (key, used_few[key]))
    for key in used:
        if key not in table:
            errors.append('%s: missing key "%s" (used at %s)' % (lang, key, used[key]))
    for key, value in table.items():
        if lang == 'ru' and key in used_few:
            if specifiers(key) != specifiers(value):
                errors.append('ru: format specifiers differ for "%s"' % key)
            elif specifiers(key)[0] and (stray_percent(key) or stray_percent(value)):
                errors.append('ru: a lone %% in a formatted text, write %%%%: "%s"' % key)
            continue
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
