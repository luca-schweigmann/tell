# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["onnx==1.23.2", "onnxruntime==1.31.1", "numpy==2.5.5", "protobuf==7.37.0"]
# ///
"""Erzeugt den korrigierten INT8-Encoder von Parakeet Ultra für sherpa-onnx.

  uv run build-ultra-int8.py <Zielordner> [--fp32 <Ordner mit encoder.onnx und encoder.weights>]

Das fertige INT8-Paket (07.11.2026) komprimiert 29 empfindliche Faltungen zu grob (k2-fsa/sherpa-onnx#4179). Dieses Skript
wiederholt den Schritt aus dem korrigierten Exportskript mit dem veröffentlichten FP32-Encoder. Decoder, Joiner und Tokens
kommen unverändert aus dem INT8-Paket. Jede Datei wird per SHA-256 geprüft, auch das Ergebnis. Braucht rund 6 GB Platz.
"""
import argparse, hashlib, shutil, sys, tempfile, urllib.request
from pathlib import Path

import onnx
from onnxruntime.quantization import QuantType, quantize_dynamic

HF = "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-parakeet-tdt-0.6b-ultra"
FP32 = (f"{HF}/resolve/498006306bf134c16efde32386d42a9ee96005c9", {
    "encoder.onnx": "609ff3ce430c94f7404e31ef6f6c0704fc190c03af1542fc53121332c05b3ae2",
    "encoder.weights": "1209bc92c87a2f596767ae080aec04702d94a2a41eaba4cee5a89f69a9c22c12"})
INT8 = (f"{HF}-int8/resolve/402e1190ce85b9793118ee223db21fb0d12f52db", {
    "decoder.int8.onnx": "1fab98fe6c12aded87d2da66272cc9e148d0a0044ce3850a12fe56302ec4a922",
    "joiner.int8.onnx": "8a71aaccfdba3d451775507a889afd2257d2e754463fd81095a8c8f290f924c2",
    "tok" "ens.txt": "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d"})
RESULT = "61edf8908fbe5ef19a25e0b2bee725722c60931115bf2c6a34617655f2dcf745"


def sha256(path):
    with open(path, "rb") as f: return hashlib.file_digest(f, "sha256").hexdigest()


def fetch(source, folder):
    """Fehlende Dateien laden, vorhandene behalten, alle prüfen."""
    base, files = source
    folder.mkdir(parents=True, exist_ok=True)
    for name, want in files.items():
        path = folder / name
        if not path.exists():
            part = folder / f"{name}.part"
            with urllib.request.urlopen(f"{base}/{name}") as r, open(part, "wb") as f: shutil.copyfileobj(r, f, 1 << 20)
            part.replace(path)
        if (got := sha256(path)) != want: sys.exit(f"{path}: SHA-256 {got}, erwartet {want}")


def float32_convs(model):
    """24 Depthwise- und 5 Subsampling-Faltungen bleiben FP32. quantize_dynamic übergeht unbekannte Namen still."""
    names = [n.name for n in model.graph.node if n.op_type == "Conv"]
    depthwise = [n for n in names if "/depthwise_conv/" in n]
    subsampling = [n for n in names if n.startswith("/pre_encode/")]
    if (len(depthwise), len(subsampling)) != (24, 5):
        sys.exit(f"{len(depthwise)} Depthwise- und {len(subsampling)} Subsampling-Faltungen gefunden, erwartet 24 und 5")
    return depthwise + subsampling


def quantize(fp32, out, exclude):
    """Wie im Exportskript: quantisieren, dann die Metadaten des FP32-Encoders setzen."""
    quantize_dynamic(model_input=str(fp32), model_output=str(out), weight_type=QuantType.QUInt8, nodes_to_exclude=exclude)
    model = onnx.load(out)
    del model.metadata_props[:]
    model.metadata_props.extend(onnx.load(fp32, load_external_data=False).metadata_props)
    onnx.save(model, out)


def existing_encoder_ok(target):
    """Prüft, ob encoder.int8.onnx schon mit dem erwarteten SHA-256 vorliegt (spart ~2,5 GB FP32-Download)."""
    enc = target / "encoder.int8.onnx"
    return enc.is_file() and sha256(enc) == RESULT


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("target", type=Path); ap.add_argument("--fp32", type=Path)
    a = ap.parse_args()
    fetch(INT8, a.target)
    if existing_encoder_ok(a.target):
        print(f"{a.target / 'encoder.int8.onnx'}: {RESULT} (cached)")
        return
    with tempfile.TemporaryDirectory(dir=a.target) as tmp:
        fp32 = a.fp32 or Path(tmp)
        fetch(FP32, fp32)
        part = Path(tmp) / "encoder.int8.onnx"
        quantize(fp32 / "encoder.onnx", part, float32_convs(onnx.load(fp32 / "encoder.onnx", load_external_data=False)))
        got = sha256(part)
        if got != RESULT: sys.exit(f"Encoder: SHA-256 {got}, erwartet {RESULT}")
        part.replace(a.target / "encoder.int8.onnx")
    print(f"{a.target / 'encoder.int8.onnx'}: {got}")


if __name__ == "__main__": main()
