# Third-party notices

The brawsource plugin (MIT, see `LICENSE`) is distributed together with, or
built from, the following third-party components.

## Blackmagic RAW SDK runtime libraries

The release packages and wheels bundle the Blackmagic RAW API libraries
(`libBlackmagicRawAPI`, the `libDecoder*` GPU decoders and the
`libInstructionSetServices*` CPU kernels), version 6.1,
Copyright Blackmagic Design Pty. Ltd.
They are redistributed under the Blackmagic RAW SDK Developer License,
clause 1.1(d) (<https://www.blackmagicdesign.com/developer>). The SDK's own
license and third-party attribution documents are included alongside the
bundled libraries as `License.rtf` and `Third Party Licenses.rtf`.

## Zig standard library and compiler-rt (compiled into all plugins)

MIT License, Copyright (c) Zig contributors. Full text:
`THIRD_PARTY_LICENSES/zig.LICENSE`. Source: <https://codeberg.org/ziglang/zig>.

Parts of compiler-rt are ported from musl (MIT License). Full text:
`THIRD_PARTY_LICENSES/musl.COPYRIGHT`. Source: <https://musl.libc.org>.

## mingw-w64 runtime (compiled into the Windows plugins)

Zope Public License 2.1 and others. Full text:
`THIRD_PARTY_LICENSES/mingw-w64.COPYING`. Source: <https://www.mingw-w64.org>.

## libc++ / libc++abi / libunwind (compiled into the AviSynth plugin)

Apache License v2.0 with LLVM Exceptions. Full text:
`THIRD_PARTY_LICENSES/libcxx.LICENSE`. Source:
<https://github.com/llvm/llvm-project>.

## vapoursynth-zig (compiled into the VapourSynth plugin)

The VapourSynth plugin statically compiles the `vapoursynth-zig` binding by
dnjulek, licensed under the GNU Lesser General Public License v2.1. Full
text: `THIRD_PARTY_LICENSES/vapoursynth-zig.LICENSE`.

- Source: <https://github.com/dnjulek/vapoursynth-zig>
- Exact revision: pinned in `build.zig.zon`
  (commit `2320cc01b6e20df4cc060ec136ee2d357e2be414`)

The complete source of this plugin (including the build system needed to
relink it against a modified version of the library, per LGPL-2.1 §6) is
available at the project repository named in `README.md`.

## avisynth-zig (compiled into the AviSynth plugin)

The AviSynth plugin statically compiles the `avisynth-zig` binding by
dnjulek, licensed under the MIT License. Full text:
`THIRD_PARTY_LICENSES/avisynth-zig.LICENSE`.

- Source: <https://github.com/dnjulek/avisynth-zig>
- Exact revision: pinned in `build.zig.zon`
  (commit `bd441827460e5589fe05540320ef3b022186ee4b`)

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
commit `cfdaf8eb8a0a05b14edf7e73736df382bb876592`), GPL-2.0 with the
AviSynth linking exception: distributing plugins that merely link against
AviSynth through these headers is permitted without placing the plugin
under the GPL, see the header preamble and
<https://avisynthplus.readthedocs.io/en/latest/avisynthdoc/license.html>.
No AviSynth code is bundled in the release packages.

## VapourSynth (dynamic interface)

The VapourSynth plugin talks to a host-provided VapourSynth core at
runtime; no VapourSynth code is bundled.
