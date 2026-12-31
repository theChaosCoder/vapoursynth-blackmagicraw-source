#!/usr/bin/env python3
"""Integration tests for braw.Source against real .braw material.

Run inside the encode_test venv:
    encode_test/.venv/bin/python test/python/test_source.py

Material comes from third_party/ (tools/extract-sdk.sh --samples); tests
that need missing material are skipped.
"""

import ctypes
import hashlib
import os
import random
import re
import statistics
import struct
import subprocess
import sys
import tempfile
from fractions import Fraction
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent.parent
PLUGIN = REPO / "zig-out/vapoursynth/libbrawsource.so"
LIBPATH = REPO / "third_party/braw/runtime/linux-x86_64"
SDK_SAMPLE = REPO / "third_party/braw/sdk/Media/sample.braw"
PORTRAIT = (
    REPO
    / "third_party/samples/Blackmagic_RAW_Note_Suwanchote_Wedding_Portrait/A054_08251201_C159.braw"
)

import numpy as np
import vapoursynth as vs

core = vs.core

passed = 0
skipped = 0


def check(cond, msg):
    global passed
    if not cond:
        raise AssertionError(msg)
    passed += 1


def frame_digest(frame):
    h = hashlib.sha256()
    for p in range(frame.format.num_planes):
        h.update(bytes(frame[p]))
    return h.hexdigest()


def open_clip(path, **kw):
    return core.braw.Source(source=str(path), libpath=str(LIBPATH), **kw)


def uncached(clip):
    """Every request must reach the decoder, not the cache."""
    clip.std.SetVideoCache(mode=0)
    return clip


def run_snippet(code, **kw):
    """Run code in a new process. The library stays loaded in this one."""
    env = {k: v for k, v in os.environ.items() if k != "BRAW_LIBRARY"}
    env.update(kw.pop("env", {}))
    head = f"import vapoursynth as vs\nvs.core.std.LoadPlugin(path={str(PLUGIN)!r})\nsample = {str(SDK_SAMPLE)!r}\n"
    return subprocess.run([sys.executable, "-c", head + code], capture_output=True, text=True, env=env, **kw)


def test_version():
    zon = (REPO / "build.zig.zon").read_text()
    major, minor = re.search(r'\.version = "(\d+)\.(\d+)\.', zon).groups()
    check(core.braw.version == (int(major), int(minor)), f"plugin version {core.braw.version}")


def test_sdk_sample():
    clip = open_clip(SDK_SAMPLE)
    check(clip.width == 4608 and clip.height == 2592, f"dims {clip.width}x{clip.height}")
    check(clip.num_frames == 1, f"num_frames {clip.num_frames}")
    check(clip.fps == Fraction(24, 1), f"fps {clip.fps}")
    check(clip.format.id == vs.RGB48, f"format {clip.format}")

    f = clip.get_frame(0)
    p = f.props
    check(p["_DurationNum"] == 1 and p["_DurationDen"] == 24, "duration props")
    check(p["_Matrix"] == 0, "_Matrix")
    check(p["_Range"] == 1, "_Range full")
    check(p["BRAWISO"] == 800, f"BRAWISO {p.get('BRAWISO')}")
    check(p["BRAWTimecode"] == b"22:23:40:20" or p["BRAWTimecode"] == "22:23:40:20",
          f"timecode {p.get('BRAWTimecode')}")
    check(p["BRAWWhiteBalanceKelvin"] == 6870, "kelvin prop")
    check(p["BRAWSidecarAttached"] == 1, "sidecar attached prop")
    check(p["BRAWCameraType"] in (b"Blackmagic URSA Mini Pro 4.6K", "Blackmagic URSA Mini Pro 4.6K"),
          "camera type prop")
    check(abs(p["BRAWExposure"] - (-1.995)) < 1e-3, "exposure prop")
    # image content sanity: not all-black, not all-white
    data = bytes(f[0])
    check(any(b != 0 for b in data[:65536]), "R plane has content")


