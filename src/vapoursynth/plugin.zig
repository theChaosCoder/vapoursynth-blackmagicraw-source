//! VapourSynth adapter: braw.Source (video). braw.AudioSource follows in M4.

const std = @import("std");
const vapoursynth = @import("vapoursynth");
const core_mod = @import("core");
const build_options = @import("build_options");

const vs = vapoursynth.vapoursynth4;
const vsc = vapoursynth.vsconstants;
const ZAPI = vapoursynth.ZAPI;

const allocator = std.heap.c_allocator;

const plugin_id = "com.thechaoscoder.braw";

const SourceData = struct {
    dec: *core_mod.Decoder,
    vi: vs.VideoInfo,
    fps: core_mod.meta.Rational,
};

// ---------------------------------------------------------------------------
// helpers for runtime-keyed frame properties
// ---------------------------------------------------------------------------

const PropMap = ZAPI.ZMap(?*vs.Map);

fn propSetMeta(props: *const PropMap, name: [:0]const u8, value: *const core_mod.MetaValue) void {
    switch (value.*) {
        .empty => {},
        .int => |i| props.setInt(name, i, .Replace),
        .float => |f| props.setFloat(name, f, .Replace),
        .string => |s| props.setData(name, s, .Utf8, .Replace),
        .int_array => |a| props.setIntArray(name, a),
        .float_array => |a| props.setFloatArray(name, a),
    }
}

fn propSetList(props: *const PropMap, list: *const core_mod.meta.PropList) void {
    for (list.items.items) |*p| {
        propSetMeta(props, p.name, &p.value);
    }
}

// ---------------------------------------------------------------------------
// braw.Source
// ---------------------------------------------------------------------------

fn sourceGetFrame(
    n: c_int,
    activation_reason: vs.ActivationReason,
    instance_data: ?*anyopaque,
    frame_data: ?*?*anyopaque,
    frame_ctx: ?*vs.FrameContext,
    core: ?*vs.Core,
    vsapi: ?*const vs.API,
) callconv(.c) ?*const vs.Frame {
    _ = frame_data;
    if (activation_reason != .Initial) return null;

    const d: *SourceData = @ptrCast(@alignCast(instance_data));
    const zapi = ZAPI.init(vsapi, core, frame_ctx);

    if (n < 0 or n >= d.vi.numFrames) {
        zapi.setFilterError("braw.Source: frame index out of range");
        return null;
    }

    const w: u32 = @intCast(d.vi.width);
    const h: u32 = @intCast(d.vi.height);

    const dst = zapi.newVideoFrame(&d.vi.format, d.vi.width, d.vi.height, null) orelse {
        zapi.setFilterError("braw.Source: failed to allocate frame");
        return null;
    };

    var dest: core_mod.formats.Dest = .{
        .width = w,
        .height = h,
        .planes = .{
            zapi.getWritePtr(dst, 0),
            zapi.getWritePtr(dst, 1),
            zapi.getWritePtr(dst, 2),
            null,
        },
        .strides = .{
            @intCast(zapi.getStride(dst, 0)),
            @intCast(zapi.getStride(dst, 1)),
            @intCast(zapi.getStride(dst, 2)),
            0,
        },
    };

    var fm: core_mod.FrameMeta = .{};
    defer fm.deinit(allocator);
    d.dec.decodeFrame(@intCast(n), &dest, &fm) catch |e| {
        zapi.freeFrame(dst);
        var buf: [512]u8 = undefined;
        zapi.setFilterError(core_mod.decoder.formatDecodeError(&buf, "braw.Source", e, n, &fm));
        return null;
    };

    const props = zapi.initZMap(zapi.getFramePropertiesRW(dst));

    props.setReservedProp(.DurationNum, d.fps.den);
    props.setReservedProp(.DurationDen, d.fps.num);
    props.setReservedProp(.Matrix, .RGB);
    // modern VS range prop: _Range, 1 = full range (the core derives the
    // deprecated _ColorRange alias). The AviSynth adapter sets that host's
    // own convention, _ColorRange = 0 (full), instead.
    props.setReservedProp(.Range, .FULL);
    props.setReservedProp(.FieldBased, .PROGRESSIVE);
    // tag transfer/primaries when the effective gamma/gamut has a CICP code
    // (e.g. gamut="Rec.709"); Blackmagic-native spaces stay untagged
    if (d.dec.info.cicp_transfer) |t| props.setInt("_Transfer", t, .Replace);
    if (d.dec.info.cicp_primaries) |p| props.setInt("_Primaries", p, .Replace);
    props.setInt("BRAWSidecarAttached", @intFromBool(d.dec.info.sidecar_attached), .Replace);
    const abs_time = @as(f64, @floatFromInt(n)) * @as(f64, @floatFromInt(d.fps.den)) / @as(f64, @floatFromInt(d.fps.num));
    props.setFloat("_AbsoluteTime", abs_time, .Replace);

    if (fm.timecode) |tc| {
        props.setData("BRAWTimecode", tc, .Utf8, .Replace);
    }
    if (fm.sensor_rate) |sr| {
        props.setFloat("BRAWSensorRate", if (sr[1] != 0) sr[0] / sr[1] else sr[0], .Replace);
    }
    propSetList(&props, &d.dec.clip_props);
    propSetList(&props, &d.dec.clip_props_all);
    propSetList(&props, &fm.props);
    propSetList(&props, &fm.props_all);

    return dst;
}

