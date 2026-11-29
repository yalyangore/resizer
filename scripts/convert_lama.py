#!/usr/bin/env python3
"""Converts the big-lama TorchScript checkpoint (LaMa, Apache-2.0) to Core ML.

The resulting model takes
  image: float32 [1, 3, S, S], RGB values 0...255
  mask:  float32 [1, 1, S, S], 1 = area to synthesise, 0 = keep
and returns
  output: float32 [1, 3, S, S], RGB values 0...255

Usage:
  python scripts/convert_lama.py big-lama.pt build/LaMa.mlpackage [--size 512]

Weights: https://github.com/Sanster/models/releases/download/add_big_lama/big-lama.pt
(md5 e3aa4aaa15225a33ec84f9f4bc47e500). Needs: torch, coremltools, numpy.
"""
import argparse
import hashlib
import sys

import coremltools as ct
import numpy as np
import torch

EXPECTED_MD5 = "e3aa4aaa15225a33ec84f9f4bc47e500"


class LaMaWrapper(torch.nn.Module):
    def __init__(self, lama):
        super().__init__()
        self.lama = lama

    def forward(self, image, mask):
        image = image / 255.0
        mask = (mask > 0.5).float()
        image = image * (1 - mask)
        out = self.lama(image, mask)
        return torch.clamp(out * 255.0, 0, 255)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("checkpoint")
    ap.add_argument("output")
    ap.add_argument("--size", type=int, default=512)
    args = ap.parse_args()

    md5 = hashlib.md5(open(args.checkpoint, "rb").read()).hexdigest()
    if md5 != EXPECTED_MD5:
        raise SystemExit(f"unexpected checkpoint md5 {md5}")

    lama = torch.jit.load(args.checkpoint, map_location="cpu").eval()
    model = LaMaWrapper(lama).eval()
    s = args.size
    image = torch.rand(1, 3, s, s) * 255
    mask = torch.zeros(1, 1, s, s)
    mask[:, :, :, : s // 4] = 1
    with torch.no_grad():
        traced = torch.jit.trace(model, (image, mask), check_trace=False)
        ref = traced(image, mask).numpy()

    mlmodel = ct.convert(
        traced,
        inputs=[
            ct.TensorType(name="image", shape=(1, 3, s, s), dtype=np.float32),
            ct.TensorType(name="mask", shape=(1, 1, s, s), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS13,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.short_description = "LaMa image inpainting (big-lama, Apache-2.0)"
    mlmodel.author = "Suvorov et al., LaMa: Resolution-robust Large Mask Inpainting with Fourier Convolutions"
    mlmodel.license = "Apache-2.0"
    mlmodel.user_defined_metadata["size"] = str(s)
    mlmodel.save(args.output)
    print("saved", args.output)

    if sys.platform == "darwin":
        # Validate the converted model against PyTorch on a natural-ish input.
        y, x = np.mgrid[0:s, 0:s] / s
        img = np.stack([200 * y, 120 + 80 * x, 60 + 100 * x * y])[None].astype(np.float32)
        img += np.random.default_rng(0).normal(0, 10, img.shape).astype(np.float32)
        img = np.clip(img, 0, 255)
        msk = np.zeros((1, 1, s, s), np.float32)
        msk[..., :, : s // 4] = 1
        with torch.no_grad():
            want = traced(torch.from_numpy(img), torch.from_numpy(msk)).numpy()
        got = ct.models.MLModel(args.output).predict({"image": img, "mask": msk})["output"]
        diff = np.abs(got - want)[..., :, : s // 4]
        print(f"validation: mean abs diff {diff.mean():.3f}, max {diff.max():.3f}")
        if diff.mean() > 4:
            raise SystemExit("Core ML output differs too much from PyTorch")


if __name__ == "__main__":
    main()
