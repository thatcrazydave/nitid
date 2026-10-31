"""Converts the open Real-ESRGAN weights into Core ML models that run on the Neural Engine.

Run once per release with models/.venv (torch 2.7, coremltools 9):  models/.venv/bin/python models/convert.py [--tile 256]
Weights come from the official xinntao/Real-ESRGAN releases (BSD-3-Clause) and are checked against pinned hashes.
Output: models/compiled/<name>.mlmodelc, which scripts/build-app.sh copies into the app.
"""
import argparse
import hashlib
import pathlib
import shutil
import subprocess
import urllib.request

import coremltools as ct
import torch
import torch.nn.functional as F
from torch import nn

HERE = pathlib.Path(__file__).resolve().parent
RELEASES = "https://github.com/xinntao/Real-ESRGAN/releases/download"
MODELS = {
    "RealESRGAN_x4plus": (f"{RELEASES}/v0.1.0/RealESRGAN_x4plus.pth", "params_ema", lambda: RRDBNet(23)),
    "RealESRGAN_x4plus_anime_6B": (f"{RELEASES}/v0.2.2.4/RealESRGAN_x4plus_anime_6B.pth", "params_ema", lambda: RRDBNet(6)),
    "realesr-general-x4v3": (f"{RELEASES}/v0.2.5.0/realesr-general-x4v3.pth", "params", lambda: SRVGGNetCompact()),
}
SHA256 = {
    "RealESRGAN_x4plus": "4fa0d38905f75ac06eb49a7951b426670021be3018265fd191d2125df9d682f1",
    "RealESRGAN_x4plus_anime_6B": "f872d837d3c90ed2e05227bed711af5671a6fd1c9f7d7e91c911a61f155e99da",
    "realesr-general-x4v3": "8dc7edb9ac80ccdc30c3a5dca6616509367f05fbc184ad95b731f05bece96292",
}


class RDB(nn.Module):
    def __init__(self, nf=64, gc=32):
        super().__init__()
        self.conv1 = nn.Conv2d(nf, gc, 3, 1, 1)
        self.conv2 = nn.Conv2d(nf + gc, gc, 3, 1, 1)
        self.conv3 = nn.Conv2d(nf + 2 * gc, gc, 3, 1, 1)
        self.conv4 = nn.Conv2d(nf + 3 * gc, gc, 3, 1, 1)
        self.conv5 = nn.Conv2d(nf + 4 * gc, nf, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(0.2)

    def forward(self, x):
        x1 = self.lrelu(self.conv1(x))
        x2 = self.lrelu(self.conv2(torch.cat((x, x1), 1)))
        x3 = self.lrelu(self.conv3(torch.cat((x, x1, x2), 1)))
        x4 = self.lrelu(self.conv4(torch.cat((x, x1, x2, x3), 1)))
        return self.conv5(torch.cat((x, x1, x2, x3, x4), 1)) * 0.2 + x


class RRDB(nn.Module):
    def __init__(self):
        super().__init__()
        self.rdb1, self.rdb2, self.rdb3 = RDB(), RDB(), RDB()

    def forward(self, x):
        return self.rdb3(self.rdb2(self.rdb1(x))) * 0.2 + x


class RRDBNet(nn.Module):
    """ESRGAN's generator at 4x, laid out so the published state dicts load with strict key matching."""

    def __init__(self, blocks):
        super().__init__()
        self.conv_first = nn.Conv2d(3, 64, 3, 1, 1)
        self.body = nn.Sequential(*[RRDB() for _ in range(blocks)])
        self.conv_body = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_up1 = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_up2 = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_hr = nn.Conv2d(64, 64, 3, 1, 1)
        self.conv_last = nn.Conv2d(64, 3, 3, 1, 1)
        self.lrelu = nn.LeakyReLU(0.2)

    def forward(self, x):
        feat = self.conv_first(x)
        feat = feat + self.conv_body(self.body(feat))
        feat = self.lrelu(self.conv_up1(F.interpolate(feat, scale_factor=2, mode="nearest")))
        feat = self.lrelu(self.conv_up2(F.interpolate(feat, scale_factor=2, mode="nearest")))
        return self.conv_last(self.lrelu(self.conv_hr(feat)))


class SRVGGNetCompact(nn.Module):
    def __init__(self, feat=64, convs=32, scale=4):
        super().__init__()
        layers = [nn.Conv2d(3, feat, 3, 1, 1), nn.PReLU(feat)]
        for _ in range(convs):
            layers += [nn.Conv2d(feat, feat, 3, 1, 1), nn.PReLU(feat)]
        layers.append(nn.Conv2d(feat, 3 * scale * scale, 3, 1, 1))
        self.body = nn.ModuleList(layers)
        self.upsampler = nn.PixelShuffle(scale)
        self.scale = scale

    def forward(self, x):
        out = x
        for layer in self.body:
            out = layer(out)
        return self.upsampler(out) + F.interpolate(x, scale_factor=self.scale, mode="nearest")


class ToPixels(nn.Module):
    """Core ML image outputs are 0-255, the networks give 0-1."""

    def __init__(self, net):
        super().__init__()
        self.net = net

    def forward(self, x):
        return self.net(x).clamp(0, 1) * 255.0


def fetch(name, url):
    path = HERE / "weights" / f"{name}.pth"
    if not path.exists():
        path.parent.mkdir(exist_ok=True)
        print(f"downloading {url}")
        with urllib.request.urlopen(url) as r, open(path.with_suffix(".part"), "wb") as f:
            shutil.copyfileobj(r, f)
        path.with_suffix(".part").rename(path)
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if name in SHA256 and SHA256[name] != digest:
        raise SystemExit(f"{name}: hash {digest} doesn't match the pinned one; refusing to convert")
    print(f"{name}: sha256 {digest}")
    return path


def convert(name, tile):
    url, key, build = MODELS[name]
    net = build()
    # weights_only keeps the pickle from running code while loading.
    state = torch.load(fetch(name, url), map_location="cpu", weights_only=True)
    net.load_state_dict(state[key], strict=True)
    model = ToPixels(net).eval()
    example = torch.rand(1, 3, tile, tile)
    with torch.no_grad():
        traced = torch.jit.trace(model, example)
    mlmodel = ct.convert(
        traced,
        inputs=[ct.ImageType(name="input", shape=example.shape, scale=1 / 255.0, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.ImageType(name="output", color_layout=ct.colorlayout.RGB)],
        minimum_deployment_target=ct.target.macOS13,
        compute_precision=ct.precision.FLOAT16,
        convert_to="mlprogram",
    )
    mlmodel.short_description = f"{name}, 4x super resolution on {tile}x{tile} tiles"
    mlmodel.license = "BSD-3-Clause, Copyright (c) 2021 Xintao Wang"
    package = HERE / "build" / f"{name}.mlpackage"
    if package.exists():
        shutil.rmtree(package)
    package.parent.mkdir(exist_ok=True)
    mlmodel.save(str(package))
    compiled = HERE / "compiled"
    compiled.mkdir(exist_ok=True)
    if (compiled / f"{name}.mlmodelc").exists():
        shutil.rmtree(compiled / f"{name}.mlmodelc")
    subprocess.run(["xcrun", "coremlcompiler", "compile", str(package), str(compiled)], check=True, stdout=subprocess.DEVNULL)
    print(f"{name}: {compiled / (name + '.mlmodelc')}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--tile", type=int, default=256)
    parser.add_argument("names", nargs="*", default=list(MODELS))
    args = parser.parse_args()
    for n in args.names:
        convert(n, args.tile)