def test_portrait_ntsc_and_random_access():
    clip = open_clip(PORTRAIT)
    check(clip.fps == Fraction(24000, 1001), f"NTSC fps {clip.fps}")
    check(clip.num_frames == 99, f"num_frames {clip.num_frames}")

    # determinism: same frame decoded twice is identical
    uncached(clip)
    d1 = frame_digest(clip.get_frame(42))
    d2 = frame_digest(clip.get_frame(42))
    check(d1 == d2, "determinism frame 42")

    # random access == sequential: shuffled requests yield the same content
    indices = [0, 7, 42, 63, 98]
    sequential = {n: frame_digest(clip.get_frame(n)) for n in indices}
    shuffled = indices[:]
    random.seed(1234)
    random.shuffle(shuffled)
    # fresh instance to defeat any caching
    clip2 = open_clip(PORTRAIT)
    for n in shuffled:
        check(frame_digest(clip2.get_frame(n)) == sequential[n], f"random access frame {n}")

    # timecode advances monotonically
    tc0 = clip.get_frame(0).props["BRAWTimecode"]
    tc1 = clip.get_frame(24).props["BRAWTimecode"]
    check(tc0 != tc1, "timecode advances")


def test_lens_correction_props():
    """The older SDK sample has all lens corrections disabled.

    Check both default attributes and the attributes cloned for overrides,
    independent of allmetaprops. An enabled-correction fixture is still needed.
    """
    names = (
        "BRAWLensShadingEnabled",
        "BRAWLensDistortionCorrectionEnabled",
        "BRAWLensChromaticAberrationCorrectionEnabled",
    )
    raw_name = "BRAW_lens_shading_distances_in_millimetres"
    for all_meta in (False, True):
        for overrides in ({}, {"gamma": "Rec.709"}):
            frame = open_clip(SDK_SAMPLE, scale=8, allmetaprops=all_meta,
                              **overrides).get_frame(0)
            for name in names:
                value = frame.props.get(name)
                check(type(value) is int and value == 0,
                      f"{name}={value!r}, allmetaprops={all_meta}, {overrides}")
            check((raw_name in frame.props) == all_meta,
                  f"raw lens data is opt-in: allmetaprops={all_meta}")


def test_formats():
    # bitdepth selects the output depth (each variant must also decode)
    clip8 = open_clip(SDK_SAMPLE, bitdepth=8)
    check(clip8.format.id == vs.RGB24, "bitdepth=8 -> RGB24")
    clip8.get_frame(0)

    check(open_clip(SDK_SAMPLE, bitdepth=16).format.id == vs.RGB48, "bitdepth=16 -> RGB48")

    clipf = open_clip(SDK_SAMPLE, bitdepth=32)
    check(clipf.format.id == vs.RGBS, "bitdepth=32 -> RGBS")
    clipf.get_frame(0)

    cliph = open_clip(SDK_SAMPLE, bitdepth=16, fp=True)
    check(cliph.format.id == vs.RGBH, "bitdepth=16 fp -> RGBH")
    # numpy rounds half to even, like the plugin
    half, single = cliph.get_frame(0), clipf.get_frame(0)
    for p in range(3):
        check(np.array_equal(np.asarray(half[p]), np.asarray(single[p]).astype(np.float16)),
              f"half float matches rounded float, plane {p}")

    # automatic: 16-bit int normally, 32-bit float for Linear gamma
    check(open_clip(SDK_SAMPLE).format.id == vs.RGB48, "auto -> RGB48")
    check(open_clip(SDK_SAMPLE, gamma="Linear").format.id == vs.RGBS,
          "auto + Linear gamma -> RGBS")

    # invalid combinations are rejected
    for kw in (dict(bitdepth=8, fp=True), dict(bitdepth=12), dict(fp=True)):
        try:
            open_clip(SDK_SAMPLE, **kw)
            raise AssertionError(f"expected error for {kw}")
        except vs.Error:
            global passed
            passed += 1

