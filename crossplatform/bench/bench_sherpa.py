#!/usr/bin/env python3
"""Parakeet TDT 0.6B v3 via sherpa-onnx: cold start, warm latency per clip, RTF, peak RSS, hyps.

One config per process (clean RSS + cold start):
  bench_sherpa.py --model-dir models/v3-int8 --threads 6 --wav-dir wav --out out/int8_t6.json [--reps 3] [--provider cpu]
Only numbers + hyps of privacy-cleared clips are written; the WAVs stay outside git.
"""
import argparse, json, os, platform, resource, sys, time, wave
from pathlib import Path

import numpy as np
import sherpa_onnx


def read_wav(p):
    with wave.open(str(p)) as w:
        assert w.getnchannels() == 1 and w.getsampwidth() == 2, p
        sr = w.getframerate()
        a = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
    return sr, a


def peak_rss_mb():
    r = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return r / (1024 * 1024) if sys.platform == "darwin" else r / 1024  # macOS bytes, Linux KiB


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--threads", type=int, default=6)
    ap.add_argument("--wav-dir", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--reps", type=int, default=3)
    ap.add_argument("--provider", default="cpu")
    ap.add_argument("--chunk-s", type=float, default=0, help="split audio longer than this at the quietest 100 ms in the last 5 s")
    a = ap.parse_args()
    md = Path(a.model_dir)
    q = ".int8" if (md / "encoder.int8.onnx").exists() else ""
    t0 = time.perf_counter(); wall0 = t0
    rec = sherpa_onnx.OfflineRecognizer.from_transducer(
        encoder=str(md / f"encoder{q}.onnx"), decoder=str(md / f"decoder{q}.onnx"), joiner=str(md / f"joiner{q}.onnx"),
        tokens=str(md / "tokens.txt"), num_threads=a.threads, sample_rate=16000, feature_dim=80,
        decoding_method="greedy_search", model_type="nemo_transducer", provider=a.provider)
    load_s = time.perf_counter() - t0
    rss_after_load = peak_rss_mb()

    def decode_one(sr, x):
        s = rec.create_stream(); s.accept_waveform(sr, x); rec.decode_stream(s); return s.result.text.strip()

    def cuts(sr, x):
        """Chunk boundaries: each chunk <= chunk_s, cut at the lowest-RMS 100 ms frame in its last 5 s (no word split)."""
        n, lim, win, out, start = len(x), int(a.chunk_s * sr), sr // 10, [], 0
        while n - start > lim:
            lo, hi = start + lim - 5 * sr, start + lim
            frames = [(float(np.sqrt(np.mean(x[i:i + win] ** 2))), i + win // 2) for i in range(lo, hi - win, win // 2)]
            cut = min(frames)[1]; out.append((start, cut)); start = cut
        out.append((start, n)); return out

    tail = {"ms": None}  # streaming estimate: earlier chunks are decoded while the user still speaks, key-up waits for the last

    def decode(sr, x):
        if not a.chunk_s or len(x) <= a.chunk_s * sr: tail["ms"] = None; return decode_one(sr, x)
        parts = []
        for s0, e0 in cuts(sr, x):
            t = time.perf_counter(); parts.append(decode_one(sr, x[s0:e0])); tail["ms"] = round((time.perf_counter() - t) * 1000, 1)
        return " ".join(t for t in parts if t)

    clips = sorted(Path(a.wav_dir).glob("*.wav"))
    data = [(c.stem, *read_wav(c)) for c in clips]
    # first inference after load (cold graph / allocator) on the shortest clip
    short = min(data, key=lambda d: len(d[2]))
    t = time.perf_counter(); decode(short[1], short[2]); first_s = time.perf_counter() - t
    rows = []
    for cid, sr, x in data:
        dur = len(x) / sr
        ts, hyp = [], ""
        for _ in range(a.reps):
            t = time.perf_counter(); hyp = decode(sr, x); ts.append(time.perf_counter() - t)
        rows.append({"id": cid, "dur_s": round(dur, 3), "ms": [round(v * 1000, 1) for v in ts],
                     "ms_med": round(sorted(ts)[len(ts) // 2] * 1000, 1), "tail_ms": tail["ms"], "hyp": hyp.strip()})
    tot_audio = sum(r["dur_s"] for r in rows); tot_ms = sum(r["ms_med"] for r in rows)
    out = {"host": platform.node(), "machine": platform.machine(), "system": platform.system(),
           "model": md.name, "threads": a.threads, "provider": a.provider, "chunk_s": a.chunk_s, "sherpa_onnx": sherpa_onnx.__version__,
           "load_s": round(load_s, 3), "first_infer_ms": round(first_s * 1000, 1),
           "rss_after_load_mb": round(rss_after_load, 1), "peak_rss_mb": round(peak_rss_mb(), 1),
           "audio_s": round(tot_audio, 1), "decode_s": round(tot_ms / 1000, 3), "rtf": round(tot_ms / 1000 / tot_audio, 4),
           "rows": rows}
    ru = resource.getrusage(resource.RUSAGE_SELF); wall = time.perf_counter() - wall0
    out["cpu_s"] = round(ru.ru_utime + ru.ru_stime, 1); out["wall_s"] = round(wall, 1); out["avg_cores"] = round((ru.ru_utime + ru.ru_stime) / wall, 2)
    out["affinity"] = sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else None
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    Path(a.out).write_text(json.dumps(out, ensure_ascii=False, indent=1))
    print(json.dumps({k: v for k, v in out.items() if k != "rows"}))


if __name__ == "__main__":
    main()
