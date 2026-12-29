#!/usr/bin/env python3
"""
Convert a UVR-MDX-NET ONNX model (e.g. UVR-MDX-NET-Inst_HQ_5.onnx) into an FP16
CoreML MLProgram (.mlpackage) suitable for Coda's real-time vocal separation on
Apple Neural Engine (.cpuAndNeuralEngine), verify numerical fidelity against
ONNXRuntime, emit manifest.json, and optionally package as .zip or .aar with SHA-256.

Dependencies (install once on your Mac):
    pip install torch onnx onnxruntime onnx2torch coremltools numpy

Example:
    python3 Scripts/convert_mdx_to_coreml.py \\
        --onnx UVR-MDX-NET-Inst_HQ_5.onnx \\
        --out UVRMDXNet.mlpackage \\
        --min-ios 16 \\
        --package zip
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Any, List, Tuple


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def inspect_onnx_io(onnx_model: Any) -> Tuple[str, List[int], str]:
    inp = onnx_model.graph.input[0]
    out = onnx_model.graph.output[0]
    shape: List[int] = []
    for d in inp.type.tensor_type.shape.dim:
        if d.dim_value > 0:
            shape.append(int(d.dim_value))
        else:
            shape.append(-1)
    return inp.name, shape, out.name


def package_zip(model_dir: Path, manifest_path: Path, zip_path: Path) -> None:
    if zip_path.exists():
        zip_path.unlink()
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
        zf.write(manifest_path, arcname="manifest.json")
        base_parent = model_dir.parent
        for root, _, files in os.walk(model_dir):
            for fname in sorted(files):
                fpath = Path(root) / fname
                rel = fpath.relative_to(base_parent)
                zf.write(fpath, arcname=str(rel))


def package_aar(model_dir: Path, manifest_path: Path, aar_path: Path) -> None:
    if aar_path.exists():
        aar_path.unlink()
    aa_bin = shutil.which("aa")
    if not aa_bin:
        raise RuntimeError("macOS `aa` (AppleArchive CLI) tool not found on PATH; use --package zip instead.")
    with tempfile.TemporaryDirectory(prefix="coda-aar-") as tmp:
        stage = Path(tmp)
        shutil.copy2(manifest_path, stage / "manifest.json")
        shutil.copytree(model_dir, stage / model_dir.name)
        subprocess.run(
            [aa_bin, "archive", "-d", str(stage), "-o", str(aar_path), "-a", "lzfse"],
            check=True,
        )


def main() -> int:
    parser = argparse.ArgumentParser(description="Convert UVR-MDX-NET ONNX model to CoreML (.mlpackage) for Coda.")
    parser.add_argument("--onnx", required=True, type=Path, help="Path to source UVR-MDX-NET .onnx model")
    parser.add_argument("--out", default=Path("UVRMDXNet.mlpackage"), type=Path, help="Output .mlpackage path")
    parser.add_argument("--min-ios", type=int, choices=[16, 17], default=16, help="Minimum iOS deployment target (default: 16)")
    parser.add_argument("--dim-f", type=int, default=None, help="Override dim_f if ONNX shape is dynamic")
    parser.add_argument("--dim-t", type=int, default=None, help="Override dim_t if ONNX shape is dynamic (default: 256)")
    parser.add_argument("--n-fft", type=int, default=None, help="STFT n_fft (default: 6144 for dim_f<=3072, else 2*dim_f)")
    parser.add_argument("--hop-length", type=int, default=1024, help="STFT hop length (default: 1024)")
    parser.add_argument("--sample-rate", type=int, default=44100, help="Model sample rate (default: 44100)")
    parser.add_argument("--compensate", type=float, default=1.035, help="Output gain compensation (default: 1.035)")
    parser.add_argument("--output-stem", choices=["instrumental", "vocals"], default=None, help="Model output stem type")
    parser.add_argument("--version", default="v1.0.0", help="Model version tag for Coda manifest.json")
    parser.add_argument("--name", default=None, help="Display name shown in Coda Labs settings")
    parser.add_argument("--package", choices=["zip", "aar", "none"], default="zip", help="Output package format (default: zip)")
    parser.add_argument("--skip-verify", action="store_true", help="Skip ONNXRuntime vs CoreML numerical check")
    args = parser.parse_args()

    try:
        import coremltools as ct
        import numpy as np
        import onnx
        import onnxruntime as ort
        import torch
        from onnx2torch import convert as onnx2torch_convert
    except ImportError as exc:
        print(f"Missing dependency: {exc}", file=sys.stderr)
        print("Install with: pip install torch onnx onnxruntime onnx2torch coremltools numpy", file=sys.stderr)
        return 1

    onnx_path: Path = args.onnx.expanduser().resolve()
    if not onnx_path.exists():
        print(f"ONNX model not found: {onnx_path}", file=sys.stderr)
        return 1

    print(f"[1/5] Loading ONNX model: {onnx_path.name}")
    onnx_model = onnx.load(str(onnx_path))
    onnx_in_name, raw_shape, onnx_out_name = inspect_onnx_io(onnx_model)
    print(f"      ONNX input='{onnx_in_name}' shape={raw_shape}, output='{onnx_out_name}'")

    if len(raw_shape) != 4:
        print(f"Expected 4D input [1, 4, dim_f, dim_t], got {raw_shape}", file=sys.stderr)
        return 1

    dim_f = args.dim_f if args.dim_f is not None else (raw_shape[2] if raw_shape[2] > 0 else 3072)
    dim_t = args.dim_t if args.dim_t is not None else (raw_shape[3] if raw_shape[3] > 0 else 256)
    fixed_shape = [1, 4, dim_f, dim_t]
    n_fft = args.n_fft if args.n_fft is not None else (dim_f * 2 if dim_f in (2048, 2560, 3072) else 6144)

    output_stem = args.output_stem
    if output_stem is None:
        lower = onnx_path.stem.lower()
        output_stem = "vocals" if ("voc_" in lower or ("vocal" in lower and "inst" not in lower)) else "instrumental"

    print(f"[2/5] Converting ONNX -> PyTorch via onnx2torch (fixed shape {fixed_shape})...")
    torch_model = onnx2torch_convert(onnx_model)
    torch_model.eval()

    rng = np.random.default_rng(42)
    sample_np = rng.standard_normal(fixed_shape).astype(np.float32) * 0.1
    sample_torch = torch.from_numpy(sample_np)

    with torch.no_grad():
        traced = torch.jit.trace(torch_model, sample_torch)

    deploy_target = ct.target.iOS17 if args.min_ios == 17 else ct.target.iOS16
    print(f"[3/5] Converting PyTorch -> CoreML MLProgram FP16 (min target: iOS {args.min_ios})...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="input", shape=fixed_shape, dtype=np.float32)],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=deploy_target,
    )

    out_path: Path = args.out.expanduser().resolve()
    if out_path.exists():
        shutil.rmtree(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(out_path))
    print(f"      Saved CoreML package: {out_path}")

    if not args.skip_verify:
        print("[4/5] Running numerical parity check (ONNXRuntime vs CoreML CPU+ANE)...")
        ort_sess = ort.InferenceSession(str(onnx_path), providers=["CPUExecutionProvider"])
        ort_out = ort_sess.run([onnx_out_name], {onnx_in_name: sample_np})[0].astype(np.float32)

        loaded = ct.models.MLModel(str(out_path), compute_units=ct.ComputeUnit.CPU_AND_NE)
        cm_pred = loaded.predict({"input": sample_np})
        cm_out = np.asarray(cm_pred["output"], dtype=np.float32)

        if not np.all(np.isfinite(cm_out)):
            print("ERROR: CoreML output contains NaN or Inf!", file=sys.stderr)
            return 2

        diff = ort_out - cm_out
        max_abs_diff = float(np.max(np.abs(diff)))
        signal_power = float(np.mean(ort_out ** 2))
        noise_power = float(np.mean(diff ** 2))
        snr_db = 10.0 * np.log10(max(signal_power, 1e-12) / max(noise_power, 1e-12))
        print(f"      Max Abs Diff: {max_abs_diff:.6f}")
        print(f"      SNR (FP16 vs FP32 ONNX): {snr_db:.2f} dB")
        if snr_db < 35.0:
            print("WARNING: SNR is below 35 dB; verify model precision or inspect layers.", file=sys.stderr)
    else:
        print("[4/5] Skipping numerical verification (--skip-verify).")

    display_name = args.name or onnx_path.stem
    manifest = {
        "version": args.version,
        "display_name": display_name,
        "input_name": "input",
        "output_name": "output",
        "sample_rate": args.sample_rate,
        "n_fft": n_fft,
        "hop_length": args.hop_length,
        "dim_f": dim_f,
        "dim_t": dim_t,
        "compensate": args.compensate,
        "output_stem": output_stem,
    }
    manifest_path = out_path.parent / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print("[5/5] Packaging & summary")
    package_path: Path | None = None
    package_sha: str | None = None
    if args.package == "zip":
        package_path = out_path.with_suffix(".zip")
        package_zip(out_path, manifest_path, package_path)
        package_sha = sha256_file(package_path)
    elif args.package == "aar":
        package_path = out_path.with_suffix(".aar")
        package_aar(out_path, manifest_path, package_path)
        package_sha = sha256_file(package_path)

    print("\n================ Coda Vocal Model Spec ================")
    print(json.dumps(manifest, indent=2, ensure_ascii=False))
    if package_path and package_sha:
        size_mb = package_path.stat().st_size / (1024 * 1024)
        print(f"Package : {package_path} ({size_mb:.2f} MB)")
        print(f"SHA-256 : {package_sha}")
    print("=======================================================\n")
    print("Import this package in Coda -> 设置 -> 实验性功能 -> 实时人声分离 -> 从本地导入模型")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
