"""Clean a call recorded on laptop speakers: line up the mic (L) and call (R) tracks, cancel the
call's echo in the mic, level both voices, mix them.

    clean.py <raw16k.wav> <out-dir> [--verbose]
    clean.py --selftest

A lag map (GCC-PHAT on 30-s windows) tells whether the mic hears the call at all and with
what delay. Where the delay changes, one stream lost audio; silence goes into that stream
so the echo trails the call track by RESIDUAL everywhere. LocalVQE (models/, ./localvqe.sh) then
runs on the whole aligned mic with its own delay search off, but «me» keeps the raw mic bit for
bit wherever the call was silent.

out-dir gets me16k.wav, others16k.wav and mix16k.wav: mono
16 kHz, as long as the aligned input. Prints a warning per lag jump, the drift and one report line.
"""

import ctypes
import os
import pathlib
import resource
import sys
import tempfile
import wave
from collections.abc import Iterator
from contextlib import ExitStack
from dataclasses import dataclass
from itertools import chain
from typing import NamedTuple

import numpy as np
from numpy.lib.stride_tricks import sliding_window_view

RATE, FR, HOP, BLOCK = 16000, 160, 256, 160000               # 10-ms frames, 16-ms AEC hops, 10-s read blocks
WIN, STEP, MAXLAG, MIN_LAG = 30 * RATE, 10 * RATE, RATE, 80  # GCC windows; |lag| < 5 ms is an AAC artifact
CONFIDENT, SAME_LAG, JUMP = 150, 80, 320                     # peak/median; 5 ms; 20 ms
VOTE, RESIDUAL = 0.3, 480                                    # jump refinement; echo trails R by 30 ms once aligned
DRIFT = range(-200, 201, 20)  # ppm tried when no window is confident: 100 ppm smears a 30-s window by 48 samples
AEC_LATENCY, FAR_DB, TAIL, FADE = 256, -40, 20, 160          # samples; dBFS; frames (200 ms); samples (10 ms, ≤ FR)
TARGET_DB, MAX_GAIN_DB, MIN_VOICE, CEILING = -22, 20, 1000, 0.89  # dBFS; dB; frames (10 s); limiter peak
MODELS = pathlib.Path(__file__).resolve().parent / "models"
VQE_LIB, VQE_MODEL = "liblocalvqe.dylib", "localvqe-v1.4-aec-200K-f32.gguf"


class Window(NamedTuple):
    start: int
    lag: int  # lag > 0: the echo in L trails R
    score: float


class Insertion(NamedTuple):
    channel: int  # 0 = L, 1 = R
    at: int  # zeros go before original sample `at` of that channel
    length: int


@dataclass
class Alignment:
    echo: bool
    lag: int  # lag of the first piece
    insertions: list[Insertion]  # initial shift + drift steps + jumps
    jumps: list[Insertion]  # the jumps alone, in time order
    drift_ppm: float
    first_confident: int | None  # start of the first confident window
    doubtful: list[int]  # starts of the windows below CONFIDENT, in raw samples: the map sees no echo there


def open_stereo(path):
    w = wave.open(str(path))
    if (w.getframerate(), w.getsampwidth(), w.getnchannels()) != (RATE, 2, 2):
        w.close()
        raise SystemExit(f"{pathlib.Path(path).name}: expected 16 kHz 16-bit stereo")
    return w


def read_wav(path) -> np.ndarray:
    """(n, channels) int16; small files and tests only."""
    with wave.open(str(path)) as w:
        return np.frombuffer(w.readframes(w.getnframes()), np.int16).reshape(-1, w.getnchannels())


def write_wav(path, x) -> None:
    x = np.asarray(x)
    if x.ndim == 1:
        x = x[:, None]
    with wave.open(str(path), "wb") as w:
        w.setnchannels(x.shape[1])
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(x.astype(np.int16).tobytes())


def to_float(a) -> np.ndarray:
    return a / 32768


def to_int16(x) -> np.ndarray:
    return np.clip(np.round(x * 32768), -32768, 32767).astype(np.int16)


def to_ms(samples) -> int:
    return round(samples * 1000 / RATE)