def test_scale():
    clip = open_clip(SDK_SAMPLE, scale=2)
    check(clip.width == 4608 // 2 and clip.height == 2592 // 2,
          f"half scale dims {clip.width}x{clip.height}")
    clip.get_frame(0)
    clip4 = open_clip(SDK_SAMPLE, scale=4)
    check(clip4.width == 4608 // 4, "quarter scale width")
    clip4.get_frame(0)


def test_oracle_byte_exact():
    """Byte-compare plugin output against an independent SDK decode."""
    oracle = REPO / "test/oracle/bin/dump_frame"
    env = dict(os.environ, BRAW_LIBRARY=str(LIBPATH))

    def dump(fmt):
        f = tempfile.NamedTemporaryFile(suffix=".raw", delete=False)
        f.close()
        subprocess.run(
            [str(oracle), str(SDK_SAMPLE), "0", fmt, f.name],
            check=True, env=env,
        )
        data = Path(f.name).read_bytes()
        os.unlink(f.name)
        return data

    # u16: SDK planar buffer == plugin planes concatenated
    ref = dump("u16")
    f = open_clip(SDK_SAMPLE, bitdepth=16).get_frame(0)
    got = b"".join(bytes(f[p]) for p in range(3))
    check(got == ref, "u16 planar byte-exact vs oracle")

    # f32: same, planar float
    ref = dump("f32")
    f = open_clip(SDK_SAMPLE, bitdepth=32).get_frame(0)
    got = b"".join(bytes(f[p]) for p in range(3))
    check(got == ref, "f32 planar byte-exact vs oracle")

    # u8: SDK interleaved RGBA -> per-channel stride slicing
    ref = dump("u8")
    f = open_clip(SDK_SAMPLE, bitdepth=8).get_frame(0)
    for p in range(3):
        check(bytes(f[p]) == ref[p::4], f"u8 deinterleave plane {p} byte-exact")
    check(set(ref[3::4]) == {255}, "SDK alpha channel is constant opaque")


def test_audio():
    clip = core.braw.AudioSource(source=str(SDK_SAMPLE), libpath=str(LIBPATH))
    check(clip.sample_rate == 48000, f"sample rate {clip.sample_rate}")
    check(clip.bits_per_sample == 24, f"bits {clip.bits_per_sample}")
    check(clip.num_channels == 2, f"channels {clip.num_channels}")
    check(clip.num_samples == 2000, f"samples {clip.num_samples}")

    # oracle: full packed PCM dumped independently via the SDK
    oracle = REPO / "test/oracle/bin/dump_frame"
    env = dict(os.environ, BRAW_LIBRARY=str(LIBPATH))
    tmp = tempfile.NamedTemporaryFile(suffix=".raw", delete=False)
    tmp.close()
    subprocess.run([str(oracle), str(SDK_SAMPLE), "audio", tmp.name], check=True, env=env)
    ref = Path(tmp.name).read_bytes()
    os.unlink(tmp.name)
    check(len(ref) == 2000 * 2 * 3, f"oracle pcm size {len(ref)}")

    # reconstruct packed interleaved 24-bit from the VS planes
    # (VS stores 24-bit MSB-aligned in i32, little-endian: bytes 1..3)
    got = bytearray()
    n_frames = clip.num_frames
    for fi in range(n_frames):
        f = clip.get_frame(fi)
        planes = [bytes(f[c]) for c in range(2)]
        nsamp = len(planes[0]) // 4
        for s in range(nsamp):
            for c in range(2):
                got += planes[c][s * 4 + 1 : s * 4 + 4]
    check(bytes(got) == ref, "24-bit PCM byte-exact vs oracle")

    # portrait clip: EOF/last-frame length
    if PORTRAIT.exists():
        a2 = core.braw.AudioSource(source=str(PORTRAIT), libpath=str(LIBPATH))
        check(a2.num_samples == 198198, f"portrait samples {a2.num_samples}")
        last = a2.get_frame(a2.num_frames - 1)
        expect_last = a2.num_samples - (a2.num_frames - 1) * 3072
        check(len(bytes(last[0])) == expect_last * 4, "last audio frame length")


def test_processing_overrides():
    base = frame_digest(open_clip(SDK_SAMPLE).get_frame(0))

    # each override must change the image AND stay deterministic
    for kw in (dict(kelvin=3200), dict(exposure=1.5), dict(iso=1600),
               dict(gamma="Blackmagic Design Film"), dict(gamut="Rec.709")):
        c1 = open_clip(SDK_SAMPLE, **kw)
        d1 = frame_digest(c1.get_frame(0))
        d2 = frame_digest(open_clip(SDK_SAMPLE, **kw).get_frame(0))
        check(d1 != base, f"override changes output: {kw}")
        check(d1 == d2, f"override deterministic: {kw}")

    # tint alone
    ct = open_clip(SDK_SAMPLE, tint=-20)
    check(frame_digest(ct.get_frame(0)) != base, "tint changes output")

    # invalid gamma must be rejected at open time
    try:
        open_clip(SDK_SAMPLE, gamma="Definitely Not A Gamma")
        raise AssertionError("expected error for invalid gamma")
    except vs.Error as e:
        check("gamma" in str(e), "invalid gamma error names the parameter")

    # values outside the clip's limits too, naming the valid ones
    for kw, valid in ((dict(iso=801), "'iso' must be one of 200, 250,"),
                      (dict(kelvin=1999), "'kelvin' must be between 2000 and 50000"),
                      (dict(tint=151), "'tint' must be between -150 and 150"),
                      (dict(exposure=6.0), "'exposure' must be between -5 and 5"),
                      (dict(exposure=1e300), "'exposure' must be between -5 and 5")):
        try:
            open_clip(SDK_SAMPLE, **kw)
            raise AssertionError(f"expected error for {kw}")
        except vs.Error as e:
            check(valid in str(e), f"{kw}: {e}")
    open_clip(SDK_SAMPLE, kelvin=2000, tint=150, exposure=5.0, iso=200).get_frame(0)

    # CICP tagging: standard spaces get _Transfer/_Primaries, native BM none
    p709 = open_clip(SDK_SAMPLE, gamma="Rec.709", gamut="Rec.709", lut=False).get_frame(0).props
    check(p709["_Transfer"] == 1 and p709["_Primaries"] == 1, "709 decode tagged 1/1")
    pnat = open_clip(SDK_SAMPLE).get_frame(0).props
    check("_Transfer" not in pnat and "_Primaries" not in pnat,
          "native BM spaces stay untagged")


def test_lut():
    """sample.braw embeds a 3D LUT: applied by default, off with lut=False."""
    kw = dict(gamma="Linear", gamut="Rec.709", scale=4)
    default = open_clip(SDK_SAMPLE, **kw).get_frame(0)
    on = open_clip(SDK_SAMPLE, lut=True, **kw).get_frame(0)
    off = open_clip(SDK_SAMPLE, lut=False, **kw).get_frame(0)
    check(frame_digest(on) == frame_digest(default), "lut=True is the default")
    check(frame_digest(off) != frame_digest(default), "lut=False changes output")
    # the LUT clamps to its output range, linear light without it does not
    peak = [max(max(row) for row in memoryview(f[0]).tolist()) for f in (default, off)]
    check(peak[0] <= 1 < peak[1], f"peak with/without LUT: {peak}")
    # behind the LUT the color space is unknown
    check("_Transfer" not in default.props and "_Primaries" not in default.props,
          "no color tags with LUT")
    check(off.props["_Transfer"] == 8 and off.props["_Primaries"] == 1,
          "linear/709 tagged without LUT")
    # allmetaprops names the LUT but leaves out its data
    props = open_clip(SDK_SAMPLE, scale=8, allmetaprops=True).get_frame(0).props
    check("BRAW_post_3dlut_embedded_name" in props and "BRAW_post_3dlut_embedded_data" not in props,
          "no LUT data in the props")
    for value in (True, False):
        props = open_clip(SDK_SAMPLE, lut=value).get_frame(0).props
        check("_Transfer" not in props, f"native spaces stay untagged, lut={value}")


def test_sidecar_errors():
    """Problems in the sidecar are reported in a frame prop and in the log."""
    many = ",\n".join(f'"key{i}": 1' for i in range(30))
    cases = {
        "good": ('{\n"viewing_gamma": "Rec.709"\n}', 1, None),
        "comma": ('{\n"viewing_gamma": "Rec.709"\n"iso": 400\n}', 0,
                  "comma.sidecar:3: error: PARSE FAILURE"),
        "value": ('{\n"viewing_gamma": "Nöpe"\n}', 1, "value.sidecar:2: ignored: Nöpe"),
        "many": (f"{{\n{many}\n}}", 1, "many.sidecar:11: ignored: key9\n20 more ignored"),
        "both": (f'{{\n{many}\n"iso": 400\n}}', 0, "both.sidecar:32: error: PARSE FAILURE\n20 more ignored"),
    }
    log = []
    handler = core.add_log_handler(lambda level, msg: log.append((level, msg)))
    with tempfile.TemporaryDirectory() as tmp:
        for name, (text, attached, message) in cases.items():
            clip = Path(tmp, f"{name}.braw")
            clip.symlink_to(SDK_SAMPLE.resolve())
            clip.with_suffix(".sidecar").write_text(text, encoding="utf-8")
            log.clear()
            props = open_clip(clip, scale=8).get_frame(0).props
            check(props["BRAWSidecarAttached"] == attached, f"sidecar {name}: attached")
            got = props.get("BRAWSidecarError")
            if message is None:
                check(got is None and not log, f"sidecar {name}: {got} {log}")
            else:
                check(got.endswith(message), f"sidecar {name}: {got}")
                check([m.endswith(got) and lv == vs.MESSAGE_TYPE_WARNING for lv, m in log] == [True],
                      f"sidecar {name}: log {log}")
    core.remove_log_handler(handler)


def shared_codec_check(pipeline):
    """Open clips share one decoder. Closing one must not disturb the others."""
    def threads():
        tasks = Path("/proc/self/task")
        return len(list(tasks.iterdir())) if tasks.exists() else 0

    variants = [dict(scale=2), dict(scale=8), dict(scale=8, gamma="Linear"), dict(scale=8, exposure=1.0)]
    expected = [frame_digest(open_clip(SDK_SAMPLE, pipeline=pipeline, **v).get_frame(0)) for v in variants]
    check(len(set(expected)) == len(variants), f"{pipeline}: variants differ")

    clips = [open_clip(SDK_SAMPLE, pipeline=pipeline, scale=8)]
    clips[0].get_frame(0).close()
    before = threads()
    clips += [open_clip(SDK_SAMPLE, pipeline=pipeline, **v) for v in variants * 5]
    check(threads() - before < 5, f"{pipeline}: {threads() - before} new threads for {len(clips) - 1} clips")
    pending = [clip.get_frame_async(0) for clip in clips[1:]]
    del clips
    for i, frame in enumerate(pending):
        check(frame_digest(frame.result()) == expected[i % len(variants)], f"{pipeline}: shared decoder, clip {i}")


def test_shared_codec():
    shared_codec_check("cpu")


def test_unusable_library():
    """A library that cannot be used must not block a later, good one."""
    with tempfile.TemporaryDirectory() as tmp:
        broken = Path(tmp, "libBlackmagicRawAPI.so")
        broken.write_text("not a library")
        # loads, but is not the Blackmagic RAW API
        foreign = Path(tmp, "foreign.so")
        foreign.write_bytes(PLUGIN.read_bytes())
        # plugin folder with a useless library before the good one
        plugin = Path(tmp, "plugins", PLUGIN.name)
        (plugin.parent / "blackmagic_linux_deps").mkdir(parents=True)
        plugin.write_bytes(PLUGIN.read_bytes())
        (plugin.parent / "blackmagic_linux_deps/libBlackmagicRawAPI.so").write_bytes(PLUGIN.read_bytes())
        (plugin.parent / "BlackmagicRawAPI").symlink_to(LIBPATH.resolve(), target_is_directory=True)
        search = (
            "import vapoursynth as vs\n"
            f"vs.core.std.LoadPlugin(path={str(plugin)!r})\n"
            f"vs.core.braw.Source(source={str(SDK_SAMPLE)!r}).get_frame(0)\n"
            "print('recovered')\n"
        )
        snippet = (
            "import vapoursynth as vs\n"
            f"vs.core.std.LoadPlugin(path={str(PLUGIN)!r})\n"
            f"for bad, why in (({tmp!r}, 'cannot be loaded'), ({str(foreign)!r}, 'not a usable')):\n"
            "    try:\n"
            f"        vs.core.braw.Source(source={str(SDK_SAMPLE)!r}, libpath=bad)\n"
            "    except vs.Error as e:\n"
            "        assert why in str(e), e\n"
            "    else:\n"
            "        raise AssertionError(bad)\n"
            f"vs.core.braw.Source(source={str(SDK_SAMPLE)!r}, libpath={str(LIBPATH)!r}).get_frame(0)\n"
            "print('recovered')\n"
        )
        env = {k: v for k, v in os.environ.items() if k != "BRAW_LIBRARY"}
        runs = [subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, env=env)
                for code in (snippet, search)]
    for name, res in zip(("libpath", "search"), runs):
        check(res.returncode == 0 and "recovered" in res.stdout,
              f"unusable library, {name} (stderr: {res.stderr.strip()[-600:]})")


