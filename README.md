# brawsource (beta)

Dual VapourSynth / AviSynth+ source plugin for Blackmagic RAW (`.braw`),
written in Zig against the official Blackmagic RAW SDK (CPU + GPU decode).
Frame-exact random access, audio, frame properties from clip/frame metadata.

- **VapourSynth**: `braw.Source` + `braw.AudioSource` — Linux x64, Windows x64, macOS (x64/arm64)
- **AviSynth+**: `BRAWSource` (video + audio track) — Windows x64, AviSynth+ 3.7.1+ (interface V9)

![sample.braw decoded in VS View, frame properties from the clip metadata](https://raw.githubusercontent.com/theChaosCoder/vapoursynth-blackmagicraw-source/master/doc/brawsource.jpg)

## Install

VapourSynth users can install straight from PyPI — runtime included,
no DaVinci Resolve needed:

```sh
pip install vapoursynth-brawsource
```

Wheels need VapourSynth R74+. For R66-R73 use a release zip.

The wheels are baseline x86-64; for the faster `-v3` builds (AVX2/F16C)
or the AviSynth+ plugin, grab a release zip below.

System requirements: macOS 14+, the minimum of the bundled runtime. On Linux
the bundled runtime additionally needs the system `libGL.so.1` (Mesa) and
`libuuid.so.1` — present on practically every desktop distribution.

## Runtime

The plugin loads the Blackmagic RAW runtime at run time. **The release zips
are batteries-included**: they ship the runtime in a
**`blackmagic_win_deps`** / **`blackmagic_linux_deps`** /
**`blackmagic_mac_deps`** folder next to the plugin — extract into your
plugin directory and you're done. For custom setups the same folder
convention works with your own copy of the runtime; alternatively an
installed Blackmagic RAW 6.0+ / a matching DaVinci Resolve runtime is found automatically, or use
the `libpath` parameter / `BRAW_LIBRARY` env var.

x86_64 builds come in two flavors: the plain one runs on any CPU, the
**`-v3`** one (x86-64-v3: AVX2/F16C, Intel Haswell 2013+ / AMD Excavator+)
has noticeably faster pixel-copy loops — prefer it on any recent machine.

## Usage

```python
clip  = core.braw.Source(source="clip.braw")        # bit depth automatic
audio = core.braw.AudioSource(source="clip.braw")
```

```
BRAWSource("clip.braw", bitdepth=32)                 # AviSynth, audio attached
Prefetch(4)                                          # decodes 4 frames in parallel
```

Parameters (both frameworks):

| Parameter | Description |
|---|---|
| `bitdepth` | 8, 16 or 32 (32 = float). Unset = auto: 16-bit, or 32-bit float for Linear gamma. `fp=true` with 16 = half float (VapourSynth only) |
| `audio` | AviSynth only: attach audio track (default true) |
| `scale` | decode at 1/2/4/8 resolution. Clips without a 1/8 size (e.g. Cinema Camera 6K) return the 1/4 size for 8 |
| `pipeline` | VapourSynth only: decode on `cpu` (default), `cuda` (NVIDIA, Linux/Windows), `metal` (Apple GPU, macOS) or `opencl` (any OpenCL GPU — the option for AMD/Intel). On Apple Silicon `metal` decodes about 2x faster with a quarter of the CPU time per frame. On an RTX 3080 `cuda` is about 1.8x and `opencl` 1.6x faster at full resolution, 1.2x and 1.1x at half resolution. See [gpu-benchmark.md](https://github.com/theChaosCoder/vapoursynth-blackmagicraw-source/blob/master/doc/gpu-benchmark.md) |
| `kelvin, tint, exposure, iso` | processing overrides; invalid values error at open |
| `gamma, gamut, colorscience` | color science overrides (e.g. `gamma="Rec.709"`); invalid values error at open |
| `highlightrecovery, gamutcompression` | processing toggles |
| `allmetaprops` | expose the remaining metadata as `BRAW_<key>` frame props, except 3D LUT data |
| `threads` | CPU decode threads (`SetCPUThreads`); 0 = all hardware threads. Lower it to leave cores free for downstream filters — the BRAW decoder otherwise saturates every core |
| `libpath` | Blackmagic RAW library file or directory. A process uses only one; naming a different one later is an error |
| `lut` | apply the 3D LUT of the clip or sidecar (default true) |
| `repeatdropped` | for a frame the camera dropped, return the frame before it, with its metadata and `BRAWDroppedFrame=1`. Default false: such a frame is an error |

Defaults decode "as shot": camera metadata plus an auto-applied
`<clipname>.sidecar` next to the file (reported via the
`BRAWSidecarAttached` prop; parameters override both). A 3D LUT is applied
after `gamma`/`gamut`. Sidecar entries the SDK rejects are listed in the
`BRAWSidecarError` prop and, in VapourSynth, in the log.

Open clips with the same `pipeline` and `threads` share one decoder, so more
clips hardly need more memory.

Frame props: `_DurationNum/Den`, `_AbsoluteTime`, `_Matrix`, `_Range` (AviSynth: `_ColorRange`)
(+`_Transfer`/`_Primaries` for standard gamma/gamut without 3D LUT), plus
`BRAWTimecode`, `BRAWISO`, `BRAWWhiteBalanceKelvin/Tint`, `BRAWExposure`,
camera/clip info as `BRAW*`. These describe the recording and its sidecar, not
your parameters. Only `_Transfer`, `_Primaries` and the lens props below
follow the parameters. Inspect everything with
`braw-probe --libpath <runtime> --frame 0 --list-attrs --all-meta clip.braw`
(built by `zig build` into `zig-out/bin/`; not part of the release packages).

The SDK 6 lens-correction status is exposed by default in both frameworks:

| Frame prop | Meaning (`0` = disabled, `1` = enabled) |
|---|---|
| `BRAWLensShadingEnabled` | Lens shading / vignetting correction |
| `BRAWLensDistortionCorrectionEnabled` | Lens distortion correction |
| `BRAWLensChromaticAberrationCorrectionEnabled` | Chromatic aberration correction |

Sidecar settings and parameters are included. A prop is missing if the SDK
returns no value.

## Building

Zig 0.17.0. The BRAW SDK headers are vendored; the pinned VapourSynth and
AviSynth bindings are downloaded automatically on the first build.

```sh
zig build --release=fast   # plugins into zig-out/{vapoursynth,avisynth}, braw-probe into zig-out/bin
zig build                  # the same as a slow debug build
zig build test             # unit tests
zig build release          # all targets, ReleaseFast, into zig-out/release/
tools/extract-sdk.sh       # unpack SDK/runtime into third_party/ (dev/tests)
```

The SDK extractor expects the Blackmagic RAW 6.1 Mac, Linux and Windows
archives in `SDK-Sources/` and verifies them against `tools/sdk-manifest.sha256`.
Use `tools/extract-sdk.sh --force` to replace an extracted older SDK.

Integration tests (Linux, Python 3.12+, VapourSynth R81RC1). Put the sample
`Blackmagic_RAW_Note_Suwanchote_Wedding_Portrait.zip` into `Video_samples/`
first:

```sh
tools/extract-sdk.sh --samples
zig build --release=fast
uv venv --python 3.13 encode_test/.venv
uv pip install --python encode_test/.venv/bin/python -r requirements-dev.txt
tools/build-oracle.sh
BRAW_TEST_STRICT=1 encode_test/.venv/bin/python test/python/test_source.py
```

Strict integration tests require the SDK and Portrait sample plus CUDA
and OpenCL devices; missing fixtures or devices are reported as failures.

## License

Plugin code: see LICENSE. Vendored SDK headers (`vendor/`) are Copyright
Blackmagic Design, license in their file headers. The Blackmagic RAW
runtime ("API Libraries") is explicitly redistributable together with
software built on the SDK (Blackmagic RAW SDK Developer License §1.1(d)),
so plugin bundles may ship it in the `blackmagic_*_deps` folder. This
repository just doesn't vendor the binaries — `tools/extract-sdk.sh`
unpacks them locally, or take them from a Blackmagic RAW install.