def clock(samples, tenths=False) -> str:
    """m:ss (m:ss.s with tenths) of a sample index; minutes are unbounded."""
    if tenths:
        m, d = divmod(round(samples * 10 / RATE), 600)
        return f"{m}:{d // 10:02d}.{d % 10}"
    m, sec = divmod(int(samples // RATE), 60)
    return f"{m}:{sec:02d}"


def synth(seconds, lag_ms=200, loss_r=None, loss_l=None, drift_ppm=0, echo=True, near_s=(10, 50), seed=0) -> np.ndarray:
    """A test call, (n, 2) int16: R is noise "talk" with pauses, L its echo (-7 dB, lag_ms later)
    plus an independent near voice. loss_r / loss_l = (at_s, ms) cut from that channel."""
    rng = np.random.default_rng(seed)
    n = round(seconds * RATE)
    t = np.arange(n) / RATE
    r = rng.standard_normal(n) * 0.1 * (t % 2.2 < 1.5)  # -20 dBFS RMS while talking
    l = rng.standard_normal(n) * 0.1 * (t % 1.3 < 0.8) * (t >= near_s[0]) * (t < near_s[1])
    if echo:  # R's sample u lands in L at (u + lag) * (1 + ppm): L's clock runs faster
        u = np.arange(n) / (1 + drift_ppm * 1e-6) - lag_ms * RATE / 1000
        l += np.interp(u, np.arange(n), r, left=0, right=0) * 10 ** (-7 / 20)
    x = np.zeros((n, 2))
    for ch, (y, loss) in enumerate(((l, loss_l), (r, loss_r))):
        if loss:
            at = round(loss[0] * RATE)
            y = np.delete(y, np.s_[at : at + round(loss[1] * RATE / 1000)])
        x[: len(y), ch] = y
    return to_int16(x)


def gcc_lag(left, right, ppm=0) -> tuple[int, float]:
    """Lag of `left` behind `right` (GCC-PHAT, 150–4000 Hz, ±MAXLAG) and its peak/median score.
    ppm: L's clock runs that much faster, so R is stretched to match around the window's centre."""
    if not left.any() or not right.any():
        return 0, 0.0
    if ppm:
        c, i = len(right) / 2, np.arange(len(right))
        right = np.interp(c + (i - c) * (1 - ppm * 1e-6), i, right)
    n = 1 << int(np.ceil(np.log2(2 * len(left))))
    x = np.fft.rfft(left, n) * np.conj(np.fft.rfft(right, n))
    f = np.fft.rfftfreq(n, 1 / RATE)
    x = np.where((f > 150) & (f < 4000), x / (np.abs(x) + 1e-12), 0)
    cc = np.fft.irfft(x, n)
    cc = np.abs(np.concatenate([cc[-MAXLAG:], cc[: MAXLAG + 1]]))
    lags = np.arange(-MAXLAG, MAXLAG + 1)
    cc[np.abs(lags) < MIN_LAG] = 0
    i = int(np.argmax(cc))
    return int(lags[i]), float(cc[i] / (np.median(cc) + 1e-12))


def lag_map(path) -> list[Window]:
    """GCC windows. If none is confident, a clock drift may be smearing the peaks: the three most
    promising windows pick the drift that scores best, and the map is redone with it."""
    with open_stereo(path) as w:

        def read(start):
            w.setpos(start)
            return to_float(np.frombuffer(w.readframes(WIN), np.int16).reshape(-1, 2)).T

        starts = range(0, w.getnframes() - WIN + 1, STEP)
        windows = [Window(s, *gcc_lag(*read(s))) for s in starts]
        if windows and max(x.score for x in windows) < CONFIDENT:
            best = [read(x.start) for x in sorted(windows, key=lambda x: x.score)[-3:]]
            score, ppm = max((max(gcc_lag(*x, p)[1] for x in best), p) for p in DRIFT if p)
            if score >= CONFIDENT:
                windows = [Window(s, *gcc_lag(*read(s), ppm)) for s in starts]
    return windows


def read_at(w, start, k, ch) -> np.ndarray:
    """k samples of one channel from `start`, zeros outside the file."""
    lo, hi = max(start, 0), min(start + k, w.getnframes())
    out = np.zeros(k, np.int16)
    if hi > lo:
        w.setpos(lo)
        out[lo - start : hi - start] = np.frombuffer(w.readframes(hi - lo), np.int16).reshape(-1, 2)[:, ch]
    return out


def ncc(l, r) -> float:
    """Best |normalized cross-correlation| of l along r, where r is len(l) + 32 long (±16 samples)."""
    num = np.correlate(r, l, "valid")
    c = np.concatenate([[0.0], np.cumsum(r * r)])
    energy = np.maximum(c[len(l) :] - c[: len(c) - len(l)], 0)
    return float(np.max(np.abs(num) / (np.sqrt(np.dot(l, l) * energy) + 1e-12)))


def refine(w, lo, hi, a, b) -> tuple[int, int] | None:
    """Earliest and latest boundary in L where lag a gives way to lag b, from 0.2-s votes; None if none vote."""
    step, size = RATE // 10, RATE // 5
    votes = []
    for t in range(lo, hi - size + 1, step):
        l = to_float(read_at(w, t, size, 0))
        ca, cb = (ncc(l, to_float(read_at(w, t - d - 16, size + 32, 1))) for d in (a, b))
        votes.append(0 if max(ca, cb) < VOTE else 1 if ca >= cb else 2)
    v = np.array(votes, int)
    if not v.any():
        return None
    # boundary j sits before window j: a-votes before it plus b-votes from it on
    score = np.concatenate([[0], np.cumsum(v == 1)]) + np.concatenate([np.cumsum((v == 2)[::-1])[::-1], [0]])
    j = np.flatnonzero(score == score.max())
    return int(lo + j[0] * step + step), int(lo + j[-1] * step + step)


def frame_energy(x) -> np.ndarray:
    """Mean square of every 10-ms frame of int16 samples (float scale); a partial last frame is zero-padded."""
    x = to_float(x)
    return np.mean(np.pad(x, (0, -len(x) % FR)).reshape(-1, FR) ** 2, axis=1)


def frame_ms(blocks) -> tuple[np.ndarray, np.ndarray]:
    """frame_energy of both channels of a stream of (l, r) blocks."""
    out = ([], [])
    for b in blocks:
        for ch, x in enumerate(b):
            out[ch].append(frame_energy(x))
    return tuple(np.concatenate(o) if o else np.zeros(0) for o in out)


def align(path, verbose=False) -> Alignment:
    windows = lag_map(path)
    for w in windows if verbose else ():
        print(f"map {clock(w.start)} lag {to_ms(w.lag)} ms score {w.score:.0f}")
    conf = [w for w in windows if w.score >= CONFIDENT]
    if not conf:
        return Alignment(False, 0, [], [], 0.0, None, [])

    pieces = [[conf[0]]]
    for w in conf[1:]:
        if abs(w.lag - pieces[-1][0].lag) <= SAME_LAG:
            pieces[-1].append(w)
        else:
            pieces.append([w])
    lag = lambda p: round(float(np.median([w.lag for w in p])))
    i = 1
    while i < len(pieces) - 1:  # a lone window between two pieces of one lag is an outlier
        if len(pieces[i]) == 1 and abs(lag(pieces[i - 1]) - lag(pieces[i + 1])) <= SAME_LAG:
            pieces[i - 1 : i + 2] = [pieces[i - 1] + pieces[i + 1]]
        else:
            i += 1
    lags = [lag(p) for p in pieces]
    for p, d in zip(pieces, lags) if verbose else ():
        print(f"piece {clock(p[0].start)}–{clock(p[-1].start + WIN)} lag {to_ms(d)} ms")

    lag0 = lags[0]
    insertions = [Insertion(1, 0, lag0 - RESIDUAL) if lag0 > RESIDUAL else Insertion(0, 0, RESIDUAL - lag0)]
    jumps, drift, energy = [], 0, None
    with open_stereo(path) as w:
        for wa, wb, a, b in zip([p[-1] for p in pieces], [p[0] for p in pieces[1:]], lags, lags[1:]):
            ch = 1 if b > a else 0  # the lag grew: R lost audio; it shrank: L did
            mid = (wa.start + wb.start + WIN) // 2  # between the centres of wa and wb
            if abs(b - a) <= JUMP:  # a drift step, into the quietest 10-ms frame within ±5 s
                energy = energy or frame_ms(aligned(path, []))
                f0 = max(mid // FR - 500, 0)
                at = (f0 + int(np.argmin(energy[ch][f0 : mid // FR + 500]))) * FR
                drift += b - a
            else:  # a jump: votes find the boundary; a doubtful stretch keeps the echo trailing R
                lo, hi = refine(w, wa.start, min(wb.start + WIN, w.getnframes()), a, b) or (mid, mid)
                at = max(hi - b, 0) if ch else lo
                if verbose:
                    print(f"jump {clock(lo)}–{clock(hi)} → {'LR'[ch]} at {clock(at, True)}")
            insertions.append(Insertion(ch, at, abs(b - a)))
            if abs(b - a) > JUMP:
                jumps.append(insertions[-1])
    insertions = [i for i in insertions if i.length]
    span = conf[-1].start - conf[0].start
    doubtful = [w.start for w in windows if w.score < CONFIDENT]
    return Alignment(True, lag0, insertions, jumps, 1e6 * drift / span if drift else 0.0, conf[0].start, doubtful)


def channel(w, ch, ins, n) -> Iterator[np.ndarray]:
    """One channel of the file in reads of at most BLOCK, with the zeros of each insertion in place."""
    pos = 0
    for at, length in ins + [(n, 0)]:
        at = min(max(at, pos), n)
        while pos < at:
            k = min(BLOCK, at - pos)
            yield np.frombuffer(w.readframes(k), np.int16).reshape(-1, 2)[:, ch]
            pos += k
        yield np.zeros(length, np.int16)


def blocks(chunks) -> Iterator[np.ndarray]:
    """Re-cut a stream of arrays into blocks of exactly BLOCK samples; the last one may be shorter."""
    buf, have = [], 0
    for c in chunks:
        while len(c):
            take = c[: BLOCK - have]
            buf.append(take)
            have += len(take)
            c = c[len(take) :]
            if have == BLOCK:
                yield np.concatenate(buf)
                buf, have = [], 0
    if have:
        yield np.concatenate(buf)


def aligned(path, insertions) -> Iterator[tuple[np.ndarray, np.ndarray]]:
    """Both channels with their insertions, as equal int16 (l, r) blocks of at most BLOCK samples;
    the channel that ends first is padded with zeros. Two readers, so memory stays flat."""
    with open_stereo(path) as wl, open_stereo(path) as wr:
        n = wl.getnframes()
        ins = [sorted((i.at, i.length) for i in insertions if i.channel == ch) for ch in (0, 1)]
        total = [n + sum(k for _, k in x) for x in ins]
        l, r = (blocks(chain(channel(w, ch, ins[ch], n), [np.zeros(max(total) - total[ch], np.int16)]))
                for ch, w in ((0, wl), (1, wr)))
        yield from zip(l, r)


def excerpt(stream, start, k) -> tuple[np.ndarray, np.ndarray]:
    """Samples [start, start + k) of a stream of (l, r) blocks; stops reading once it has them."""
    parts, pos = [], 0
    for l, r in stream:
        lo, hi = max(start - pos, 0), min(start + k - pos, len(l))
        if hi > lo:
            parts.append((l[lo:hi], r[lo:hi]))
        pos += len(l)
        if pos >= start + k:
            break
    return tuple(np.concatenate(x) for x in zip(*parts))


def localvqe(models: pathlib.Path = MODELS) -> tuple[ctypes.CDLL, int]:
    """LocalVQE's library and a fresh engine, (lib, ctx), with the engine's own delay search off: R is
    aligned already, and that search locks its first confident guess for good, wrong ones too. Never
    call localvqe_reset or localvqe_process_f32 on it: both can turn the search back on."""
    for p in (models / VQE_LIB, models / VQE_MODEL):
        if not p.exists():
            raise SystemExit(f"clean: no {p}; run ./localvqe.sh")
    lib, size, i16 = ctypes.CDLL(str(models / VQE_LIB)), ctypes.c_size_t, ctypes.POINTER(ctypes.c_int16)
    lib.localvqe_new.restype, lib.localvqe_new.argtypes = size, [ctypes.c_char_p]  # a c_int would cut the pointer
    lib.localvqe_set_prealign.restype, lib.localvqe_set_prealign.argtypes = None, [size, ctypes.c_int]
    lib.localvqe_process_frame_s16.argtypes = [size, i16, i16, ctypes.c_int, i16]
    lib.localvqe_last_error.restype, lib.localvqe_last_error.argtypes = ctypes.c_char_p, [size]
    lib.localvqe_hop_length.argtypes = lib.localvqe_sample_rate.argtypes = lib.localvqe_free.argtypes = [size]
    lib.localvqe_free.restype = None
    ctx = lib.localvqe_new(str(models / VQE_MODEL).encode())
    if not ctx:
        raise SystemExit(f"clean: LocalVQE cannot load {models / VQE_MODEL}; run ./localvqe.sh")
    lib.localvqe_set_prealign(ctx, 0)
    hop, rate = lib.localvqe_hop_length(ctx), lib.localvqe_sample_rate(ctx)
    if (hop, rate) != (HOP, RATE):
        lib.localvqe_free(ctx)
        raise SystemExit(f"clean: LocalVQE runs {hop}-sample hops at {rate} Hz, clean.py needs {HOP} at {RATE}")
    return lib, ctx


def aec_stream(blocks, warmup) -> Iterator[tuple[np.ndarray, np.ndarray, np.ndarray]]:
    """LocalVQE over aligned int16 (l, r) blocks; yields (l, r, a) with a[i] lined up with l[i]. Every
    block but the last is BLOCK = 625 hops, as aligned() cuts them. warmup = (l, r) goes through the
    same engine first and its output is dropped, so the echo is cancelled from the first second."""
    lib, ctx = localvqe()
    i16 = ctypes.POINTER(ctypes.c_int16)

    def run(l, r) -> np.ndarray:
        l, r = (np.pad(x, (0, -len(x) % HOP)) for x in (l, r))  # contiguous; a partial last hop: zeros, cut off below
        out = np.empty_like(l)
        for i in range(0, len(l), HOP):
            mic, ref, o = (x[i:].ctypes.data_as(i16) for x in (l, r, out))
            if lib.localvqe_process_frame_s16(ctx, mic, ref, HOP, o):
                raise RuntimeError(lib.localvqe_last_error(ctx))
        return out

    try:
        if warmup is not None:
            run(*warmup)
        zero = np.zeros(HOP, np.int16)
        held, out, skip = [], np.zeros(0, np.int16), AEC_LATENCY  # out[0] lines up with held[0]
        for b in chain(blocks, [None]):
            if b is not None:
                held.append(b)
            o = run(*b) if b is not None else run(zero, zero)  # one zero hop flushes the latency out
            k = min(skip, len(o))
            out, skip = np.concatenate([out, o[k:]]), skip - k
            while held and len(out) >= len(held[0][0]):
                l, r = held.pop(0)
                yield l, r, out[: len(l)]
                out = out[len(l) :]
    finally:
        lib.localvqe_free(ctx)


def dilate(x, before, after) -> np.ndarray:
    """x[i] becomes the max of x[i - after .. i + before]: a mask grows `before` frames ahead of
    each true frame and `after` behind it; a level becomes its running max."""
    out = x.copy()
    for k in range(1, before + 1):
        out[:-k] = np.maximum(out[:-k], x[k:])
    for k in range(1, after + 1):
        out[k:] = np.maximum(out[k:], x[:-k])
    return out


def raw_weight(others, f0, n) -> np.ndarray:
    """Weight of the raw mic for n samples from frame f0: 0 in `others` frames, 1 elsewhere, ramping
    linearly over the FADE raw samples next to each `others` frame, so AEC output never meets raw echo."""
    o = np.pad(others, 1)[f0 : f0 - (-n // FR) + 2]  # o[j], o[j + 1], o[j + 2]: frames f0 + j - 1, f0 + j, f0 + j + 1
    k = np.arange(FR)
    w = np.minimum(np.where(o[:-2, None], (k + 1) / (FADE + 1), 1.0), np.where(o[2:, None], (FR - k) / (FADE + 1), 1.0))
    w[o[1:-1]] = 0
    return w.reshape(-1)[:n]


def level_gain(level_db, voice_frames) -> float:
    """Linear gain that brings a voice at level_db to TARGET_DB (cuts too, boosts at most MAX_GAIN_DB);
    1.0 when there is too little voice to measure."""
    if voice_frames < MIN_VOICE or np.isnan(level_db):
        return 1.0
    return 10 ** (min(TARGET_DB - level_db, MAX_GAIN_DB) / 20)


def limiter(blocks) -> Iterator[np.ndarray]:
    """Peak limiter at CEILING: a gain per 1 ms from the peaks ±5 ms around it (look-ahead and hold),
    instant attack, ~80-ms release. Float blocks in, the same samples out; state runs across blocks."""
    ms, look = RATE // 1000, 5
    buf, hist, cur = np.zeros(0), np.ones(look), 1.0  # hist: the needs of the `look` ms before buf
    for x in chain(blocks, [None]):
        last = x is None
        if not last:
            buf = np.concatenate([buf, x])
        nb = -(-len(buf) // ms) if last else len(buf) // ms  # the last partial ms counts
        m = nb if last else nb - look  # ms blocks whose look-ahead is known
        if m <= 0:
            continue
        seg = np.pad(buf[: nb * ms], (0, max(nb * ms - len(buf), 0)))
        need = np.minimum(1, CEILING / (np.abs(seg).reshape(nb, ms).max(axis=1) + 1e-12))
        seq = np.concatenate([hist, need, np.ones(look if last else 0)])
        g = np.empty(m)
        for i, v in enumerate(sliding_window_view(seq, 2 * look + 1).min(axis=1)[:m]):
            cur = v if v < cur else cur + (v - cur) * 0.0124
            g[i] = cur
        k = min(m * ms, len(buf))
        yield buf[:k] * np.repeat(g, ms)[:k]
        hist, buf = seq[m : m + look], buf[k:]


def runs(mask, least, gap=30) -> list[tuple[int, int]]:
    """(start, end) frames of the stretches of `mask` at least `least` frames long; gaps up to `gap` are bridged."""
    idx = np.flatnonzero(mask)
    if not len(idx):
        return []
    groups = np.split(idx, np.flatnonzero(np.diff(idx) > gap) + 1)
    return [(int(g[0]), int(g[-1]) + 1) for g in groups if g[-1] + 1 - g[0] >= least]


def mono_writer(path):
    w = wave.open(str(path), "wb")
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(RATE)
    return w


@dataclass
class Report:
    echo: bool
    echo_drop_db: float | None
    worst_db: float | None
    worst_at: int  # frame where the worst 30-s window starts
    alignment: Alignment
    raw_pct: float
    cut_s: float  # double talk where the AEC took my voice down by more than 6 dB
    double_s: float
    gain_me_db: float
    gain_others_db: float
    rss_mb: float
    notes: list[str]  # warnings and the drift line, printed before line()

    def line(self) -> str:
        gains = f"gain me {self.gain_me_db:+.1f} dB others {self.gain_others_db:+.1f} dB, rss_mb={self.rss_mb:.0f}"
        if not self.echo:
            return f"clean: echo no, AEC off, {gains}"
        a = self.alignment
        shift = f"shift {'R' if a.lag >= RESIDUAL else 'L'} +{to_ms(abs(a.lag - RESIDUAL))} ms"
        losses = ", ".join(
            f"{'LR'[ch]} {len(js)}×" + (f" ({to_ms(sum(j.length for j in js))} ms)" if js else "")
            for ch in (1, 0) for js in [[j for j in a.jumps if j.channel == ch]])
        drop = "—" if self.echo_drop_db is None else f"{self.echo_drop_db:.1f} dB"
        worst = "—" if self.worst_db is None else f"{self.worst_db:.1f} dB at {clock(self.worst_at * FR)}"
        return (f"clean: echo yes, lag {to_ms(a.lag)} ms, {shift}, losses {losses}, echo drop {drop} "
                f"(worst 30 s {worst}), raw {self.raw_pct:.0f}%, my voice cut >6 dB {self.cut_s:.1f} of "
                f"{self.double_s:.1f} s double talk, {gains}")


def echo_drop(e_l, e_me, mask) -> tuple[float | None, float | None, int]:
    """How far the echo fell, in dB, on the frames of `mask`: overall, and in the worst 30-s window
    (10-s steps) that holds ≥ 5 s of them, with that window's first frame."""
    drop = lambda sl: 10 * np.log10((e_l[sl][mask[sl]].sum() + 1e-10) / (e_me[sl][mask[sl]].sum() + 1e-10))
    win, step = WIN // FR, STEP // FR
    worst = min(((drop(slice(f, f + win)), f) for f in range(0, len(mask) - win + 1, step)
                 if mask[f : f + win].sum() >= 500), default=(None, 0))
    return (drop(slice(None)) if mask.any() else None), *worst


def clean(raw_path, out_dir, verbose=False) -> Report:
    """One alignment and three passes over the file; memory holds only 10-ms frame arrays and BLOCKs."""
    out = pathlib.Path(out_dir)
    a = align(raw_path, verbose)
    notes, lag = [], a.lag
    for i in a.insertions[1:] if a.lag != RESIDUAL else a.insertions:  # past the initial shift
        lag += i.length if i.channel else -i.length
        if i in a.jumps:  # in L time: an R loss shows where the echo resumes at the new lag
            at = i.at + lag if i.channel else i.at
            notes.append(f"warning: clean: lag jump {'-+'[i.channel]}{to_ms(i.length)} ms at {clock(at)} ({'LR'[i.channel]})")
    if a.drift_ppm:
        notes.append(f"clean: drift {a.drift_ppm:+.0f} ppm")

    # pass 1: frame levels, then who talks when
    l_ms, r_ms = frame_ms(aligned(raw_path, a.insertions))
    l_db, r_db = (10 * np.log10(e + 1e-10) for e in (l_ms, r_ms))
    r_late = np.concatenate([np.full(RESIDUAL // FR, -100.0), r_db])[: len(r_db)]  # when R's echo reaches L
    far = r_late > FAR_DB
    others = dilate(far, 2, TAIL)
    r_max = dilate(r_late, 6, 6)
    cand = far & (l_db > -60)
    if a.echo and cand.any():
        gain = float(np.median(l_db[cand] - r_max[cand]))  # the echo path, in dB
        near = l_db > np.maximum(r_max + gain + 10, -45)
    else:
        near = l_db > -45
    echo_only = others & ~dilate(near, 15, 20)
    double = near & far

    # pass 2: «me» = raw mic where the call was silent, AEC output where it was not
    names = ["me16k.wav", "others16k.wav"]
    stream = aligned(raw_path, a.insertions)
    if a.echo:
        stream = aec_stream(stream, excerpt(aligned(raw_path, a.insertions), a.first_confident, WIN))
    me_ms, n_raw, pos = [], 0, 0
    with ExitStack() as stack:
        ws = [stack.enter_context(mono_writer(out / (n + ".part"))) for n in names]
        for l, r, *aec in stream:
            if a.echo:
                w = raw_weight(others, pos // FR, len(l))
                me = to_int16(w * to_float(l) + (1 - w) * to_float(aec[0]))
                n_raw += int(np.count_nonzero(w == 1))
            else:
                me = l
            for wr, x in zip(ws, (me, r)):
                wr.writeframes(x.tobytes())
            me_ms.append(frame_energy(me))
            pos += len(l)
    for n in names:
        os.replace(out / (n + ".part"), out / n)
    me_ms = np.concatenate(me_ms) if me_ms else np.zeros(0)

    # pass 3: levelled mix
    level = lambda e, m: (10 * np.log10(e[m].mean() + 1e-10) if m.any() else float("nan"), int(m.sum()))
    g_me, g_others = level_gain(*level(me_ms, near)), level_gain(*level(r_ms, r_db > FAR_DB))

    def mixed():
        with wave.open(str(out / "me16k.wav")) as wm, wave.open(str(out / "others16k.wav")) as wo:
            while len(m := np.frombuffer(wm.readframes(BLOCK), np.int16)):
                yield to_float(m) * g_me + to_float(np.frombuffer(wo.readframes(BLOCK), np.int16)) * g_others

    with mono_writer(out / "mix16k.wav.part") as wr:
        for y in limiter(mixed()):
            wr.writeframes(to_int16(y).tobytes())
    os.replace(out / "mix16k.wav.part", out / "mix16k.wav")

    # under the call, a near voice the mask cannot see counts as echo; frames in map windows that see no
    # echo do not count at all, or the user's voice under R would pass for echo there
    seen = np.ones(len(echo_only), bool)
    for d in a.doubtful:
        seen[d // FR : (d + WIN) // FR] = False
    drop, worst, worst_at = echo_drop(l_ms, me_ms, echo_only & seen)
    if verbose:
        for name, mask, least in (("double talk", double, 100), ("others only", echo_only, 200)):
            print(f"{name}: " + ", ".join(f"{clock(f0 * FR)} ({(f1 - f0) / 100:.1f} s)" for f0, f1 in runs(mask, least)))
    return Report(
        echo=a.echo,
        echo_drop_db=drop if a.echo else None,
        worst_db=worst if a.echo else None,
        worst_at=worst_at,
        alignment=a,
        raw_pct=100 * n_raw / max(pos, 1),
        cut_s=np.count_nonzero(double & (l_ms > me_ms * 10 ** 0.6)) / 100,
        double_s=np.count_nonzero(double) / 100,
        gain_me_db=20 * np.log10(g_me),
        gain_others_db=20 * np.log10(g_others),
        rss_mb=resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024**2,  # bytes on macOS
        notes=notes,
    )


def selftest() -> None:
    s = lambda sec: round(sec * RATE)
    ms = lambda v: round(v * RATE / 1000)
    with tempfile.TemporaryDirectory() as t:
        t = pathlib.Path(t)
        raw, out = t / "raw.wav", t / "aligned.wav"

        def residual_lags(a):  # what a fresh map sees in the aligned file
            write_wav(out, np.concatenate([np.column_stack(b) for b in aligned(raw, a.insertions)]))
            return [w.lag for w in lag_map(out) if w.score >= CONFIDENT]

        # a loss in R mid-speech, then one in L: both found, R first
        write_wav(raw, synth(200, loss_r=(69.0, 287), loss_l=(139.5, 197)))
        a = align(raw)
        r = [(i.at, i.length) for i in a.insertions if i.channel == 1]
        l = [(i.at, i.length) for i in a.insertions if i.channel == 0]
        assert a.echo and abs(a.lag - ms(200)) <= ms(10), a
        assert len(r) == 2 and r[0][0] == 0 and abs(r[0][1] - ms(170)) <= ms(10), r
        assert abs(r[1][0] - s(69.0)) <= s(0.2) and abs(r[1][1] - ms(287)) <= ms(10), r
        assert len(l) == 1 and abs(l[0][0] - s(139.5)) <= s(0.2) and abs(l[0][1] - ms(197)) <= ms(10), l
        assert [j.channel for j in a.jumps] == [1, 0], a.jumps
        lags = residual_lags(a)
        assert lags and all(abs(v - RESIDUAL) <= ms(1) for v in lags), lags

        # a loss in R during a pause (69.7–70.4 s): the insertion goes late, where R resumes (~70.11 s)
        write_wav(raw, synth(200, loss_r=(70.0, 287)))
        at = [j.at for j in align(raw).jumps]
        assert len(at) == 1 and s(70.0) <= at[0] <= s(70.2), at

        # clock drift: small steps into R, no jumps
        write_wav(raw, synth(300, drift_ppm=100))
        a = align(raw)
        assert not a.jumps and abs(a.drift_ppm - 100) <= 30, a
        lags = residual_lags(a)
        assert lags and all(abs(v - RESIDUAL) <= ms(6) for v in lags), lags

        # no echo: headphones, a silent call channel, a call shorter than one window
        write_wav(raw, synth(200, echo=False))
        a = align(raw)
        assert not a.echo and not a.insertions, a
        x = synth(60)
        x[:, 1] = 0
        write_wav(raw, x)
        assert not align(raw).echo
        write_wav(raw, synth(5))
        assert not align(raw).echo

        # echo only from 60 s on (speakers switched on mid-call): the doubtful windows cover the echo-free start
        x, x0 = synth(120), synth(120, echo=False)
        x[: s(60), 0] = x0[: s(60), 0]
        write_wav(raw, x)
        a = align(raw)
        assert a.echo and a.doubtful[:4] == [0, s(10), s(20), s(30)] and all(d < s(60) for d in a.doubtful), a

        # the engine's own delay search stays off: 5 s of echo 80 ms later than the rest must not lock it there
        x, d = synth(30, lag_ms=30, near_s=(0, 0)), synth(30, lag_ms=110, near_s=(0, 0))
        l = np.where(np.arange(s(30)) < s(5), d[:, 0], x[:, 0]).astype(np.int16)
        a = np.concatenate([b[2] for b in aec_stream(iter([(l, x[:, 1])]), None)])
        e = lambda v: float(np.sum(to_float(v[s(10):]) ** 2))
        drop = 10 * np.log10(e(l) / (e(a) + 1e-12))
        assert drop >= 20, drop

        # no library or model, or a broken model: SystemExit says how to get them
        (t / "none").mkdir()
        (t / "junk").mkdir()
        (t / "junk" / VQE_LIB).symlink_to(MODELS / VQE_LIB)
        (t / "junk" / VQE_MODEL).write_bytes(b"junk")
        for m in (t / "none", t / "junk"):
            try:
                localvqe(m)
                raise AssertionError(m)
            except SystemExit as e:
                assert "./localvqe.sh" in str(e), e

        # blocks only bound memory, they cut nothing: the call read in 10-s, 4.8-s or one block gives the same bytes
        write_wav(raw, synth(60, loss_r=(19.95, 120)))  # the R loss straddles the 20-s boundary of the 10-s cut
        keep, outs = BLOCK, []
        for block in (keep, 76800, s(60)):  # multiples of FR and HOP
            globals()["BLOCK"] = block
            clean(raw, t)
            outs.append([(t / f).read_bytes() for f in ("me16k.wav", "others16k.wav", "mix16k.wav")])
        globals()["BLOCK"] = keep
        assert outs[0] == outs[1] == outs[2]

        for sec, kw in ((200, dict(loss_r=(69.0, 287), loss_l=(139.5, 197))), (300, dict(drift_ppm=100))):
            write_wav(raw, synth(sec, **kw))
            rep = clean(raw, t)
            assert rep.echo and rep.echo_drop_db is not None and rep.worst_db is not None, rep.line()
            assert rep.line().startswith("clean: echo yes, lag "), rep.line()
            me, others, mix = (read_wav(t / f)[:, 0] for f in ("me16k.wav", "others16k.wav", "mix16k.wav"))
            ins = align(raw).insertions
            l = np.concatenate([b[0] for b in aligned(raw, ins)])
            assert len(me) == len(others) == len(mix) == len(l)
            # echo down ≥ 20 dB where only R sounds, ≥ 10 dB in each 30-s window with ≥ 5 s of that. The synth
            # knows where its near voice is; the report's mask cannot see it under a call only 7 dB quieter.
            # That voice is white noise, not speech, so out of LocalVQE's domain: ±1 s around it does not count.
            write_wav(t / "near.wav", synth(sec, echo=False, **kw))  # the near voice alone, same insertions
            near = frame_energy(np.concatenate([b[0] for b in aligned(t / "near.wav", ins)])) > 0
            far = np.concatenate([np.zeros(RESIDUAL // FR, bool), frame_energy(others) > 10 ** (FAR_DB / 10)])
            drop, worst, _ = echo_drop(frame_energy(l), frame_energy(me), far[: len(near)] & ~dilate(near, 100, 100))
            assert drop >= 20 and worst >= 10, (drop, worst, rep.line())
            # raw mic, bit for bit, where the call was silent for 300 ms before and stays silent 50 ms after
            busy = np.convolve((others != 0).astype(int), np.ones(s(0.35), int))[s(0.05):s(0.05) + len(others)]
            quiet = busy == 0
            assert quiet.mean() >= 0.1 and np.array_equal(me[quiet], l[quiet]), quiet.mean()

        x = synth(200, echo=False)                       # headphones: both tracks untouched
        write_wav(raw, x)
        rep = clean(raw, t)
        assert not rep.echo and rep.line().startswith("clean: echo no, AEC off"), rep.line()
        assert np.array_equal(read_wav(t / "me16k.wav")[:, 0], x[:, 0])
        assert np.array_equal(read_wav(t / "others16k.wav")[:, 0], x[:, 1])
        write_wav(raw, synth(5))                         # shorter than one GCC window
        clean(raw, t)
        assert all(len(read_wav(t / f)) == s(5) for f in ("me16k.wav", "others16k.wav", "mix16k.wav"))

        # the AEC's latency (AEC_LATENCY) is compensated: output lines up with input
        l = synth(20, echo=False, near_s=(0, 20))[:, 0]
        a = np.concatenate([b[2] for b in aec_stream(iter([(l, np.zeros_like(l))]), None)])
        seg = l[s(5):s(6)].astype(float)
        best = max(range(-400, 401), key=lambda k: float(np.dot(a[s(5) + k:s(6) + k].astype(float), seg)))
        assert len(a) == len(l) and best == 0, best

        db = lambda g: 20 * np.log10(g)
        assert abs(db(level_gain(-30, 2000)) - 8) < 1e-9 and abs(db(level_gain(-50, 2000)) - 20) < 1e-9
        assert abs(db(level_gain(-10, 2000)) + 12) < 1e-9
        assert level_gain(-30, MIN_VOICE - 1) == 1.0 and level_gain(float("nan"), 0) == 1.0

        x = 2.0 * np.sin(2 * np.pi * 440 * np.arange(s(1) - 7) / RATE)   # 2x full scale, not whole ms
        y = np.concatenate(list(limiter(iter([x]))))
        assert len(y) == len(x) and np.abs(y).max() <= CEILING + 1e-9
        assert np.allclose(np.concatenate(list(limiter(iter(np.array_split(x, 17))))), y)
        assert np.allclose(np.concatenate(list(limiter(iter([x / 4])))), x / 4)   # below the ceiling: untouched

        a16 = np.arange(-32768, 32768).astype(np.int16)
        assert np.array_equal(to_int16(to_float(a16)), a16)
        assert to_int16(np.array([1.5, -1.5])).tolist() == [32767, -32768]
    print("clean.py selftest: OK")


def main() -> None:
    args = sys.argv[1:]
    if args == ["--selftest"]:
        selftest()
        return
    paths = [x for x in args if x != "--verbose"]
    if len(paths) != 2 or any(p.startswith("-") for p in paths):
        raise SystemExit(__doc__)
    rep = clean(*paths, verbose="--verbose" in args)
    print("\n".join(rep.notes + [rep.line()]))


if __name__ == "__main__":
    main()
