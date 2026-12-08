#!/usr/bin/env python3
"""Run the real `tell transcribe <wav> --json` (Rust + sherpa-onnx) per clip; wall time incl. model load + child peak RSS.
  run_rust_tell.py <tell-binary> <wav-dir> <out.jsonl>   (TELL_HOME must point at a home with the model configured)"""
import json, resource, subprocess, sys, time
from pathlib import Path

tell, wav_dir, out = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
rows = []
for w in sorted(wav_dir.glob("*.wav")):
    t = time.perf_counter()
    p = subprocess.run([tell, "transcribe", str(w), "--json"], capture_output=True, text=True)
    wall = time.perf_counter() - t
    d = json.loads(p.stdout) if p.stdout.strip() else {"ok": False, "stderr": p.stderr[-300:]}
    d.update(id=w.stem, exit=p.returncode, wall_s=round(wall, 3),
             child_peak_rss_mb=round(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss / 1024, 1))
    rows.append(d)
    print(json.dumps({k: v for k, v in d.items() if k not in ("text", "data")} | {k: v for k, v in d.get("data", {}).items() if k != "text"}))
out.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))
