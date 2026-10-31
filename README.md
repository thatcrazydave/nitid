# Nitid

A Mac app that upscales and cleans up photos and videos on the Mac's own chip: the models run on the
Neural Engine, video is decoded and encoded on the media engine, and nothing is uploaded. Every dropdown
is filled from what the Mac reports at run time, so each chip offers exactly what it can do.

## Engines

| Engine | Runs on | Scales | Needs | 4096×2160 photo → 4× on an M4 |
| --- | --- | --- | --- | --- |
| Apple Super Resolution | Neural Engine | 4× (more by chaining) | macOS 26, one-time model download | 16 s |
| Apple Fast Super Resolution | Neural Engine | 1.5×, 2×, 4× | macOS 26 | 5 s |
| Real-ESRGAN Photo / Illustration / Fast | Neural Engine (or GPU, CPU) | 4× | bundled, macOS 13+ | 34 s / — / 6 s |
| Lanczos | GPU | any | — | 1 s |

Other scales are reached by running the model, then finishing with Lanczos (3× = 4× model, then 0.75×).
Videos keep their sound, rotation and colour tags; Apple's video model takes frames up to 1920×1080
(portrait clips are turned for it and back). Clean-up (noise, sharpen) runs on the GPU.

**Power** picks how hard it pushes: *Cool and quiet* rests as soon as macOS reports the Mac is warm,
*Balanced* when hot, *Fastest* only when very hot. Low Power Mode always means Cool.

## Build

```bash
python3.13 -m venv models/.venv && models/.venv/bin/pip install "torch==2.7.0" coremltools numpy
models/.venv/bin/python models/convert.py      # downloads the pinned Real-ESRGAN weights, writes models/compiled
scripts/build-app.sh                            # build/Nitid.app, ad-hoc signed
NITID_MODELS=$PWD/models/compiled swift test    # model tests skip on Macs without the engine
```

Release signing and notarisation are not done here: set `SIGN_IDENTITY` for a real certificate.

## Command line

The app ships `nitid-cli` inside `Nitid.app/Contents/MacOS`:

```bash
nitid-cli caps                                   # what this Mac offers
nitid-cli download image                         # Apple's photo model (video: download video)
nitid-cli --engine appleSR --scale 4 --format heic --out ~/Desktop photo.jpg
nitid-cli --engine appleFast --scale 2 --codec hevc10 --fit 3840 clip.mov
```

## Layout

- `Sources/NitidCore`: capabilities, engines, tiling, the photo and video pipelines.
- `Sources/NitidUI`: the window and its model. `Sources/NitidApp`: the app entry.
- `models/convert.py`: Real-ESRGAN weights to Core ML. Licence in `NOTICE`.
