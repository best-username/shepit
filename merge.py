"""Merge per-segment mono WAVs into one stereo WAV: left = mic, right = call (system audio).

    merge.py <dir> <out.wav> [--keep SECONDS]   dir holds mic-N.wav / system-N.wav (16 kHz, 16-bit, mono)
    merge.py --selftest

--keep cuts the output after SECONDS: after a quiet-call auto-stop the app asks to keep the call
up to its last sound + 30 s, so the 15 quiet minutes before the stop are not transcribed.

Within a segment the shorter stream is padded with silence; segments follow in numeric
order (2 before 10). Reads 10-second blocks, so memory stays flat for any call length.
Prints the peak of each channel; a call channel of pure zeros usually means the System
Audio Recording permission is missing.
"""

import pathlib
import re
import resource
import sys
import tempfile
import wave

import numpy as np

RATE = 16000
BLOCK = RATE * 10
SEGMENT = re.compile(r"(mic|system)-(\d+)\.wav")


def segments(d: pathlib.Path) -> list[tuple[pathlib.Path, pathlib.Path]]:
    numbers = sorted({int(m.group(2)) for p in d.iterdir() if (m := SEGMENT.fullmatch(p.name))})
    return [(d / f"mic-{n}.wav", d / f"system-{n}.wav") for n in numbers]


def open_mono(path: pathlib.Path):
    if not path.exists():
        return None
    w = wave.open(str(path))
    if (w.getframerate(), w.getsampwidth(), w.getnchannels()) != (RATE, 2, 1):
        raise SystemExit(f"{path.name}: expected 16 kHz 16-bit mono")
    return w


def read(w, n: int) -> np.ndarray:
    if w is None:
        return np.zeros(n, np.int16)
    a = np.frombuffer(w.readframes(n), np.int16)
    return np.pad(a, (0, n - len(a)))


def merge(d: pathlib.Path, out: pathlib.Path, keep: int | None = None) -> list[int]:
    peaks = [0, 0]
    room = keep * RATE if keep is not None else None  # frames still allowed in the output
    with wave.open(str(out), "wb") as o:
        o.setnchannels(2)
        o.setsampwidth(2)
        o.setframerate(RATE)
        for mic_path, system_path in segments(d):
            mic, system = open_mono(mic_path), open_mono(system_path)
            opened = [w for w in (mic, system) if w is not None]
            total = max((w.getnframes() for w in opened), default=0)
            if room is not None:
                total, room = min(total, room), room - min(total, room)
            for start in range(0, total, BLOCK):
                n = min(BLOCK, total - start)
                left, right = read(mic, n), read(system, n)
                for i, channel in enumerate((left, right)):
                    peaks[i] = max(peaks[i], int(np.abs(channel.astype(np.int32)).max(initial=0)))
                o.writeframes(np.column_stack([left, right]).tobytes())
            for w in opened:
                w.close()
    return peaks


def selftest() -> None:
    with tempfile.TemporaryDirectory() as t:
        d = pathlib.Path(t)

        def write(name, values):
            with wave.open(str(d / name), "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(RATE)
                w.writeframes(np.asarray(values, np.int16).tobytes())

        write("mic-1.wav", [100] * 3)      # mic shorter than the call: padded with silence
        write("system-1.wav", [-200] * 5)
        write("mic-2.wav", [300] * 2)      # no system-2: silence on the right
        write("mic-10.wav", [7])           # numeric order: 10 comes after 2
        write("system-10.wav", [8])
        out = d / "out" / "merged.wav"
        out.parent.mkdir()
        peaks = merge(d, out)
        with wave.open(str(out)) as w:
            assert (w.getnchannels(), w.getframerate()) == (2, RATE)
            frames = np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, 2).tolist()
    expected = [[100, -200]] * 3 + [[0, -200]] * 2 + [[300, 0]] * 2 + [[7, 8]]
    assert frames == expected, frames
    assert peaks == [300, 200], peaks
    with tempfile.TemporaryDirectory() as t:  # --keep 3: all 2 s of segment 1, 1 s of segment 2
        d = pathlib.Path(t)
        for name, n in (("mic-1.wav", RATE * 2), ("system-1.wav", RATE * 2), ("mic-2.wav", RATE * 3)):
            with wave.open(str(d / name), "wb") as w:
                w.setnchannels(1)
                w.setsampwidth(2)
                w.setframerate(RATE)
                w.writeframes(np.full(n, 5, np.int16).tobytes())
        merge(d, d / "kept.wav", keep=3)
        with wave.open(str(d / "kept.wav")) as w:
            assert w.getnframes() == RATE * 3, w.getnframes()
    print("merge.py selftest: OK")


def main() -> None:
    if sys.argv[1:] == ["--selftest"]:
        selftest()
        return
    d, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
    keep = int(sys.argv[4]) if sys.argv[3:4] == ["--keep"] else None
    if not segments(d):
        raise SystemExit(f"no mic-N.wav / system-N.wav in {d}")
    peaks = merge(d, out, keep)
    if keep is not None:
        print(f"kept the first {keep} s (quiet tail after the auto-stop dropped)")
    rss_mb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024**2  # bytes on macOS
    print(f"peaks: mic={peaks[0]} call={peaks[1]} rss_mb={rss_mb:.0f}")
    if peaks[1] == 0:
        print("warning: канал дзвінка порожній — перевір дозвіл на системний звук")


if __name__ == "__main__":
    main()