fn sourceFree(instance_data: ?*anyopaque, core: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) void {
    _ = core;
    _ = vsapi;
    const d: *SourceData = @ptrCast(@alignCast(instance_data));
    d.dec.close();
    allocator.destroy(d);
}

// ---------------------------------------------------------------------------
// braw.AudioSource
// ---------------------------------------------------------------------------

const AudioData = struct {
    dec: *core_mod.Decoder,
    ai: vs.AudioInfo,
    bit_depth: u32,
    channels: u32,
    packed_bytes_per_sample_frame: usize, // channels * bit_depth/8
};

fn audioGetFrame(
    n: c_int,
    activation_reason: vs.ActivationReason,
    instance_data: ?*anyopaque,
    frame_data: ?*?*anyopaque,
    frame_ctx: ?*vs.FrameContext,
    core: ?*vs.Core,
    vsapi: ?*const vs.API,
) callconv(.c) ?*const vs.Frame {
    _ = frame_data;
    if (activation_reason != .Initial) return null;

    const d: *AudioData = @ptrCast(@alignCast(instance_data));
    const zapi = ZAPI.init(vsapi, core, frame_ctx);

    const start: i64 = @as(i64, n) * vs.AUDIO_FRAME_SAMPLES;
    if (n < 0 or start >= d.ai.numSamples) {
        zapi.setFilterError("braw.AudioSource: frame index out of range");
        return null;
    }
    const want: u32 = @intCast(@min(@as(i64, vs.AUDIO_FRAME_SAMPLES), d.ai.numSamples - start));

    const packed_buf = allocator.alloc(u8, @as(usize, want) * d.packed_bytes_per_sample_frame) catch {
        zapi.setFilterError("braw.AudioSource: out of memory");
        return null;
    };
    defer allocator.free(packed_buf);

    // The SDK may return fewer samples per call; loop until the frame is full.
    var got: u32 = 0;
    while (got < want) {
        const off = @as(usize, got) * d.packed_bytes_per_sample_frame;
        const res = d.dec.readAudio(start + got, packed_buf[off..], want - got) catch {
            zapi.setFilterError("braw.AudioSource: audio read failed");
            return null;
        };
        if (res.samples == 0) break;
        // the unpack below assumes tightly packed sample frames; a byte
        // count that disagrees with the sample count would misalign them
        if (res.bytes != res.samples * d.packed_bytes_per_sample_frame) {
            zapi.setFilterError("braw.AudioSource: SDK returned inconsistent sample/byte counts");
            return null;
        }
        got += res.samples;
    }
    if (got < want) {
        // zero-fill anything the SDK could not deliver at EOF
        @memset(packed_buf[@as(usize, got) * d.packed_bytes_per_sample_frame ..], 0);
    }

    const frame = zapi.newAudioFrame(&d.ai.format, @intCast(want), null) orelse {
        zapi.setFilterError("braw.AudioSource: failed to allocate audio frame");
        return null;
    };

    var ch: u32 = 0;
    while (ch < d.channels) : (ch += 1) {
        const plane = zapi.getWritePtr(frame, @intCast(ch));
        core_mod.audio.unpackChannelToVs(d.bit_depth, d.channels, packed_buf, ch, plane, want) catch {
            zapi.freeFrame(frame);
            zapi.setFilterError("braw.AudioSource: unsupported bit depth");
            return null;
        };
    }
    return frame;
}