def test_library_paths():
    """All spellings of the library work. A process keeps to one library."""
    good = LIBPATH.resolve()
    with tempfile.TemporaryDirectory() as tmp:
        link = Path(tmp, "link")
        link.symlink_to(good, target_is_directory=True)
        copy = Path(tmp, "copy")
        copy.mkdir()
        (copy / "libBlackmagicRawAPI.so").write_bytes((good / "libBlackmagicRawAPI.so").read_bytes())
        bare = run_snippet("vs.core.braw.Source(sample, libpath='libBlackmagicRawAPI.so').get_frame(0)", cwd=good)
        env = run_snippet("vs.core.braw.Source(sample).get_frame(0)", cwd=good.parent, env={"BRAW_LIBRARY": good.name})
        same = run_snippet(
            "import os\n"
            "vs.core.braw.Source(sample, libpath='.')\n"
            "os.chdir('/')\n"
            f"for path in {str(good)!r}, {str(good / 'libBlackmagicRawAPI.so')!r}, {str(link)!r}, '':\n"
            "    vs.core.braw.Source(sample, libpath=path)\n"
            f"for path in {str(copy)!r}, '/nonexistent':\n"
            "    for source in vs.core.braw.Source, vs.core.braw.AudioSource:\n"
            "        try:\n"
            "            source(sample, libpath=path)\n"
            "        except vs.Error as e:\n"
            f"            assert 'OtherLibraryLoaded' in str(e) and {str(good)!r} in str(e), e\n"
            "        else:\n"
            "            raise AssertionError(path)\n", cwd=good)
        # the library in use stays valid if its folder moves or a link changes
        moved = run_snippet(
            "import os\n"
            f"os.chdir({tmp!r})\n"
            "vs.core.braw.Source(sample, libpath='link')\n"
            "os.remove('link'); os.symlink('copy', 'link')\n"
            f"for path in 'link', {str(good)!r}:\n"
            "    vs.core.braw.Source(sample, libpath=path)\n"
            "try:\n"
            "    vs.core.braw.Source(sample, libpath='copy')\n"
            "except vs.Error:\n"
            "    os.remove('link')\n"
            "else:\n"
            "    raise AssertionError('copy')\n"
            "for path in 'link', 'link/libBlackmagicRawAPI.so', '':\n"
            "    vs.core.braw.Source(sample, libpath=path).get_frame(0)\n")
    for name, res in (("bare name", bare), ("BRAW_LIBRARY", env), ("one per process", same), ("moved", moved)):
        check(res.returncode == 0, f"library paths, {name}: {res.stderr.strip()[-600:]}")


