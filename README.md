<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Nitid app icon">
</p>

<h1 align="center">Nitid</h1>

<p align="center">
  Native macOS app &amp; CLI that upscale and clean up photos and videos locally on your Mac's <strong>Neural Engine</strong>, <strong>GPU</strong>, and <strong>Media Engine</strong>.
</p>

<p align="center">
  <a href="https://github.com/thatcrazydave/nitid/actions/workflows/ci.yml"><img src="https://github.com/thatcrazydave/nitid/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B-000000?logo=apple" alt="macOS 13+">
  <img src="https://img.shields.io/badge/chip-Apple%20Silicon-0A84FF" alt="Apple Silicon">
  <img src="https://img.shields.io/badge/Swift-5.10%2B-F05138?logo=swift&logoColor=white" alt="Swift 5.10+">
  <img src="https://img.shields.io/badge/license-MIT-green.svg" alt="License: MIT">
</p>

No cloud, no account, no uploads. Everything runs directly on Apple silicon hardware:

- **Neural Engine** runs the super-resolution models (Apple's VideoToolbox scalers on macOS 26+, and bundled Real-ESRGAN Core ML models on macOS 13+).
- **GPU** handles noise reduction, sharpening, and Lanczos resampling.
- **Media Engine** handles hardware HEIC/JPEG image encoding and video decode/encode.
- **Runtime capability detection**: every dropdown is populated from what your Mac actually supports when the app launches, so you only see engines, scale factors, and hardware video codecs your chip can run.

## Engines & Measured Speed

Measured on an **Apple M4 (16 GB)** upscaling a **4096×2160 photo → 16384×8640 (4×, 141 MP)**:

| Engine | Runs on | Native scales | Requirements | 4K → 16K on M4 |
| --- | --- | --- | --- | --- |
| **Apple Super Resolution** | Neural Engine | 4× *(chaining for more)* | macOS 26+, one-time model download | **16 s** |
| **Apple Fast Super Resolution** | Neural Engine | 1.5×, 2×, 4× | macOS 26+ | **5 s** |
| **Real-ESRGAN Photo** (`x4plus`) | Neural Engine *(or GPU / CPU)* | 4× | macOS 13+, converted Core ML model | **34 s** |
| **Real-ESRGAN Illustration** (`anime_6B`) | Neural Engine *(or GPU / CPU)* | 4× | macOS 13+, converted Core ML model | — |
| **Real-ESRGAN Fast** (`general-x4v3`) | Neural Engine *(or GPU / CPU)* | 4× | macOS 13+, converted Core ML model | **6 s** |
| **Lanczos** | GPU | any | macOS 13+ | **1 s** |
| **None** | — | 1× | macOS 13+ | convert / clean up only |

Notes from M4 measurements:

- CPU stayed around **7–9% busy** on Apple's engines, with near-instant hardware HEIC/JPEG saves.
- Neural Engine was roughly **2× faster than GPU** on the Real-ESRGAN Core ML models, and 256-px tiles outperformed 512-px tiles.
- Apple's photo model uses ~3 GB RAM on 1920-px tiles and ~1 GB on 512-px tiles, so **8 GB Macs automatically select 512-px tiles**.
- Video on M4: Apple Fast ran **2× at 34 fps** and **4× at 14 fps** (540p input); Apple's video model ran ~0.4 s/frame at 540p and ~1.8 s/frame at 1080p.
- Neural Engine execution is inferred from Core ML / ANE-compiler activity and low CPU usage (not measured directly with `powermetrics`).

## Features

- **Any image size via seamless tiling**: splits large images into overlapping, aligned tiles and feathers them back together in a memory-mapped canvas (spilling to a temporary file automatically when larger than 25% of RAM).
- **Flexible scale targets (1.5×–16×)**: runs one or more native model passes, then finishes fractional remainders with Lanczos (e.g., `3× = 4× model → 0.75× Lanczos`).
- **Photo pipeline**: preserves EXIF orientation, Display P3 / colour profiles, transparency, and 16-bit PNG/TIFF; supports `jpg`, `jpeg`, `heic`, `heif`, `png`, `tif`, `tiff`, `webp`, `bmp`, `gif`, `avif`, and common RAW formats (`dng`, `cr2`, `cr3`, `nef`, `arw`, `raf`, `orf`, `rw2`).
- **Privacy-first metadata modes**: choose *Keep all*, *Keep, remove location*, or *Remove all*. Location removal uses an **allowlist** (`TIFF`, `Exif`, `ExifAux`, `PNG`, `JFIF`, and non-location `IPTC` tags), so GPS tags, maker notes, Photoshop `8BIM` blocks, and IPTC Extension location structures are dropped by default.
- **Video pipeline**: hardware decode/encode (`mov`, `mp4`, `m4v`), dynamically listed hardware codecs (HEVC 8/10-bit, H.264, ProRes), automatic 10-bit HEVC upgrade for HDR sources, audio copied untouched, rotation preserved, and automatic portrait rotation for Apple's video model (which expects landscape frames up to 1920×1080).
- **Power & thermal awareness**: *Cool and quiet*, *Balanced*, and *Fastest* modes rest between tiles/frames based on `ProcessInfo.thermalState`. Low Power Mode always forces *Cool and quiet*.
- **Clean-up controls**: GPU-accelerated noise reduction and sharpening (`Off` / `Light` / `Medium` / `Strong`).
- **Batch queue & before/after viewer**: drag and drop files or folders, preview planned output sizes and format limits before running, monitor time remaining, inspect finished photos with a split/zoom viewer, and cancel cleanly with no partial output files left behind.

## Requirements

- **macOS 13+** on **Apple silicon** (`arm64`)
  - **macOS 26+** is required for *Apple Super Resolution* and *Apple Fast Super Resolution* (via `VideoToolbox`'s `VTFrameProcessor`).
  - *Real-ESRGAN* models and *Lanczos* work on **macOS 13+**.
- **Swift 5.10+** (Xcode Command Line Tools or Xcode) to build from source.
- **Python 3.13+** with `torch==2.7.0`, `coremltools`, and `numpy` — only needed if you want to convert and bundle the optional Real-ESRGAN Core ML models.

## Build & Run from Source

### 1. Build and test the Swift package

```bash
git clone https://github.com/thatcrazydave/nitid.git
cd nitid
swift build
swift test
```

### 2. Optional: convert the Real-ESRGAN Core ML models

`models/convert.py` downloads the official `xinntao/Real-ESRGAN` weights (BSD-3-Clause), verifies pinned **SHA-256 hashes**, loads them with `weights_only=True`, and compiles `.mlmodelc` bundles into `models/compiled/`:

```bash
python3.13 -m venv models/.venv
models/.venv/bin/pip install "torch==2.7.0" coremltools numpy
models/.venv/bin/python models/convert.py
```

Pass `--tile 256` (default) or specific model names (`RealESRGAN_x4plus`, `RealESRGAN_x4plus_anime_6B`, `realesr-general-x4v3`) to convert a subset.

To run the Core ML model tests:

```bash
NITID_MODELS="$PWD/models/compiled" swift test
```

### 3. Build the `.app` bundle

```bash
scripts/build-app.sh
```

This outputs an Apple silicon `build/Nitid.app` containing both `Nitid` and `nitid-cli`, the compiled Core ML models, `NOTICE`, and a generated app icon.

By default the bundle is **ad-hoc signed** with the hardened runtime. To sign with your own certificate:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" scripts/build-app.sh
```

Release notarization is not automated yet.

## Command Line (`nitid-cli`)

`nitid-cli` ships inside `Nitid.app/Contents/MacOS/nitid-cli` and can also be run directly via `swift run nitid-cli`.

```bash
# Inspect chip, Neural Engine cores, engines, and hardware video encoders
nitid-cli caps

# Download Apple's system super-resolution model (macOS 26+)
nitid-cli download image
nitid-cli download video

# Upscale a photo to HEIC without location metadata
nitid-cli --engine appleSR --scale 4 --format heic --metadata noLocation --out ~/Desktop photo.jpg

# Upscale a video to 4K 10-bit HEVC with Apple Fast
nitid-cli --engine appleFast --scale 2 --codec hevc10 --fit 3840 clip.mov
```

### Options

| Flag | Values |
| --- | --- |
| `--engine` | `appleSR`, `appleFast`, `esrganPhoto`, `esrganArt`, `esrganFast`, `lanczos`, `none` |
| `--scale` | number (e.g. `1.5`, `2`, `3`, `4`, `6`, `8`, `16`) |
| `--compute` | `neuralEngine`, `gpu`, `cpu`, `all` *(Real-ESRGAN only)* |
| `--denoise` | `0`–`3` (`Off`, `Light`, `Medium`, `Strong`) |
| `--sharpen` | `0`–`3` (`Off`, `Light`, `Medium`, `Strong`) |
| `--format` | `same`, `heic`, `jpeg`, `png`, `tiff` |
| `--quality` | `0`–`1` *(lossy photo formats)* |
| `--sixteen` | keep 16 bits per channel on PNG / TIFF output |
| `--metadata` | `keep`, `noLocation`, `strip` |
| `--power` | `cool`, `balanced`, `fast` |
| `--codec` | `hevc`, `hevc10`, `h264`, `prores422`, `prores422HQ`, `prores422LT`, `prores4444` |
| `--fit` | `0` (full scale), `7680` (8K), `3840` (4K), `2560` (1440p), `1920` (1080p) |
| `--video-quality` | `0`–`1` *(non-ProRes codecs)* |
| `--out` | output directory *(defaults to next to each input file)* |

## Project Layout

```text
Sources/
  NitidCore/     Capabilities, VideoToolbox & Core ML engines, tiler, photo/video jobs, settings
  NitidUI/       SwiftUI window, queue model, inspector, before/after compare viewer
  NitidApp/      macOS app entry point and Dock drop handling
  NitidCLI/      nitid-cli command-line interface
Tests/
  NitidCoreTests/  Planning, tiling, metadata, photo, and video pipeline tests
  NitidUITests/    End-to-end queue and offscreen view rendering tests
models/
  convert.py     Pinned Real-ESRGAN weights → Core ML (.mlmodelc)
scripts/
  build-app.sh   Builds and signs build/Nitid.app
  make-icon.swift  Generates AppIcon.iconset procedurally
```

## Privacy & Security

- Zero uploads, accounts, analytics, or telemetry.
- Output files write to a hidden temporary file and are atomically renamed on success, never overwriting existing files.
- See [SECURITY.md](SECURITY.md) for details and how to report vulnerabilities privately.

## Known Limits

- **Apple video model cap**: accepts frames up to `1920×1080` (portrait clips are rotated internally and turned back). Use `appleFast` or `esrgan*` for larger sources.
- **Image ceiling**: capped at 1 gigapixel (`maxPixels = 1_000_000_000`) and format dimensions (`65,500` JPEG, `32,768` HEIC).
- **Distribution**: `build-app.sh` produces an ad-hoc signed bundle by default; Apple Developer signing and notarization are up to the builder.
- **Output video encoding**: Apple's video model frames are processed sequentially with encoding (pipelining could improve throughput).

## Contributing

Contributions are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).

## License & Acknowledgements

- **Nitid** source code is licensed under the [MIT License](LICENSE).
- Bundled/converted **Real-ESRGAN** models (`RealESRGAN_x4plus`, `RealESRGAN_x4plus_anime_6B`, `realesr-general-x4v3`) come from [xinntao/Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN) under the **BSD 3-Clause License** — see [NOTICE](NOTICE).