fn audioFree(instance_data: ?*anyopaque, core: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) void {
    _ = core;
    _ = vsapi;
    const d: *AudioData = @ptrCast(@alignCast(instance_data));
    d.dec.close();
    allocator.destroy(d);
}

fn audioCreate(in_map: ?*const vs.Map, out_map: ?*vs.Map, user_data: ?*anyopaque, core: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) void {
    _ = user_data;
    const zapi = ZAPI.init(vsapi, core, null);
    const map_in = zapi.initZMap(in_map);
    var err_buf: [128]u8 = undefined;
    const map_out = zapi.initZMapWithBuf(out_map, &err_buf);

    const source = getString(map_in, "source") orelse {
        map_out.setError("braw.AudioSource: 'source' is required");
        return;
    };
    const libpath = getString(map_in, "libpath");

    const dec = openFromMap(vsapi, core, map_out, "braw.AudioSource", source, .{
        .libpath = libpath,
    }) orelse return;

    const au = dec.info.audio orelse {
        dec.close();
        map_out.setError("braw.AudioSource: clip has no audio track");
        return;
    };
    if (au.bit_depth != 16 and au.bit_depth != 24 and au.bit_depth != 32) {
        dec.close();
        map_out.setErrorFmt("braw.AudioSource: unsupported audio bit depth {d}", .{au.bit_depth});
        return;
    }
    if (au.sample_count > std.math.maxInt(i64)) {
        dec.close();
        map_out.setError("braw.AudioSource: too many samples");
        return;
    }

    // channel layout: mono = front center, stereo = FL|FR, otherwise the
    // first N channel positions
    const layout: u64 = switch (au.channels) {
        1 => 1 << @backingInt(vs.AudioChannels.FrontCenter),
        2 => (1 << @backingInt(vs.AudioChannels.FrontLeft)) | (1 << @backingInt(vs.AudioChannels.FrontRight)),
        else => (@as(u64, 1) << @intCast(au.channels)) - 1,
    };

    const d = allocator.create(AudioData) catch {
        dec.close();
        map_out.setError("braw.AudioSource: out of memory");
        return;
    };

    var af: vs.AudioFormat = .{};
    if (zapi.queryAudioFormat(&af, .Integer, @intCast(au.bit_depth), layout) == 0) {
        dec.close();
        allocator.destroy(d);
        map_out.setError("braw.AudioSource: audio format rejected by core");
        return;
    }

    const num_samples: i64 = @intCast(au.sample_count);
    d.* = .{
        .dec = dec,
        .ai = .{
            .format = af,
            .sampleRate = @intCast(au.sample_rate),
            .numSamples = num_samples,
            .numFrames = @intCast(@divTrunc(num_samples + vs.AUDIO_FRAME_SAMPLES - 1, vs.AUDIO_FRAME_SAMPLES)),
        },
        .bit_depth = au.bit_depth,
        .channels = au.channels,
        .packed_bytes_per_sample_frame = @as(usize, au.channels) * (au.bit_depth / 8),
    };

    zapi.createAudioFilter(out_map, "AudioSource", &d.ai, audioGetFrame, audioFree, .Unordered, null, d);
}

/// String argument; an empty string counts as not given.
fn getString(map: ZAPI.ZMap(?*const vs.Map), key: [:0]const u8) ?[]const u8 {
    const s = map.get([]const u8, key) orelse return null;
    return if (s.len == 0) null else s;
}

