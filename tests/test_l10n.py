"""Every UI string in app/*.swift has a Ukrainian translation, every translation is still used, and
the text is shown as it is written: looked up in the table, not read as Markdown.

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
# A view helper that takes a plain String: a literal given to it is never looked up in the table.
STRING_HELPER = re.compile(r'func (\w+)\(_ \w+: String\)[^{\n]*-> some View')
# SwiftUI reads a localized literal as Markdown: an address becomes a link, * and ` disappear.
MARKDOWN = re.compile(r'https?://|\]\(|[*`]')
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


def untranslated() -> list[str]:
    """Literals given to a helper that shows its String as it is."""
    sources = [path.read_text() for path in (ROOT / "app").glob("*.swift")]
    names = {name for src in sources for name in STRING_HELPER.findall(src)}
    return [f"{name}: {literal_at(src, m.end())}" for src in sources for name in names
            for m in re.finditer(rf'\b{name}\(\s*"', src)]


def markdown(table: dict[str, str]) -> list[str]:
    """Literals SwiftUI localizes itself, with Markdown in the English or the Ukrainian text."""
    keys = {literal_at(src, m.end()) for src in (path.read_text() for path in (ROOT / "app").glob("*.swift"))
            for m in CALLS.finditer(src) if not m.group().startswith("String(")}
    return [k for k in sorted(keys) if MARKDOWN.search(k + "\n" + table.get(k, ""))]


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
    plain = untranslated()
    marked = markdown({n: table[k] for n, k in normalized.items()})
    for k in plain: print(f"shown without translation, the helper takes a String: {k!r}")
    for k in marked: print(f"SwiftUI would read it as Markdown, use verbatim: String(localized:): {k!r}")
    for k in missing: print(f"no Ukrainian for: {k!r}")
    for k in unused: print(f"unused translation: {normalized[k]!r}")
    for k in bad: print(f"placeholders differ: {k!r}")
    if missing or unused or bad or plain or marked:
        sys.exit(1)
    print(f"test_l10n: OK ({len(table)} strings)")


if __name__ == "__main__":
    main()