def test_plugin_dir_deps_discovery():
    """Without libpath, the runtime is found in <plugindir>/blackmagic_linux_deps.

    Runs in a fresh subprocess: the loader caches the library process-wide,
    so discovery can't be exercised after other tests loaded it explicitly.
    """
    deps_link = PLUGIN.parent / "blackmagic_linux_deps"
    if not deps_link.exists():
        deps_link.symlink_to(LIBPATH.resolve(), target_is_directory=True)

    snippet = (
        "import vapoursynth as vs\n"
        f"vs.core.std.LoadPlugin(path={str(PLUGIN)!r})\n"
        f"c = vs.core.braw.Source(source={str(SDK_SAMPLE)!r})\n"  # no libpath!
        "c.get_frame(0)\n"
        "print('deps-dir discovery OK')\n"
    )
    env = {k: v for k, v in os.environ.items() if k != "BRAW_LIBRARY"}
    res = subprocess.run(
        [sys.executable, "-c", snippet],
        capture_output=True, text=True, env=env,
    )
    check(res.returncode == 0 and "deps-dir discovery OK" in res.stdout,
          f"plugin-dir deps discovery (stderr: {res.stderr.strip()[:300]})")


def gpu_pipeline_check(pipeline):
    """GPU decode must produce a visually identical image to the CPU path.

    GPU and CPU rounding differ slightly (like Windows vs Linux), so this
    asserts a small bound, not byte-equality. Skipped when no such device.
    """
    import array

    global skipped
    try:
        gpu = open_clip(PORTRAIT, pipeline=pipeline)
        gf = gpu.get_frame(0)
    except vs.Error as e:
        # only clear device absence is skippable; any other GPU error
        # (decode failure, readback failure) must fail the suite
        msg = str(e).lower()
        if any(s in msg for s in ("unavailable", "not available", "could not be loaded")):
            print(f"  SKIP: no {pipeline} device")
            skipped += 1
            return
        raise

    cf = open_clip(PORTRAIT, pipeline="cpu").get_frame(0)
    check(gpu.format.id == vs.RGB48, f"{pipeline} -> RGB48")
    maxdiff = 0
    for p in range(3):
        a = array.array("H"); a.frombytes(bytes(cf[p]))
        b = array.array("H"); b.frombytes(bytes(gf[p]))
        for i in range(0, len(a), 101):  # sample every 101st for speed
            d = abs(a[i] - b[i])
            if d > maxdiff:
                maxdiff = d
    # GPU vs CPU color science: well under 1% of the 16-bit range
    check(maxdiff < 655, f"{pipeline} vs cpu max diff {maxdiff} < 655 (1%)")
    # they never round exactly alike, so equal pixels mean a CPU decode
    check(maxdiff > 0, f"{pipeline} decodes on the GPU")
    # determinism on the GPU path too
    uncached(gpu)
    check(frame_digest(gpu.get_frame(0)) == frame_digest(gpu.get_frame(0)),
          f"{pipeline} determinism")
    shared_codec_check(pipeline)


