"""Who spoke when, in which language: one Whisper track per language, made of speech only.

    diarize.py <in16k.wav> <out-dir> <prefix> [--speakers N] [--threshold T] [--language L]

sherpa-onnx (pyannote segmentation 3.0 + a WeSpeaker embedding, local ONNX models in models/)
finds the turns and clusters them by voice; --speakers 1 keeps the turns but one speaker (the mic).
Clusters with little speech (under MIN_SPEAKER_SHARE of the channel's speech, at least
MIN_SPEAKER_SECONDS) are a voice split in two or a cough: their turns go to the speaker heard
closest in time.

Languages (--language auto): Whisper guesses the language of every turn (one whisper-cli run for
all of them, `-dl`). A guess on a short turn is often wrong (a daily in Ukrainian and Russian came
out with Czech, Spanish and Romanian turns), so: the call's languages are those with a real share
of the long turns; each speaker gets their main one; a turn keeps its own language only when it is
long, the guess is sure, and the language is one of the call's. --language <code>: that code for all.

For each language l it writes <out-dir>/<prefix>-<l>.wav: that language's turns one after another,
0.3 s apart, nothing else, so Whisper works on speech only; and <same name>.turns, one line per
turn: start and end in the call, speaker, offset in the track (s), number among all
turns of the channel (a gap in the numbers = a turn on another language's track). The pipeline maps every
word back to its call time and speaker with it. Speakers are numbered by their first turn. Prints the
tracks: file, language (TAB-separated); logs a summary to stderr. Env: WHISPER_BIN (whisper-cli),
CALLREC_MODEL (the Whisper model).

--speakers N: the number of speakers, when known (no merging of small clusters then); --threshold: the clustering distance, smaller =
more speakers (default 1.0: a 54-min team daily over Meet with 4 voices besides mine came out as 39 at 0.65, 16 at
0.8, 8 at 0.9, 5 at 1.0 (one of them 57 s) and 2 at 1.1; synthetic voices merged only above 0.8).
--selftest checks the merging rules.
"""

import argparse
import collections
import os
import pathlib
import re
import subprocess
import sys
import wave

import numpy as np

HERE = pathlib.Path(__file__).resolve().parent
MODELS = pathlib.Path(os.environ.get("CALLREC_MODELS") or HERE / "models")  # process-call.sh sets it
SEGMENTATION = MODELS / "sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
EMBEDDING = MODELS / "wespeaker_en_voxceleb_resnet34_LM.onnx"
RATE = 16000
GAP = 0.3                    # silence between turns glued into one track, s
MIN_SPEAKER_SECONDS = 15.0   # a cluster with less speech than this...
MIN_SPEAKER_SHARE = 0.015    # ...or than this share of all speech is not a speaker of its own
DETECT_SECONDS = 1.0         # turns shorter than this are not even guessed
VOTE_SECONDS = 3.0           # a guess counts towards a speaker's language from this turn length
OWN_SECONDS = 5.0            # a turn keeps a language other than its speaker's from this length...
OWN_PROBABILITY = 0.8        # ...when Whisper is this sure
CALL_SHARE = 0.1             # a language is one of the call's with this share of the voted speech
DETECT_BATCH = 200           # files per whisper-cli start (the model loads once per start)

Turn = tuple[float, float, int]


def read(path: pathlib.Path) -> np.ndarray:
    with wave.open(str(path)) as w:
        if w.getnchannels() != 1 or w.getsampwidth() != 2 or w.getframerate() != RATE:
            sys.exit(f"diarize: {path} must be 16 kHz mono 16-bit")
        return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16)


def write(path: pathlib.Path, samples: np.ndarray) -> None:
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(samples.tobytes())


def tidy(turns: list[Turn], merge: bool = True) -> list[Turn]:
    """Drop small clusters into their nearest neighbour in time (merge), renumber by first turn (1-based)."""
    total: dict[int, float] = collections.defaultdict(float)
    for s, e, k in turns:
        total[k] += e - s
    floor = max(MIN_SPEAKER_SECONDS, MIN_SPEAKER_SHARE * sum(total.values()))
    keep = {k for k, t in total.items() if t >= floor or not merge} or ({max(total, key=total.get)} if total else set())
    out = []
    for i, (s, e, k) in enumerate(turns):
        if k not in keep:
            near = [(min(abs(s - e2), abs(s2 - e)), k2) for j, (s2, e2, k2) in enumerate(turns) if j != i and k2 in keep]
            k = min(near)[1] if near else k
        out.append((s, e, k))
    order: dict[int, int] = {}
    for _, _, k in out:
        order.setdefault(k, len(order) + 1)
    return [(s, e, order[k]) for s, e, k in out]


