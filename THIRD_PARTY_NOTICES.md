# Third-party notices

The brawsource plugin (MIT, see `LICENSE`) is distributed together with, or
built from, the following third-party components.

## Blackmagic RAW SDK runtime libraries

The release packages and wheels bundle the Blackmagic RAW API libraries
(`libBlackmagicRawAPI`, the `libDecoder*` GPU decoders and the
`libInstructionSetServices*` CPU kernels), version 6.0,
Copyright Blackmagic Design Pty. Ltd.
They are redistributed under the Blackmagic RAW SDK Developer License,
clause 1.1(d) (<https://www.blackmagicdesign.com/developer>). The SDK's own
license and third-party attribution documents are included alongside the
bundled libraries as `License.rtf` and `Third Party Licenses.rtf`.

## libc++ / libc++abi (compiled into the AviSynth plugin)

The AviSynth plugin DLL statically links Zig's bundled LLVM libc++ for
the C++ API loader below, licensed under the Apache License v2.0 with
LLVM Exceptions. Full text:
`THIRD_PARTY_LICENSES/libcxx.LICENSE`. Source:
<https://github.com/llvm/llvm-project>. The BRAW 6.0 Linux API libraries
no longer require separate bundled libc++/libc++abi shared libraries.

## vapoursynth-zig (compiled into the VapourSynth plugin)

The VapourSynth plugin statically compiles the `vapoursynth-zig` binding by
dnjulek, licensed under the GNU Lesser General Public License v2.1. Full
text: `THIRD_PARTY_LICENSES/vapoursynth-zig.LICENSE`.

- Source: <https://github.com/dnjulek/vapoursynth-zig>
- Exact revision: pinned in `build.zig.zon`
  (commit `b87ff61ce680fa5a4cf7d44a9cb4b605c5037432`)

The complete source of this plugin (including the build system needed to
relink it against a modified version of the library, per LGPL-2.1 §6) is
available at the project repository named in `README.md`.

## avisynth-zig (compiled into the AviSynth plugin)

The AviSynth plugin statically compiles the `avisynth-zig` binding by
dnjulek, licensed under the MIT License. Full text:
`THIRD_PARTY_LICENSES/avisynth-zig.LICENSE`.

- Source: <https://github.com/dnjulek/avisynth-zig>
- Upstream revision: `ec20bfa018468db46ec8acf9aef2947a1fa91bc2`.
  Vendored in `vendor/avisynth-zig/` with a Zig 0.17 C-translation patch
  and updated AviSynth+ headers; see its `README.md` for the local changes.

## avisynthplus-c-api-dynamic-loader (compiled into the AviSynth plugin)

avisynth-zig compiles in the AviSynth+ C API dynamic loader by Asd-g,
licensed under the Mozilla Public License 2.0. Full text:
`THIRD_PARTY_LICENSES/avisynthplus-c-api-dynamic-loader.LICENSE`. The
MPL-covered source files are used unmodified and are available at the
repository below (satisfying MPL-2.0 §3.2).

- Source: <https://github.com/Asd-g/avisynthplus-c-api-dynamic-loader>
- Exact revision: pinned in avisynth-zig's `build.zig.zon`
  (commit `7fe41b35c0c397592936f51f421904f340d85566`)

## AviSynth+ C interface headers (compile time only)

The AviSynth plugin is compiled against the AviSynth+ `avisynth_c.h`
headers (fetched as a pinned dependency of avisynth-zig, AviSynthPlus
commit `3866da1223f03922ef4a2f560462e41354829ba6`), GPL-2.0 with the
AviSynth linking exception: distributing plugins that merely link against
AviSynth through these headers is permitted without placing the plugin
under the GPL, see the header preamble and
<https://avisynthplus.readthedocs.io/en/latest/avisynthdoc/license.html>.
No AviSynth code is bundled in the release packages.

## VapourSynth (dynamic interface)

The VapourSynth plugin talks to a host-provided VapourSynth core at
runtime; no VapourSynth code is bundled.
