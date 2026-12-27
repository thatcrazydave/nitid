# Contributing to Nitid

Thanks for considering a contribution to Nitid. Because Nitid talks directly to Apple silicon hardware APIs (VideoToolbox frame processors, Core ML, Neural Engine, and hardware video encoders), clear hardware context helps a lot in issues and pull requests.

## Prerequisites

- macOS 13+ on Apple silicon (macOS 26+ for Apple Super Resolution and Apple Fast Super Resolution)
- Swift 5.10+ / Xcode Command Line Tools
- Python 3.13+ (only if you are touching `models/convert.py` or building the Real-ESRGAN Core ML models)

## Local development

```bash
git clone https://github.com/thatcrazydave/nitid.git
cd nitid
swift build
swift test
```

If you have converted the optional Real-ESRGAN Core ML models into `models/compiled`, run the model tests as well:

```bash
NITID_MODELS="$PWD/models/compiled" swift test
```

To inspect what your Mac exposes at runtime:

```bash
swift run nitid-cli caps
```

To build the `.app` bundle (requires `models/compiled`):

```bash
scripts/build-app.sh
```

## Pull request guidelines

- Keep changes focused and match the existing Swift style in each file.
- Include or update tests in `Tests/NitidCoreTests` or `Tests/NitidUITests` for behavioural changes, with expected values derived independently of the implementation under test.
- Never commit downloaded model weights (`.pth`), compiled `.mlmodelc` bundles, personal photos/videos, signing certificates, or secrets.
- If a change affects hardware-dependent behaviour (macOS 13–15 vs macOS 26+, 8 GB vs 16 GB+ Macs, or portrait vs landscape video), note what you tested and what could not be tested on your machine.
- Keep comments short and explain *why*, not *what*.

## Licensing

By submitting a pull request, you agree that your contribution will be licensed under the repository's [MIT License](LICENSE). Third-party Real-ESRGAN model conversions remain under the BSD 3-Clause License documented in [NOTICE](NOTICE).