def test_cuda_pipeline():
    gpu_pipeline_check("cuda")


def test_opencl_pipeline():
    gpu_pipeline_check("opencl")


def with_dropped_frames(source, target, runs):
    """Copy a clip with new timing: (frame count, duration of each in frames).

    The frames after one with a longer duration count as dropped.
    """
    data = bytearray(source.read_bytes())
    table = struct.pack(">II", 0, len(runs)) + b"".join(struct.pack(">II", n, d * 1001) for n, d in runs)
    # the video track is the first one, and moov ends the file
    parents, pos, end = [], 0, len(data)
    for name in b"moov", b"trak", b"mdia", b"minf", b"stbl", b"stts":
        while data[pos + 4:pos + 8] != name:
            pos += int.from_bytes(data[pos:pos + 4], "big")
        end = pos + int.from_bytes(data[pos:pos + 4], "big")
        parents.append(pos)
        pos += 8
    grow = len(table) - (end - pos)
    data[pos:end] = table
    for parent in parents:
        size = int.from_bytes(data[parent:parent + 4], "big") + grow
        data[parent:parent + 4] = size.to_bytes(4, "big")
    target.write_bytes(data)


def test_dropped_frames():
    """A dropped frame is an error, or the frame before it with repeatdropped.

    A damaged frame is always an error.
    """
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp, "dropped.braw")
        # frames 6, 10 and 11 are missing
        with_dropped_frames(PORTRAIT, path, [(5, 1), (1, 2), (2, 1), (1, 3), (90, 1)])
        clip, repeat = (uncached(open_clip(path, scale=8, repeatdropped=r)) for r in (False, True))
        for n in 6, 10, 11:
            try:
                clip.get_frame(n)
                raise AssertionError(f"dropped frame {n} did not fail")
            except vs.Error as e:
                check(f"dropped frame {n} (repeatdropped" in str(e), str(e))
        kept = {n: clip.get_frame(n) for n in (5, 7, 9, 12)}
        check(len({frame_digest(f) for f in kept.values()}) == 4, "the frames differ")
        for n, source in ((11, 9), (6, 5), (10, 9), (5, 5), (7, 7), (9, 9), (12, 12)):
            frame, expected = repeat.get_frame(n), kept[source]
            check(frame_digest(frame) == frame_digest(expected), f"frame {n} shows {source}")
            check(frame.props.get("BRAWDroppedFrame") == (1 if n != source else None), f"mark of frame {n}")
            check(frame.props["BRAWTimecode"] == expected.props["BRAWTimecode"], f"timecode of frame {n}")
            check(abs(frame.props["_AbsoluteTime"] - n * 1001 / 24000) < 1e-9, f"time of frame {n}")

        # let the 21st recorded frame, now number 23, point behind the end of the file
        data = bytearray(path.read_bytes())
        offsets = data.index(b"co64", data.rindex(b"moov")) + 12
        struct.pack_into(">Q", data, offsets + 20 * 8, 1 << 40)
        damaged = Path(tmp, "damaged.braw")
        damaged.write_bytes(data)
        for r in False, True:
            clip = open_clip(damaged, scale=8, repeatdropped=r)
            clip.get_frame(22)
            try:
                clip.get_frame(23)
                raise AssertionError(f"damaged frame did not fail, repeatdropped={r}")
            except vs.Error as e:
                check("decode failed for frame 23" in str(e), str(e))


