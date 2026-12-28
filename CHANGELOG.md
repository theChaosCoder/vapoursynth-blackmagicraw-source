# Changelog

## Unreleased

### Added
- Frame props with the lens correction status of the clip:
  `BRAWLensShadingEnabled`, `BRAWLensDistortionCorrectionEnabled` and
  `BRAWLensChromaticAberrationCorrectionEnabled`.

### Changed
- Update Blackmagic RAW SDK headers and bundled runtimes from 6.0 to 6.1,
  which adds support for clips from the Sony FX6 and Panasonic SHX1. An
  installed 6.0 runtime still works.
- macOS release zips now require 14.0, the minimum of the 6.1 runtime. The
  wheels already did.
- Update `vapoursynth-zig` to 5.0.0 (`2320cc0`). The plugin still requests
  API 4.1, so VapourSynth R66 remains the minimum.
- Use upstream `avisynth-zig` 0.2.0 (`bd44182`) instead of the vendored,
  patched copy. AviSynth+ headers follow its pin (`cfdaf8e`).

### Fixed
- Memory leaks with every decoded frame: about 0.9 KB on Linux and 7 KB on
  Windows. On Windows, opening a clip with an embedded 3D LUT also leaked the
  LUT (about 440 KB).
- Windows: `BRAWSidecarAttached` was always 0 in release builds. The SDK
  writes booleans as 4 bytes there, the plugin reserved 1, so the call also
  overwrote neighbouring stack memory.
- AviSynth+ 3.7.1 (interface V9) is now the documented and checked minimum
  instead of 3.6. Release 0.5.0 already did not load in 3.6 and 3.7.0, whose
  C API crashes when a plugin writes frame properties.
- AviSynth+ 3.7.4 and 3.7.5 could, in rare cases, run a function of another
  C plugin instead of `BRAWSource`.
- "failed to open" errors of the VapourSynth plugin are no longer replaced
  by the unformatted message template when paths are very long.

## 0.5.0 — 2026-10-04

### Changed
- Require Zig 0.17.0 and update `vapoursynth-zig` to revision `b87ff61`.
  Native Linux builds explicitly select the ABI when pinning glibc,
  as required by Zig 0.17's versioned target triples.
- Vendor current `avisynth-zig` (`ec20bfa`) with its C import migrated to
  Zig 0.17's build-time `translate-c`. Update AviSynth+ headers to
  `3866da1`; the dynamic loader remains at the current 1.4.0 release.
- Update the Python build backend to Hatchling 1.32.4 or newer.
- Update Blackmagic RAW SDK headers and bundled runtimes from 5.1 to 6.0,
  including the changed codec/device/clip vtables and audio callback slot.
  Older runtimes are rejected before incompatible methods are called.
- macOS release zips now require 13.4; wheels use `macosx_14_0` because
  pip cannot represent a 13.4 minimum. Linux remains glibc 2.17+.
- Pin the development environment to VapourSynth 81rc1, NumPy 2.5.3,
  BestSource 22, FFMS2 5.2.1 and Hatchling 1.32.4.
- The AviSynth plugin now uses the `avisynth-zig` binding by dnjulek
  (which loads the C API at runtime via the Asd-g AviSynth+ dynamic
  loader) instead of the hand-rolled `avisynth_c.h` binding. The vendored
  AviSynth headers (`vendor/avisynth_sdk/`), the C loader shim and the
  by-value `AVS_Value` trampoline are gone; `exports.def` too (x64
  exports are undecorated). Behavior is unchanged: Windows x64,
  AviSynth+ 3.6+ (interface V8, now checked explicitly at plugin init).

### Fixed
- Report version 0.5.0 in VapourSynth plugin metadata; the previous
  hard-coded version still reported 0.3.1.

## 0.4.0 — 2026-07-16

### Added
- **OpenCL GPU pipeline**: `pipeline="opencl"` decodes on any OpenCL GPU —
  the option for AMD/Intel, where neither CUDA nor Metal applies
  (~1.6× CPU at 4.6K on an RTX 3080; on NVIDIA prefer `cuda`).
- License notices: `THIRD_PARTY_NOTICES.md` plus full license texts
  (LGPL-2.1 for the compiled-in vapoursynth-zig binding, Apache-2.0 for
  the bundled libc++, the SDK's own license documents) now ship in all
  release zips and wheels.

### Fixed
- **CUDA survives close + reopen in one process** (editor preview
  reload): page-locking VS frame planes left orphaned mappings and the
  next open failed with `CUDA_ERROR_ALREADY_MAPPED`. Pinning is now
  opt-in (`BRAW_CUDA_PIN=1`, ~25% faster readback, single-open use only).
- macOS wheels are tagged `macosx_12_0` and built with a matching
  minimum OS — the 0.3.x wheels claimed macOS 11 but contained
  binaries dyld refused to load below 13.
- Rare SDK error paths could hang a frame request forever; they now fail
  with a clear message. AviSynth hosts older than 3.6 (interface V8) get
  an error message instead of a crash at plugin load.
- Invalid parameters (`kelvin`/`iso` = 0, non-finite `exposure`,
  negative `threads`) are rejected at open instead of failing at the
  first frame.

### Changed
- Wheels are byte-reproducible, release binaries are stripped, the SDK
  archives are SHA-256-verified at extraction, and `zig build release`
  runs the unit tests first.