def settle_languages(turns: list[Turn], guesses: list[tuple[str, float] | None]) -> list[str]:
    """Each turn's language from Whisper's guesses (language, probability) per turn, see the module doc."""
    votes: dict[int, collections.Counter] = collections.defaultdict(collections.Counter)
    for (s, e, k), g in zip(turns, guesses):
        if g and e - s >= VOTE_SECONDS:
            votes[k][g[0]] += e - s
    everyone = sum(votes.values(), collections.Counter())
    if not everyone:  # nothing long enough: the plain guesses, else auto
        for (s, e, k), g in zip(turns, guesses):
            if g:
                everyone[g[0]] += e - s
    if not everyone:
        return ["auto"] * len(turns)
    total = sum(everyone.values())
    top = everyone.most_common(1)[0][0]
    call = {lang for lang, t in everyone.items() if t >= CALL_SHARE * total} | {top}
    main = {}
    for k in {k for _, _, k in turns}:
        mine = [(t, lang) for lang, t in votes[k].items() if lang in call]
        main[k] = max(mine)[1] if mine else top
    out = []
    for (s, e, k), g in zip(turns, guesses):
        own = g and e - s >= OWN_SECONDS and g[1] >= OWN_PROBABILITY and g[0] in call
        out.append(g[0] if own else main[k])
    return out