def test_no_metadata_leak():
    """Strings and arrays the SDK returns must be freed (glibc only)."""
    class Mallinfo2(ctypes.Structure):
        _fields_ = [(n, ctypes.c_size_t) for n in (
            "arena", "ordblks", "smblks", "hblks", "hblkhd",
            "usmblks", "fsmblks", "uordblks", "fordblks", "keepcost")]

    mallinfo2 = ctypes.CDLL(None).mallinfo2
    mallinfo2.restype = Mallinfo2

    clip = uncached(open_clip(PORTRAIT, scale=8, allmetaprops=True))

    def heap_after(count):
        for n in range(count):
            clip.get_frame(n % clip.num_frames).close()
        return mallinfo2().uordblks

    # A leak grows in every block. Allocator warm-up and frame buffers still in
    # flight only move single readings, so compare the median of many blocks.
    heap_after(200)
    levels = [heap_after(50) for _ in range(16)]
    growth = statistics.median(b - a for a, b in zip(levels, levels[1:])) / 50
    check(growth < 400, f"heap grows by {growth:.0f} bytes per frame")

    def heap_after_failed_opens(count):
        for _ in range(count):
            try:
                open_clip(PORTRAIT, kelvin=1)
            except vs.Error:
                pass
        return mallinfo2().uordblks

    heap_after_failed_opens(20)
    levels = [heap_after_failed_opens(10) for _ in range(9)]
    growth = statistics.median(b - a for a, b in zip(levels, levels[1:])) / 10
    check(growth < 400, f"heap grows by {growth:.0f} bytes per failed open")