fn pluginDir(vsapi: ?*const vs.API, core: ?*vs.Core, buf: []u8) ?[]const u8 {
    const plugin = vsapi.?.getPluginByID.?(plugin_id, core) orelse return null;
    const path_raw = vsapi.?.getPluginPath.?(plugin) orelse return null;
    const path = std.mem.span(path_raw);
    const dir = std.fs.path.dirname(path) orelse return null;
    if (dir.len > buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    return buf[0..dir.len];
}

/// Shared open path of Source/AudioSource: plugin-dir discovery, decoder
/// open, error reporting with searched-path details.
fn openFromMap(
    vsapi: ?*const vs.API,
    core: ?*vs.Core,
    map_out: anytype,
    comptime fname: []const u8,
    source: []const u8,
    opts_in: core_mod.OpenOptions,
) ?*core_mod.Decoder {
    var opts = opts_in;
    var plugin_dir_buf: [4096]u8 = undefined;
    opts.plugin_dir = pluginDir(vsapi, core, &plugin_dir_buf);

    var err_detail: ?[]u8 = null;
    return core_mod.Decoder.open(allocator, source, opts, &err_detail) catch |e| {
        defer if (err_detail) |ed| allocator.free(ed);
        // Allocated, not a fixed buffer: the path can appear twice and the
        // reason comes last, so truncation would drop the useful part.
        const msg = std.fmt.allocPrintSentinel(allocator, fname ++ ": failed to open '{s}': {s}{s}{s}", .{
            source,
            @errorName(e),
            if (err_detail != null) "\n" else "",
            if (err_detail) |ed| ed else "",
        }, 0) catch {
            map_out.setError(fname ++ ": out of memory");
            return null;
        };
        defer allocator.free(msg);
        map_out.setError(msg);
        return null;
    };
}

fn depthErrorMsg(comptime fname: []const u8, e: core_mod.formats.DepthSelectError) [:0]const u8 {
    return switch (e) {
        error.NoFloat8 => fname ++ ": there is no 8-bit float format",
        error.BadBitdepth => fname ++ ": 'bitdepth' must be 8, 16 or 32",
        error.FpRequiresBitdepth => fname ++ ": 'fp' requires 'bitdepth'",
    };
}

fn overrideErrorMsg(comptime fname: []const u8, e: core_mod.decoder.OverrideError) [:0]const u8 {
    return switch (e) {
        error.KelvinOutOfRange => fname ++ ": 'kelvin' out of range",
        error.TintOutOfRange => fname ++ ": 'tint' out of range",
        error.IsoOutOfRange => fname ++ ": 'iso' out of range",
        error.ExposureInvalid => fname ++ ": 'exposure' must be finite",
        error.ColorScienceOutOfRange => fname ++ ": 'colorscience' out of range",
    };
}

fn sourceCreate(in_map: ?*const vs.Map, out_map: ?*vs.Map, user_data: ?*anyopaque, core: ?*vs.Core, vsapi: ?*const vs.API) callconv(.c) void {
    _ = user_data;
    const zapi = ZAPI.init(vsapi, core, null);
    const map_in = zapi.initZMap(in_map);
    const map_out = zapi.initZMap(out_map);

    const source = getString(map_in, "source") orelse {
        map_out.setError("braw.Source: 'source' is required");
        return;
    };

    const depth = core_mod.formats.resolveDepth(
        map_in.get(i64, "bitdepth"),
        map_in.get(bool, "fp"),
    ) catch |e| {
        map_out.setError(depthErrorMsg("braw.Source", e));
        return;
    };
    var scale: core_mod.decoder.Scale = .full;
    if (map_in.get(i64, "scale")) |s| {
        scale = core_mod.decoder.Scale.fromInt(s) orelse {
            map_out.setError("braw.Source: 'scale' must be 1, 2, 4 or 8");
            return;
        };
    }

    const frame_overrides = core_mod.decoder.frameOverridesFromParams(
        map_in.get(i64, "kelvin"),
        map_in.get(i64, "tint"),
        map_in.get(f64, "exposure"),
        map_in.get(i64, "iso"),
    ) catch |e| {
        map_out.setError(overrideErrorMsg("braw.Source", e));
        return;
    };
    const clip_overrides = core_mod.decoder.clipOverridesFromParams(
        getString(map_in, "gamma"),
        getString(map_in, "gamut"),
        map_in.get(i64, "colorscience"),
        map_in.get(bool, "highlightrecovery"),
        map_in.get(bool, "gamutcompression"),
        map_in.get(bool, "lut"),
    ) catch |e| {
        map_out.setError(overrideErrorMsg("braw.Source", e));
        return;
    };

    const threads: u32 = if (map_in.get(i64, "threads")) |t| std.math.cast(u32, t) orelse {
        map_out.setError("braw.Source: 'threads' must be >= 0");
        return;
    } else 0;
    const collect_all = map_in.get(bool, "allmetaprops") orelse false;
    const repeat_dropped = map_in.get(bool, "repeatdropped") orelse false;
    const libpath = getString(map_in, "libpath");

    var pipeline: core_mod.decoder.Pipeline = .cpu;
    if (getString(map_in, "pipeline")) |p| {
        pipeline = core_mod.decoder.Pipeline.parse(p) orelse {
            map_out.setError("braw.Source: 'pipeline' must be 'cpu', 'cuda', 'metal' or 'opencl'");
            return;
        };
    }

    const dec = openFromMap(vsapi, core, map_out, "braw.Source", source, .{
        .libpath = libpath,
        .threads = threads,
        .pipeline = pipeline,
        .depth = depth,
        .scale = scale,
        .collect_all_meta = collect_all,
        .repeat_dropped = repeat_dropped,
        .frame_overrides = frame_overrides,
        .clip_overrides = clip_overrides,
    }) orelse return;

    const info = dec.info;
    if (info.frame_count == 0 or info.frame_count > std.math.maxInt(c_int)) {
        dec.close();
        map_out.setError("braw.Source: clip has no (or too many) frames");
        return;
    }

    const d = allocator.create(SourceData) catch {
        dec.close();
        map_out.setError("braw.Source: out of memory");
        return;
    };

    // the decoder resolved auto depth against the effective gamma
    const eff_depth = dec.depth;
    var vf: vs.VideoFormat = undefined;
    const sample_type: vs.SampleType = switch (eff_depth) {
        .u8_, .u16_ => .Integer,
        .f16, .f32_ => .Float,
    };
    const bits: i32 = switch (eff_depth) {
        .u8_ => 8,
        .u16_, .f16 => 16,
        .f32_ => 32,
    };
    if (zapi.queryVideoFormat(&vf, .RGB, sample_type, bits, 0, 0) == 0) {
        dec.close();
        allocator.destroy(d);
        map_out.setError("braw.Source: video format rejected by core");
        return;
    }

    d.* = .{
        .dec = dec,
        .vi = .{
            .format = vf,
            .fpsNum = info.fps.num,
            .fpsDen = info.fps.den,
            .width = @intCast(info.out_width),
            .height = @intCast(info.out_height),
            .numFrames = @intCast(info.frame_count),
        },
        .fps = info.fps,
    };

    if (dec.clip_props.get(core_mod.decoder.sidecar_error_prop)) |problems| {
        if (std.fmt.allocPrintSentinel(allocator, "braw.Source: problems in the sidecar file:\n{s}", .{problems.string}, 0)) |msg| {
            defer allocator.free(msg);
            zapi.logMessage(.Warning, msg);
        } else |_| {}
    }

    // Parallel: decodeFrame is fully thread-safe (per-request state, mutexed
    // job submission, pooled staging) and the SDK pipelines concurrent read
    // jobs — serializing getFrame would cap throughput at one decode's
    // latency and idle a GPU pipeline.
    zapi.createVideoFilter(out_map, "Source", &d.vi, sourceGetFrame, sourceFree, .Parallel, null, d);
}

export fn VapourSynthPluginInit2(plugin: *vs.Plugin, vspapi: *const vs.PLUGINAPI) void {
    // API 4.1 = VapourSynth R66. (The wheels need R74+ to be found.)
    const p: ZAPI.Plugin(.v4_1) = .init(plugin, vspapi);
    p.config(
        plugin_id,
        "braw",
        "Blackmagic RAW source",
        .{ .major = build_options.version_major, .minor = build_options.version_minor, .patch = build_options.version_patch },
    );
    p.function(
        "Source",
        "source:data;bitdepth:int:opt;fp:int:opt;pipeline:data:opt;scale:int:opt;" ++
            "kelvin:int:opt;tint:int:opt;exposure:float:opt;iso:int:opt;" ++
            "gamma:data:opt;gamut:data:opt;colorscience:int:opt;" ++
            "highlightrecovery:int:opt;gamutcompression:int:opt;" ++
            "allmetaprops:int:opt;threads:int:opt;libpath:data:opt;" ++
            "lut:int:opt;repeatdropped:int:opt;",
        "clip:vnode;",
        sourceCreate,
    );
    p.function(
        "AudioSource",
        "source:data;libpath:data:opt;",
        "clip:anode;",
        audioCreate,
    );
}
