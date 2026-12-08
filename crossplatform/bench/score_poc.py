#!/usr/bin/env python3
"""Score sherpa-onnx PoC runs (out/*.json from bench_sherpa.py) on the Mac: WER vs Tell macOS (Parakeet v3, ANE) and vs silver ref.

  <e24 venv>/bin/python crossplatform/bench/score_poc.py <out-dir> [more dirs] > table.md
Mac reference = Tell's own Parakeet TDT 0.6B v3 (FluidAudio/CoreML) hyps: test400 `v31_stt.jsonl`, test_long `tell51_test_long_stt.jsonl`.
Prints only numbers (no transcript text): the hyps stay in $REAL_DATA.
"""
import json, sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent / "bench/real"))
import score  # noqa: E402  (norm, wer, DATA)

R = score.DATA / "results"
MAC = {}
for p in [R / "test400/v31_stt.jsonl", R / "pure_swift6/tell51_test_long_stt.jsonl"]:
    for l in open(p):
        r = json.loads(l); MAC.setdefault(r["id"], r)
SILVER = {r["id"]: r["ref"] for r in score.load_manifest()}
CLIPS = [l.strip() for l in open(HERE / "clips.txt") if l.strip()]


def bucket(d): return "kurz" if d < 10 else ("mittel" if d < 60 else "lang")


def summarize(f):
    o = json.loads(Path(f).read_text()); rows = {r["id"]: r for r in o["rows"]}
    assert set(rows) == set(CLIPS), f
    by = {}
    for r in o["rows"]: by.setdefault(bucket(r["dur_s"]), []).append(r["ms_med"])
    med = lambda xs: sorted(xs)[len(xs) // 2]
    pairs_mac = [(score.norm(MAC[i]["hyp"]), score.norm(rows[i]["hyp"])) for i in CLIPS]
    pairs_ref = [(score.norm(SILVER[i]), score.norm(rows[i]["hyp"])) for i in CLIPS]
    return {"file": Path(f).name, "host": o["host"], "model": o["model"], "threads": o["threads"], "load_s": o["load_s"],
            "first_ms": o["first_infer_ms"], "kurz_ms": med(by["kurz"]), "mittel_ms": med(by["mittel"]), "lang_ms": med(by["lang"]),
            "rtf": o["rtf"], "rss_mb": o["peak_rss_mb"], "wer_vs_mac": score.wer(pairs_mac), "wer_vs_ref": score.wer(pairs_ref),
            "empty": sum(1 for i in CLIPS if not rows[i]["hyp"]), "chunk_s": o.get("chunk_s") or "-",
            "tail_lang_ms": med([r["tail_ms"] for r in o["rows"] if r.get("tail_ms")]) if any(r.get("tail_ms") for r in o["rows"]) else "-",
            "avg_cores": o.get("avg_cores", "-"), "cpus": len(o["affinity"]) if o.get("affinity") else "-"}


def main():
    files = sorted(f for d in sys.argv[1:] for f in Path(d).glob("*.json"))
    mac_ref = score.wer([(score.norm(SILVER[i]), score.norm(MAC[i]["hyp"])) for i in CLIPS])
    mac_stt = [MAC[i].get("stt_ms") for i in CLIPS]
    print(f"Tell macOS ANE (Referenz): WER vs Silver-Ref {mac_ref} %, stt_ms je Clip {[round(x) if x else None for x in mac_stt]}\n")
    cols = ["file", "host", "model", "threads", "cpus", "chunk_s", "load_s", "first_ms", "kurz_ms", "mittel_ms", "lang_ms", "tail_lang_ms",
            "rtf", "rss_mb", "avg_cores", "wer_vs_mac", "wer_vs_ref", "empty"]
    print("| " + " | ".join(cols) + " |"); print("|" + "---|" * len(cols))
    for f in files:
        s = summarize(f)
        print("| " + " | ".join(str(s[k]) for k in cols) + " |")


if __name__ == "__main__":
    main()
