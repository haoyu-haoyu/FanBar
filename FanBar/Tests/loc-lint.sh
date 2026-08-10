#!/bin/bash
# Checks the localisation tables against the source.
#
# Every failure mode this catches is SILENT. A wrong key does not crash, does not
# warn, and does not show up in a diff — the string simply renders in Chinese
# forever, and on an English machine nobody who can read the source is looking.
# So the checks have to be mechanical and they have to run.
#
# The keys ARE the Chinese source strings, which is what makes most of this
# checkable at all: a key that does not appear verbatim in a .swift file is dead.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
fail=0
note() { echo "  $*"; }
bad()  { echo "  ✗ $*"; fail=1; }

for pair in "Resources/en.lproj:App" "Widget/en.lproj:Widget"; do
    dir=${pair%%:*}; scope=${pair##*:}
    f="$dir/Localizable.strings"
    echo "=== $f"

    # 1. Parses at all. A malformed table is not a partial failure: the whole
    #    file is ignored and every string in that target falls back to Chinese.
    if ! plutil -lint "$f" >/dev/null 2>&1; then bad "不是合法的 .strings"; continue; fi

    # 2. Duplicate keys. plutil silently keeps the LAST one, so a duplicate is a
    #    translation that exists, looks right in the file, and never renders.
    n_parsed=$(plutil -convert json -o - "$f" | python3 -c 'import sys,json;print(len(json.load(sys.stdin)))')
    n_lines=$(grep -c '^"' "$f")
    if [[ "$n_parsed" != "$n_lines" ]]; then
        bad "重复键:文件里 $n_lines 行,解析出 $n_parsed 个键"
        python3 - "$f" <<'PY'
import re, sys, collections
ks = re.findall(r'^"((?:[^"\\]|\\.)*)"\s*=', open(sys.argv[1]).read(), re.M)
for k, c in collections.Counter(ks).items():
    if c > 1: print("      重复 %dx: %s" % (c, k[:60]))
PY
    else
        note "$n_parsed 个键,无重复"
    fi

    # 3. Dead keys: a key still holding raw Swift interpolation can never match
    #    at runtime, because by then the string has already been interpolated.
    dead=$(grep -c '^"[^"]*\\(' "$f" || true)
    [[ "$dead" -gt 0 ]] && { bad "$dead 个键仍含 \\( 插值语法(运行时永不匹配)"
        grep -n '^"[^"]*\\(' "$f" | head -5 | sed 's/^/      /'; } || note "无死键"

    # 4. Specifier agreement. A key promising %lld whose value says %@ is a crash
    #    when the value is the one formatted, not a typo.
    python3 - "$f" <<'PY'
import re, sys
spec = re.compile(r'%(?:\d+\$)?[-+ #0]*[\d.*]*(ll[du]|[@dfsux%])')
bad = 0
for line in open(sys.argv[1]):
    m = re.match(r'^"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"', line)
    if not m: continue
    k, v = m.group(1), m.group(2)
    a = sorted(x for x in spec.findall(k) if x != '%')
    b = sorted(x for x in spec.findall(v) if x != '%')
    if a != b:
        print("      %-44s %s -> %s" % (k[:44], a, b)); bad += 1
print("      共 %d 处占位符不一致" % bad if bad else "")
sys.exit(1 if bad else 0)
PY
    [[ $? -ne 0 ]] && bad "占位符与译文不匹配" || note "占位符一致"

    # 5. Orphans: a key no .swift file contains any more. Harmless at runtime,
    #    but it means the copy was edited without re-extracting, and the STRING
    #    that replaced it is therefore untranslated.
    python3 - "$f" "$scope" <<'PY'
import re, sys, glob
keys = re.findall(r'^"((?:[^"\\]|\\.)*)"\s*=', open(sys.argv[1]).read(), re.M)
src = ''.join(open(f).read() for f in glob.glob(sys.argv[2] + '/*.swift'))
if sys.argv[2] == 'Widget':
    src += open('App/Model.swift').read()      # compiled into both targets
orph = [k for k in keys
        if not k.startswith('cpu.')            # deliberate identifier keys
        and '%' not in k                       # format keys never appear verbatim
        and k.replace('\\n', '\\n') not in src]
print("      %d 个孤儿键(源码里已不存在)" % len(orph))
for k in orph[:5]: print("        %s" % k[:60])
PY
done

echo
[[ $fail -eq 0 ]] && echo "本地化检查通过" || echo "本地化检查发现问题"
exit $fail
