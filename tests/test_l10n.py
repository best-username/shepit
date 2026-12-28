"""Every UI string in app/*.swift has a Ukrainian translation, and every translation is still used.

    python3 tests/test_l10n.py

English is the source language: SwiftUI literals (Text, Button, ...) and String(localized:) are the
keys of app/uk.lproj/Localizable.strings. An interpolation \\(x) becomes %@ or %lld in the key; the
types are not checked here, Shepit --selftest checks the formats at run time.
"""
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
# Where a localized literal starts; the literal itself is read by literal_at, since an
# interpolation can hold quotes of its own: "\(xs.joined(separator: "; ")) — …".
CALLS = re.compile(r'\b(?:Text|Label|Toggle|Button|Section|Picker|LabeledContent|TextField|SecureField|note|help)\(\s*"'
                   r'|String\(localized:\s*"|\bopen\(call, "[^"]*", "')
FORMAT = re.compile(r'%(?:@|lld|ld|d|lf|f)')
# Names and codes, the same in every language.
SAME = {"Shepit", "·", "Claude Code", "Codex", "API", "Sonnet", "Opus", "Haiku", "gpt-4.1-mini", "Українська", "English",
        "Polski", "Deutsch", "Français", "Español", "Italiano", "Português"}


def swift_unescape(s: str) -> str:
    return s.replace('\\n', '\n').replace('\\"', '"').replace('\\\\', '\\')


def literal_at(src: str, i: int) -> str:
    """The Swift string literal whose body starts at src[i], each interpolation as {}."""
    out = []
    while src[i] != '"':
        if src.startswith('\\(', i):  # skip to the matching paren, over nested strings
            depth, i, in_str = 1, i + 2, False
            while depth:
                c = src[i]
                if in_str:
                    if c == '\\': i += 1
                    elif c == '"': in_str = False
                elif c == '"': in_str = True
                elif c == '(': depth += 1
                elif c == ')': depth -= 1
                i += 1
            out.append("{}")
        elif src[i] == '\\':
            out.append(src[i:i + 2]); i += 2
        else:
            out.append(src[i]); i += 1
    return swift_unescape("".join(out))


def code_keys() -> set[str]:
    keys = set()
    for path in (ROOT / "app").glob("*.swift"):
        src = path.read_text()
        keys.update(literal_at(src, m.end()) for m in CALLS.finditer(src))
    return keys - SAME


def table_keys() -> dict[str, str]:
    path = ROOT / "app/uk.lproj/Localizable.strings"
    subprocess.run(["plutil", "-lint", "-s", str(path)], check=True)
    out = subprocess.run(["plutil", "-convert", "json", "-o", "-", str(path)], check=True, capture_output=True, text=True).stdout
    import json
    return json.loads(out)


def main() -> None:
    table = table_keys()
    normalized = {FORMAT.sub("{}", k): k for k in table}
    code = code_keys()
    missing = sorted(code - normalized.keys())
    unused = sorted(normalized.keys() - code)
    bad = [k for k, v in table.items() if sorted(FORMAT.findall(k)) != sorted(FORMAT.findall(v))]
    for k in missing: print(f"no Ukrainian for: {k!r}")
    for k in unused: print(f"unused translation: {normalized[k]!r}")
    for k in bad: print(f"placeholders differ: {k!r}")
    if missing or unused or bad:
        sys.exit(1)
    print(f"test_l10n: OK ({len(table)} strings)")


if __name__ == "__main__":
    main()