def test_errors():
    try:
        core.braw.Source(source="/nonexistent/foo.braw", libpath=str(LIBPATH))
        raise AssertionError("expected error for missing file")
    except vs.Error:
        global passed
        passed += 1


def main():
    global skipped
    if not PLUGIN.exists():
        print("plugin not built (zig build)", file=sys.stderr)
        return 2
    core.std.LoadPlugin(path=str(PLUGIN))

    tests = []
    if SDK_SAMPLE.exists() and LIBPATH.exists():
        tests += [test_version, test_sdk_sample, test_formats, test_scale, test_errors,
                  test_processing_overrides, test_lut, test_lens_correction_props,
                  test_sidecar_errors, test_shared_codec, test_unusable_library, test_library_paths,
                  test_plugin_dir_deps_discovery]
        if (REPO / "test/oracle/bin/dump_frame").exists():
            tests += [test_oracle_byte_exact, test_audio]
        else:
            print("SKIP: oracle not built (run tools/build-oracle.sh)")
            skipped += 1
    else:
        print("SKIP: SDK sample/runtime missing (run tools/extract-sdk.sh)")
        skipped += 1
    if PORTRAIT.exists() and LIBPATH.exists():
        tests += [test_portrait_ntsc_and_random_access, test_dropped_frames, test_no_metadata_leak,
                  test_cuda_pipeline, test_opencl_pipeline]
    else:
        print("SKIP: Portrait sample missing (run tools/extract-sdk.sh --samples)")
        skipped += 1

    for t in tests:
        print(f"-- {t.__name__}")
        t()

    print(f"OK: {passed} checks passed, {skipped} suites/devices skipped")
    if skipped and os.environ.get("BRAW_TEST_STRICT"):
        # CI mode: missing fixtures or devices are a failure, not a pass —
        # a green run must mean everything actually ran
        print("FAIL: BRAW_TEST_STRICT is set and skips occurred", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