def diarize(audio: np.ndarray, speakers: int, threshold: float) -> list[Turn]:
    import sherpa_onnx

    threads = max(2, min(8, (os.cpu_count() or 4) // 2))
    config = sherpa_onnx.OfflineSpeakerDiarizationConfig(
        segmentation=sherpa_onnx.OfflineSpeakerSegmentationModelConfig(
            pyannote=sherpa_onnx.OfflineSpeakerSegmentationPyannoteModelConfig(model=str(SEGMENTATION)),
            num_threads=threads,
        ),
        embedding=sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(EMBEDDING), num_threads=threads),
        clustering=sherpa_onnx.FastClusteringConfig(num_clusters=speakers or -1, threshold=threshold),
        min_duration_on=0.3,
        min_duration_off=0.5,
    )
    if not config.validate():
        sys.exit("diarize: bad config (are the models in models/? run ./install.sh)")
    sd = sherpa_onnx.OfflineSpeakerDiarization(config)
    result = sd.process(audio.astype(np.float32) / 32768).sort_by_start_time()
    return [(r.start, r.end, r.speaker) for r in result]


def detect(audio: np.ndarray, turns: list[Turn], work: pathlib.Path) -> list[tuple[str, float] | None]:
    """Whisper's (language, probability) for each turn long enough to guess; None for the rest."""
    clips: dict[str, int] = {}
    work.mkdir(parents=True, exist_ok=True)
    for i, (s, e, _) in enumerate(turns):
        if e - s >= DETECT_SECONDS:
            path = work / f"turn-{i:05d}.wav"
            write(path, audio[int(s * RATE):int(e * RATE)])
            clips[str(path)] = i
    found: list[tuple[str, float] | None] = [None] * len(turns)
    files = list(clips)
    for b in range(0, len(files), DETECT_BATCH):
        args = [os.environ.get("WHISPER_BIN", "whisper-cli"), "-m", os.environ.get("CALLREC_MODEL", ""), "-l", "auto", "-dl"]
        for f in files[b:b + DETECT_BATCH]:
            args += ["-f", f]
        run = subprocess.run(args, capture_output=True, text=True)
        if run.returncode != 0:
            # half the turns unguessed would let the others' votes pick their language
            sys.exit(f"diarize: language detection failed ({run.returncode}): {run.stderr.strip()[-300:]}")
        current = None
        for line in (run.stdout + run.stderr).splitlines():
            if m := re.search(r"processing '(.+)' \(\d+ samples", line):
                current = clips.get(m.group(1))
            elif (m := re.search(r"auto-detected language: (\w+)(?: \(p = ([0-9.]+)\))?", line)) and current is not None:
                found[current] = (m.group(1), float(m.group(2) or 1))
                current = None
    for f in files:
        pathlib.Path(f).unlink(missing_ok=True)
    work.rmdir()
    return found


def selftest() -> None:
    # small clusters go to the speaker closest in time; numbering follows first turns
    turns = [(0.0, 50.0, 7), (50.2, 51.0, 3), (51.1, 120.0, 2), (120.5, 200.0, 7)]
    assert tidy(turns) == [(0.0, 50.0, 1), (50.2, 51.0, 2), (51.1, 120.0, 2), (120.5, 200.0, 1)], tidy(turns)
    # a cluster under 1.5% of a long call's speech is small even past 15 s
    turns = [(0.0, 1000.0, 1), (1000.0, 2000.0, 2), (2000.0, 2020.0, 3)]
    assert {k for _, _, k in tidy(turns)} == {1, 2}
    # only small ones: the biggest is kept, the rest join it
    assert tidy([(0.0, 1.0, 4), (2.0, 4.0, 5)]) == [(0.0, 1.0, 1), (2.0, 4.0, 1)]
    assert tidy([]) == []
    assert {k for _, _, k in tidy(turns, merge=False)} == {1, 2, 3}
    # languages: Czech on a short turn and Spanish on a long unsure one take the speaker's main
    # language; a long sure English turn keeps English, English being one of the call's
    turns = [(0, 60, 1), (60, 62, 1), (62, 70, 1), (70, 130, 2), (130, 150, 2), (150, 151, 2)]
    guesses = [("uk", 0.9), ("cs", 0.9), ("es", 0.5), ("ru", 0.95), ("en", 0.95), None]
    assert settle_languages(turns, guesses) == ["uk", "uk", "uk", "ru", "en", "ru"], settle_languages(turns, guesses)
    # a rare language (under 10% of the voted speech) is not one of the call's even when sure
    turns = [(0, 100, 1), (100, 106, 1)]
    assert settle_languages(turns, [("uk", 0.9), ("pt", 0.99)]) == ["uk", "uk"]
    assert settle_languages([(0, 0.5, 1)], [None]) == ["auto"]
    assert settle_languages([(0, 2, 1)], [("en", 0.9)]) == ["en"]
    print("selftest: OK")


def main() -> None:
    if sys.argv[1:] == ["--selftest"]:
        return selftest()
    p = argparse.ArgumentParser()
    p.add_argument("wav", type=pathlib.Path)
    p.add_argument("out", type=pathlib.Path)
    p.add_argument("prefix")
    p.add_argument("--speakers", type=int, default=0)
    p.add_argument("--threshold", type=float, default=1.0)
    p.add_argument("--language", default="auto")
    a = p.parse_args()
    audio = read(a.wav)
    # a count given by hand is kept as it is: no cluster is too small then
    turns = tidy(diarize(audio, a.speakers, a.threshold), merge=not a.speakers) if audio.any() else []
    a.out.mkdir(parents=True, exist_ok=True)
    if a.language == "auto":
        languages = settle_languages(turns, detect(audio, turns, a.out / f"{a.prefix}-turns"))
    else:
        languages = [a.language] * len(turns)
    talk: dict[int, float] = collections.defaultdict(float)
    for s, e, k in turns:
        talk[k] += e - s
    print(f"diarize {a.prefix}: {len(turns)} turns, {len(talk)} speaker(s): "
          + ", ".join(f"{k}: {round(t)} s" for k, t in sorted(talk.items()))
          + "; languages: " + ", ".join(f"{lang}: {n} turns" for lang, n in collections.Counter(languages).most_common()),
          file=sys.stderr)
    gap = np.zeros(int(GAP * RATE), dtype=np.int16)
    for lang in sorted(set(languages)):
        parts, lines, offset = [], [], 0.0
        for i, ((s, e, k), l) in enumerate(zip(turns, languages)):
            if l != lang:
                continue
            clip = audio[int(s * RATE):min(int(e * RATE), len(audio))]
            lines.append(f"{s:.3f}\t{e:.3f}\t{k}\t{offset:.3f}\t{i}\n")
            parts += [clip, gap]
            offset += (len(clip) + len(gap)) / RATE
        path = a.out / f"{a.prefix}-{lang}.wav"
        write(path, np.concatenate(parts))
        path.with_suffix(".turns").write_text("".join(lines))
        print(f"{path}\t{lang}")


if __name__ == "__main__":
    main()
