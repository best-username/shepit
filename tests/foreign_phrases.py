"""Counts call phrases that leaked into «Я»: a «Я» line of ≥ 4 words with an «Інші» line within ±3 s
whose word sets overlap (Jaccard) ≥ 0.6. Prints numbers and times only, never the text.

    foreign_phrases.py <transcript.txt>    -> foreign: N (at hh:mm:ss, …)
    foreign_phrases.py --selftest
"""
import re
import sys

LINE = re.compile(r"\[(\d+):(\d\d):(\d\d)\] (Я|Інші|Me|Others): (.*)")


def foreign(lines: list[str]) -> list[str]:
    """Times (hh:mm:ss) of the «Я» lines that repeat an «Інші» line said within ±3 s."""
    parsed = []
    for line in lines:
        m = LINE.match(line)
        if m:
            h, mi, se, who, text = m.groups()
            parsed.append((int(h) * 3600 + int(mi) * 60 + int(se), who, set(re.findall(r"\w+", text.lower())), m[0][1:9]))
    others = [(t, w) for t, who, w, _ in parsed if who in ("Інші", "Others")]
    hits = []
    for t, who, w, at in parsed:
        if who in ("Я", "Me") and len(w) >= 4 and any(abs(t - u) <= 3 and len(w & v) / len(w | v) >= 0.6 for u, v in others):
            hits.append(at)
    return hits


def selftest() -> None:
    lines = ["[00:00:10] Інші: ми сьогодні обговорюємо реліз і SLA",
             "[00:00:11] Я: ми сьогодні обговорюємо реліз і SLA",   # an echo that leaked into «Я»
             "[00:00:20] Я: ми сьогодні обговорюємо реліз і SLA",   # 10 s away: not counted
             "[00:00:12] Я: так"]                                    # under 4 words: not counted
    assert foreign(lines) == ["00:00:11"], foreign(lines)
    assert foreign([l.replace("Інші:", "Others:").replace("Я:", "Me:") for l in lines]) == ["00:00:11"]  # English labels
    print("foreign_phrases selftest: OK")


if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]:
        selftest()
    else:
        hits = foreign(open(sys.argv[1], encoding="utf-8").read().splitlines())
        print(f"foreign: {len(hits)}" + (f" (at {', '.join(hits)})" if hits else ""))
