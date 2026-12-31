# Changelog

## 0.6.0 — 2026-12-31

### Added
- `repeatdropped=True` returns the frame before one the camera dropped and marks
  it with `BRAWDroppedFrame=1`. By default such a frame is still an error.
- `lut=False` decodes without the clip's 3D LUT.
- Frame props `BRAWLensShadingEnabled`, `BRAWLensDistortionCorrectionEnabled`
  and `BRAWLensChromaticAberrationCorrectionEnabled`.
- Frame prop `BRAWSidecarError` and a VapourSynth warning for broken sidecars.

### Changed
- Update the Blackmagic RAW SDK and bundled runtimes to 6.1. This adds clips
  from the Sony FX6 and Panasonic SHX1. A 6.0 runtime still works.
- Release zips for macOS require 14.0.
- Wheels require VapourSynth R74+ and Python 3.12+. Release zips work from R66.
- AviSynth+ 3.7.1 is the minimum. 0.5.0 already failed to load in older versions.
- Open clips share one decoder. Scripts with many clips need far less RAM and
  GPU memory. Interleaved full-size clips are about 15 % slower with `cuda`.
- GPU decoding needs less memory with many threads.
- AviSynth+: `Prefetch` decodes frames in parallel, about 40 % faster at full size.
- A `libpath` that differs from the library already in use is an error. It was
  ignored.
- Half float on the CPU is about twice as fast in Linux and Windows builds
  without `-v3`.
- `allmetaprops` leaves out the 3D LUT data. It took megabytes per frame.
- Update `vapoursynth-zig` to 5.0.0 and `avisynth-zig` to 0.2.0.

### Removed
- `BRAW_CUDA_PIN`. It could return wrong pictures.

### Fixed
- No `_Transfer`/`_Primaries` while a 3D LUT is applied. They were wrong.
- Closing a clip could hang after a failed GPU decode.
- Skip unusable or outdated Blackmagic RAW libraries and report the reason.
- Memory leaks per frame and per opened clip.
- `kelvin`, `tint`, `exposure` and `iso` values a clip does not support fail at
  open. The error names the valid ones.
- Report "out of memory" instead of "decode failed" when the SDK runs out.
- VapourSynth R74+ no longer tries to load the runtime from the release zips as
  plugins.
- "Failed to open" errors keep the reason when paths are long.
- `libpath` accepts a plain file name and, on macOS, the framework itself.
- Windows: `BRAWSidecarAttached` was always 0.
- Windows: find the runtime of Blackmagic RAW Player, Speed Test and SDK.
- Windows: load GPU driver libraries only from the system folder.
- Windows: `BRAW_LIBRARY` accepts non-ASCII paths.
- AviSynth+: accept umlauts in paths of ANSI scripts.
- AviSynth+: an empty string counts as not given, like in VapourSynth.
- AviSynth+ 3.7.4/3.7.5: calls could reach another C plugin.
- Add missing license notices for Zig, musl and mingw-w64.
- The wheel metadata names all licenses. Image and link in the README work on PyPI.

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
