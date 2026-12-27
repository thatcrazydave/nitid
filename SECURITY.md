# Security Policy

## Local-first design

Nitid processes all photos and videos locally on your Mac. It has no backend server, no analytics, and no telemetry. The only outbound network calls are:

1. **System model download** — triggered only when you explicitly click *Download* in the app or run `nitid-cli download image|video`, handled through Apple's `VTSuperResolutionScalerConfiguration.downloadConfigurationModel`.
2. **Optional build-time model conversion** — `models/convert.py` downloads pinned Real-ESRGAN weights from `xinntao/Real-ESRGAN` releases, verifies each file's SHA-256 hash before conversion, and loads checkpoints with `torch.load(..., weights_only=True)`.

When you choose **Keep, remove location** for photo metadata, Nitid uses an **allowlist** (`TIFF`, `Exif`, `ExifAux`, `PNG`, `JFIF`, and non-location `IPTC` fields) rather than a denylist, so GPS data, maker notes, Photoshop `8BIM` blocks, and IPTC Extension location structures are dropped by default.

## Reporting a vulnerability

Please do **not** open a public GitHub issue for security vulnerabilities (for example, metadata leaks in location-stripping mode, unsafe file handling, or model-conversion supply-chain issues).

Report them privately through GitHub Security Advisories on this repository (**Security → Advisories → Report a vulnerability**).

When reporting, include:

- The affected commit or version
- Your macOS version and chip (from `nitid-cli caps`)
- Minimal steps or a synthetic test file to reproduce the issue
- What you expected vs what happened

## Supported versions

Security fixes are applied on `main` (pre-1.0).
