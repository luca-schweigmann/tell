#!/usr/bin/env python3
"""Quantize HexCleanupTagger.mlpackage to int8 Core ML weights on a Mac.

Usage:
    python3 ios/scripts/quantize-cleanup-tagger.py \
        ios/HEXMobile/CleanupTagger/HexCleanupTagger.mlpackage \
        /tmp/HexCleanupTagger-int8.mlpackage

This is a manual Mac Studio helper, not part of the Xcode build. It never overwrites the
checked-in package. Before replacing the bundled weights, run the cleanup parity tests
(ios/HEXMobileTests/CleanupTaggerTests.swift against cleanup-tagger-handwritten.json)
and compare uncompressed sizes and word-level P(DELETE) against the current package.
"""

import argparse
import sys
from pathlib import Path


def package_size(path: Path) -> int:
    return sum(item.stat().st_size for item in path.rglob("*") if item.is_file())


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="existing .mlpackage to quantize")
    parser.add_argument("output", type=Path, help="new .mlpackage to write")
    args = parser.parse_args()

    source = args.source.resolve()
    output = args.output.resolve()
    if not source.is_dir() or source.suffix != ".mlpackage":
        print(f"error: source is not an .mlpackage: {source}", file=sys.stderr)
        return 1
    if output == source or output.exists():
        print(f"error: output must be a new path (never overwrite {source})", file=sys.stderr)
        return 1

    try:
        import coremltools as ct
        from coremltools.optimize.coreml import (
            OpLinearQuantizerConfig,
            OptimizationConfig,
            linear_quantize_weights,
        )
    except ImportError as error:
        print(
            "error: install coremltools in a Mac venv first "
            f"(pip install coremltools): {error}",
            file=sys.stderr,
        )
        return 1

    before = package_size(source)
    model = ct.models.MLModel(str(source))
    config = OptimizationConfig(
        global_config=OpLinearQuantizerConfig(
            dtype="int8",
            granularity="per_channel",
            quantization_type="linear",
        )
    )
    quantized = linear_quantize_weights(model, config=config)
    quantized.save(str(output))
    after = package_size(output)

    print(f"source: {source} ({before / 1_000_000:.2f} MB)")
    print(f"output: {output} ({after / 1_000_000:.2f} MB)")
    print(
        "Next: run CleanupTaggerTests parity on a Mac before replacing the checked-in "
        "HexCleanupTagger.mlpackage."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
