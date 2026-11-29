#!/usr/bin/env python3
"""Converts Real-ESRGAN x4plus (BSD-3-Clause, xinntao/Real-ESRGAN) to Core ML.

The model upscales one fixed-size tile by 4x:
  input:  float32 [1, 3, T, T], RGB 0...255
  output: float32 [1, 3, 4T, 4T], RGB 0...255
The app runs it tile by tile with overlap.

Usage:
  python scripts/convert_esrgan.py RealESRGAN_x4plus.pth build/RealESRGAN.mlpackage [--tile 256]

Weights: https://github.com/xinntao/Real-ESRGAN/releases/download/v0.1.0/RealESRGAN_x4plus.pth
"""
import argparse
import hashlib
import sys

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

EXPECTED_SHA256_PREFIX = "4fa0d38905f75ac06eb49a7951b426670021be3018265fd191d2125df9d682f1"[:16]


class ResidualDenseBlock(nn.Module):
    def __init__(self, nf=64, gc=32):
        super().__init__()
        self.conv1 = nn.Conv2d(nf, gc, 3, 1, 1)
        self.conv2 = nn.Conv2d(nf + gc, gc, 3, 1, 1)
        self.conv3 = nn.Conv2d(nf + 2 * gc, gc, 3, 1, 1)
        self.conv4 = nn.Conv2d(nf + 3 * gc, gc, 3, 1, 1)
        self.conv5 = nn.Conv2d(nf + 4 * gc, nf, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(negative_slope=0.2, inplace=True)

    def forward(self, x):
        x1 = self.lrelu(self.conv1(x))
        x2 = self.lrelu(self.conv2(torch.cat((x, x1), 1)))
        x3 = self.lrelu(self.conv3(torch.cat((x, x1, x2), 1)))
        x4 = self.lrelu(self.conv4(torch.cat((x, x1, x2, x3), 1)))
        x5 = self.conv5(torch.cat((x, x1, x2, x3, x4), 1))
        return x5 * 0.2 + x


class RRDB(nn.Module):
    def __init__(self, nf, gc=32):
        super().__init__()
        self.rdb1 = ResidualDenseBlock(nf, gc)
        self.rdb2 = ResidualDenseBlock(nf, gc)
        self.rdb3 = ResidualDenseBlock(nf, gc)

    def forward(self, x):
        out = self.rdb3(self.rdb2(self.rdb1(x)))
        return out * 0.2 + x


class RRDBNet(nn.Module):
    def __init__(self, num_in_ch=3, num_out_ch=3, num_feat=64, num_block=23, num_grow_ch=32):
        super().__init__()
        self.conv_first = nn.Conv2d(num_in_ch, num_feat, 3, 1, 1)
        self.body = nn.Sequential(*[RRDB(num_feat, num_grow_ch) for _ in range(num_block)])
        self.conv_body = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_up1 = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_up2 = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_hr = nn.Conv2d(num_feat, num_feat, 3, 1, 1)
        self.conv_last = nn.Conv2d(num_feat, num_out_ch, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(negative_slope=0.2, inplace=True)

    def forward(self, x):
        feat = self.conv_first(x)
        feat = feat + self.conv_body(self.body(feat))
        feat = self.lrelu(self.conv_up1(F.interpolate(feat, scale_factor=2, mode="nearest")))
        feat = self.lrelu(self.conv_up2(F.interpolate(feat, scale_factor=2, mode="nearest")))
        return self.conv_last(self.lrelu(self.conv_hr(feat)))


class Wrapper(nn.Module):
    def __init__(self, net):
        super().__init__()
        self.net = net

    def forward(self, image):
        out = self.net(image / 255.0)
        return torch.clamp(out * 255.0, 0, 255)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("weights")
    ap.add_argument("output")
    ap.add_argument("--tile", type=int, default=256)
    args = ap.parse_args()

    raw = open(args.weights, "rb").read()
    digest = hashlib.sha256(raw).hexdigest()
    print("weights sha256", digest)

    state = torch.load(args.weights, map_location="cpu", weights_only=True)
    if "params_ema" in state:
        state = state["params_ema"]
    elif "params" in state:
        state = state["params"]
    net = RRDBNet()
    net.load_state_dict(state, strict=True)
    model = Wrapper(net).eval()

    t = args.tile
    example = torch.rand(1, 3, t, t) * 255
    with torch.no_grad():
        traced = torch.jit.trace(model, example)

    mlmodel = ct.convert(
        traced,
        inputs=[ct.TensorType(name="image", shape=(1, 3, t, t), dtype=np.float32)],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS13,
        compute_precision=ct.precision.FLOAT16,
    )
    mlmodel.short_description = "Real-ESRGAN x4plus super-resolution (BSD-3-Clause)"
    mlmodel.license = "BSD-3-Clause"
    mlmodel.user_defined_metadata["tile"] = str(t)
    mlmodel.user_defined_metadata["scale"] = "4"
    mlmodel.save(args.output)
    print("saved", args.output)

    if sys.platform == "darwin":
        y, x = np.mgrid[0:t, 0:t] / t
        img = np.stack([200 * y, 120 + 80 * np.sin(20 * x), 60 + 100 * x * y])[None].astype(np.float32)
        with torch.no_grad():
            want = traced(torch.from_numpy(img)).numpy()
        got = ct.models.MLModel(args.output).predict({"image": img})["output"]
        diff = np.abs(got - want)
        print(f"validation: mean abs diff {diff.mean():.3f}, max {diff.max():.3f}")
        if diff.mean() > 3:
            raise SystemExit("Core ML output differs too much from PyTorch")


if __name__ == "__main__":
    main()
