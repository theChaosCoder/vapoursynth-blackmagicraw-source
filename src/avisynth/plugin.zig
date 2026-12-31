//! AviSynth+ adapter: BRAWSource (video + attached audio track), Windows x64.
//!
//! Host binding via avisynth-zig: translated `avisynth_c.h` types and
//! the Asd-g C++ dynamic loader for the runtime function table — no import
//! library, everything resolved at plugin init. `getApi` enforces interface
//! V9 (AviSynth+ 3.7.1+) plus the exact function set below;
//! older hosts get an error string instead of a crash.

const std = @import("std");
const windows = std.os.windows;
const core_mod = @import("core");
const avs = @import("avisynth");
const c = avs.c;

const allocator = std.heap.c_allocator;

const VI = c.AVS_VideoInfo;
const VF = c.AVS_VideoFrame;
const Clip = c.AVS_Clip;
const Env = c.AVS_ScriptEnvironment;
const Val = c.AVS_Value;
const Map = c.AVS_Map;
const FI = c.AVS_FilterInfo;

/// The loaded C API function table. Set in plugin init before any filter
/// code can run; `getApi` guarantees every function listed in
/// `required_functions` is non-null.
var api: *const avs.AvsApi = undefined;

const FilterData = struct {
    dec: *core_mod.Decoder,
    fps: core_mod.meta.Rational,
    bit_depth: u32,
    channels: u32,
    packed_bytes_per_sample_frame: usize,
};

// --- AVS_Value helpers (plain memory reads/writes, no ABI crossing) --------
// Kept hand-rolled instead of the header's avs_as_* inlines: these also accept
// the V11 64-bit payloads ('l' long, 'd' double) that hosts may hand us.

fn argAt(args: Val, i: usize) Val {
    if (args.type == 'a' and i < @as(usize, @intCast(args.array_size))) {
        return args.d.array[i];
    }
    if (i == 0) return args;
    var v: Val = std.mem.zeroes(Val);
    v.type = 'v';
    return v;
}

/// String argument; an empty string counts as not given.
fn asStr(v: Val) ?[]const u8 {
    if (v.type != 's' or v.d.string == null) return null;
    const s = std.mem.span(@as([*:0]const u8, @ptrCast(v.d.string)));
    return if (s.len == 0) null else s;
}

fn asInt(v: Val) ?i64 {
    return switch (v.type) {
        'i' => v.d.integer,
        'l' => v.d.longlong,
        else => null,
    };
}

fn asBool(v: Val) ?bool {
    return if (v.type == 'b') v.d.boolean != 0 else null;
}

fn asFloat(v: Val) ?f64 {
    return switch (v.type) {
        'f' => v.d.floating_pt,
        'd' => v.d.double_pt,
        'i' => @floatFromInt(v.d.integer),
        'l' => @floatFromInt(v.d.longlong),
        else => null,
    };
}

/// Error AVS_Value with the message copied into environment-owned storage
/// (stack-formatted messages must not escape by pointer).
fn errorVal(env: ?*Env, msg: []const u8) Val {
    var v: Val = std.mem.zeroes(Val);
    v.type = 'e';
    v.d.string = api.avs_save_string.?(env, msg.ptr, @intCast(msg.len));
    return v;
}

// --- plugin module directory -------------------------------------------------

var module_anchor: u8 = 0;

extern "kernel32" fn GetModuleHandleExW(
    dwFlags: windows.DWORD,
    lpModuleName: ?*const anyopaque,
    phModule: *windows.HMODULE,
) callconv(.winapi) c_int;

extern "kernel32" fn GetModuleFileNameW(
    hModule: ?windows.HMODULE,
    lpFilename: [*]u16,
    nSize: windows.DWORD,
) callconv(.winapi) windows.DWORD;

const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: windows.DWORD = 0x2;
const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: windows.DWORD = 0x4;

/// Directory containing this DLL (for the BlackmagicRawAPI search path).
/// Wide API + UTF-8 conversion: the ANSI variant garbles non-ASCII install
/// paths, which then fail the runtime search. The loader consumes UTF-8.
fn moduleDir(buf: []u8) ?[]const u8 {
    var mod: windows.HMODULE = undefined;
    if (GetModuleHandleExW(
        GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
        &module_anchor,
        &mod,
    ) == 0) return null;
    var wbuf: [windows.MAX_PATH]u16 = undefined;
    const wn = GetModuleFileNameW(mod, &wbuf, wbuf.len);
    if (wn == 0 or wn >= wbuf.len) return null;
    const n = std.unicode.utf16LeToUtf8(buf, wbuf[0..wn]) catch return null;
    const sep = std.mem.lastIndexOfAny(u8, buf[0..n], "\\/") orelse return null;
    return buf[0..sep];
}

// --- frame properties -------------------------------------------------------

fn propSetMeta(env: ?*Env, map: ?*Map, name: [:0]const u8, value: *const core_mod.MetaValue) void {
    switch (value.*) {
        .empty => {},
        .int => |i| _ = api.avs_prop_set_int.?(env, map, name.ptr, i, 0),
        .float => |f| _ = api.avs_prop_set_float.?(env, map, name.ptr, f, 0),
        .string => |s| _ = api.avs_prop_set_data.?(env, map, name.ptr, s.ptr, @intCast(s.len), 0),
        .int_array => |a| _ = api.avs_prop_set_int_array.?(env, map, name.ptr, a.ptr, @intCast(a.len)),
        .float_array => |a| _ = api.avs_prop_set_float_array.?(env, map, name.ptr, a.ptr, @intCast(a.len)),
    }
}

fn propSetList(env: ?*Env, map: ?*Map, list: *const core_mod.meta.PropList) void {
    for (list.items.items) |*p| {
        propSetMeta(env, map, p.name, &p.value);
    }
}

// --- filter callbacks --------------------------------------------------------

fn getFrame(fi_opt: [*c]FI, n: c_int) callconv(.c) [*c]VF {
    const fi: *FI = fi_opt;
    const d: *FilterData = @ptrCast(@alignCast(fi.user_data));

    if (n < 0 or n >= fi.vi.num_frames) {
        fi.@"error" = "BRAWSource: frame index out of range";
        return null;
    }

    const frame = api.avs_new_video_frame_a.?(fi.env, &fi.vi, c.AVS_FRAME_ALIGN);
    if (frame == null) {
        fi.@"error" = "BRAWSource: failed to allocate frame";
        return null;
    }

    const planes = [4]c_int{ c.AVS_PLANAR_R, c.AVS_PLANAR_G, c.AVS_PLANAR_B, c.AVS_PLANAR_A };
    var dest: core_mod.formats.Dest = .{
        .width = @intCast(fi.vi.width),
        .height = @intCast(fi.vi.height),
        .planes = .{ null, null, null, null },
        .strides = .{ 0, 0, 0, 0 },
    };
    const nplanes: usize = 3;
    for (0..nplanes) |i| {
        dest.planes[i] = api.avs_get_write_ptr_p.?(frame, planes[i]);
        dest.strides[i] = @intCast(api.avs_get_pitch_p.?(frame, planes[i]));
    }

    var fm: core_mod.FrameMeta = .{};
    defer fm.deinit(allocator);
    d.dec.decodeFrame(@intCast(n), &dest, &fm) catch |e| {
        api.avs_release_video_frame.?(frame);
        var buf: [512]u8 = undefined;
        const msg = core_mod.decoder.formatDecodeError(&buf, "BRAWSource", e, n, &fm);
        fi.@"error" = api.avs_save_string.?(fi.env, msg.ptr, @intCast(msg.len));
        return null;
    };

    const map = api.avs_get_frame_props_rw.?(fi.env, frame);
    _ = api.avs_prop_set_int.?(fi.env, map, "_Matrix", 0, 0);
    _ = api.avs_prop_set_int.?(fi.env, map, "_ColorRange", 0, 0); // AviSynth: 0 = full
    _ = api.avs_prop_set_int.?(fi.env, map, "_FieldBased", 0, 0);
    if (d.dec.info.cicp_transfer) |t| _ = api.avs_prop_set_int.?(fi.env, map, "_Transfer", t, 0);
    if (d.dec.info.cicp_primaries) |p| _ = api.avs_prop_set_int.?(fi.env, map, "_Primaries", p, 0);
    _ = api.avs_prop_set_int.?(fi.env, map, "BRAWSidecarAttached", @intFromBool(d.dec.info.sidecar_attached), 0);
    _ = api.avs_prop_set_int.?(fi.env, map, "_DurationNum", d.fps.den, 0);
    _ = api.avs_prop_set_int.?(fi.env, map, "_DurationDen", d.fps.num, 0);
    const abs_time = @as(f64, @floatFromInt(n)) * @as(f64, @floatFromInt(d.fps.den)) / @as(f64, @floatFromInt(d.fps.num));
    _ = api.avs_prop_set_float.?(fi.env, map, "_AbsoluteTime", abs_time, 0);
    if (fm.timecode) |tc| {
        _ = api.avs_prop_set_data.?(fi.env, map, "BRAWTimecode", tc.ptr, @intCast(tc.len), 0);
    }
    if (fm.sensor_rate) |sr| {
        _ = api.avs_prop_set_float.?(fi.env, map, "BRAWSensorRate", if (sr[1] != 0) sr[0] / sr[1] else sr[0], 0);
    }
    propSetList(fi.env, map, &d.dec.clip_props);
    propSetList(fi.env, map, &d.dec.clip_props_all);
    propSetList(fi.env, map, &fm.props);
    propSetList(fi.env, map, &fm.props_all);

    return frame;
}

fn getParity(fi: [*c]FI, n: c_int) callconv(.c) c_int {
    _ = fi;
    _ = n;
    return 0;
}

/// getFrame is thread-safe, so let Prefetch run it in parallel. AviSynth+
/// before 3.7.6 shares `error` between the threads: if a frame fails, the
/// message can show up at another frame or, very rarely, get lost, which
/// crashes the host.
fn setCacheHints(_: [*c]FI, hint: c_int, _: c_int) callconv(.c) c_int {
    return if (hint == c.AVS_CACHE_GET_MTMODE) c.AVS_MT_NICE_FILTER else 0;
}

fn getAudio(fi_opt: [*c]FI, buf_opt: ?*anyopaque, start: i64, count: i64) callconv(.c) c_int {
    const fi: *FI = fi_opt;
    const d: *FilterData = @ptrCast(@alignCast(fi.user_data));
    const buf: [*]u8 = @ptrCast(buf_opt orelse return -1);
    if (count <= 0) return 0;

    const total_bytes = @as(usize, @intCast(count)) * d.packed_bytes_per_sample_frame;
    const out = buf[0..total_bytes];

    var got: i64 = 0;
    while (got < count) {
        const off = @as(usize, @intCast(got)) * d.packed_bytes_per_sample_frame;
        const want: u32 = @intCast(@min(count - got, 1 << 20));
        const res = d.dec.readAudio(start + got, out[off..], want) catch {
            fi.@"error" = "BRAWSource: audio read failed";
            @memset(out[off..], 0);
            return -1;
        };
        if (res.samples == 0) break;
        got += res.samples;
    }
    if (got < count) {
        @memset(out[@as(usize, @intCast(got)) * d.packed_bytes_per_sample_frame ..], 0);
    }
    return 0;
}

fn freeFilter(fi_opt: [*c]FI) callconv(.c) void {
    const fi: *FI = fi_opt;
    if (fi.user_data) |ud| {
        const d: *FilterData = @ptrCast(@alignCast(ud));
        d.dec.close();
        allocator.destroy(d);
        fi.user_data = null;
    }
}

// --- create ------------------------------------------------------------------

// arg indices per the registration string below
const arg_source = 0;
const arg_bitdepth = 1;
const arg_fp = 2;
const arg_audio = 3;
const arg_scale = 4;
const arg_kelvin = 5;
const arg_tint = 6;
const arg_exposure = 7;
const arg_iso = 8;
const arg_gamma = 9;
const arg_gamut = 10;
const arg_colorscience = 11;
const arg_highlightrecovery = 12;
const arg_gamutcompression = 13;
const arg_allmetaprops = 14;
const arg_threads = 15;
const arg_libpath = 16;
const arg_lut = 17;
const arg_repeatdropped = 18;

const params_string =
    "s[bitdepth]i[fp]b[audio]b[scale]i[kelvin]i[tint]i[exposure]f[iso]i" ++
    "[gamma]s[gamut]s[colorscience]i[highlightrecovery]b[gamutcompression]b" ++
    "[allmetaprops]b[threads]i[libpath]s[lut]b[repeatdropped]b";

const win = struct {
    const CP_ACP: c_uint = 0;
    const INVALID_FILE_ATTRIBUTES: u32 = 0xFFFF_FFFF;
    extern "kernel32" fn MultiByteToWideChar(c_uint, u32, [*]const u8, c_int, ?[*]u16, c_int) callconv(.winapi) c_int;
    extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;
};

/// Script strings are the raw bytes of the script file: UTF-8 or the system
/// code page. The core needs UTF-8. Some code page strings are also valid
/// UTF-8, then the reading that names an existing file wins.
fn pathToUtf8(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    const is_utf8 = std.unicode.utf8ValidateSlice(path);
    if (is_utf8 and try pathExists(arena, path)) return path;
    const converted = try codePageToUtf8(arena, path) orelse return path;
    return if (is_utf8 and !try pathExists(arena, converted)) path else converted;
}

fn codePageToUtf8(arena: std.mem.Allocator, str: []const u8) error{OutOfMemory}!?[]const u8 {
    const len = std.math.cast(c_int, str.len) orelse return null;
    const wide_len = win.MultiByteToWideChar(win.CP_ACP, 0, str.ptr, len, null, 0);
    if (wide_len <= 0) return null;
    const wide = try arena.alloc(u16, @intCast(wide_len));
    if (win.MultiByteToWideChar(win.CP_ACP, 0, str.ptr, len, wide.ptr, wide_len) != wide_len) return null;
    return std.unicode.utf16LeToUtf8Alloc(arena, wide) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn pathExists(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!bool {
    const wide = std.unicode.utf8ToUtf16LeAllocZ(arena, path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return win.GetFileAttributesW(wide.ptr) != win.INVALID_FILE_ATTRIBUTES;
}

fn createBRAWSource(env: ?*Env, args: Val, user_data: ?*anyopaque) callconv(.c) Val {
    _ = user_data;

    const source = asStr(argAt(args, arg_source)) orelse
        return errorVal(env, "BRAWSource: source path is required");

    const depth = core_mod.formats.resolveDepth(
        asInt(argAt(args, arg_bitdepth)),
        asBool(argAt(args, arg_fp)),
    ) catch |e| {
        return errorVal(env, switch (e) {
            error.NoFloat8 => "BRAWSource: there is no 8-bit float format",
            error.BadBitdepth => "BRAWSource: bitdepth must be 8, 16 or 32",
            error.FpRequiresBitdepth => "BRAWSource: fp requires bitdepth",
        });
    };
    if (depth) |dep| {
        if (dep == .f16) {
            return errorVal(env, "BRAWSource: 16-bit float is not supported by AviSynth (use bitdepth=16 or 32)");
        }
    }
    const want_audio = asBool(argAt(args, arg_audio)) orelse true;

    var scale: core_mod.decoder.Scale = .full;
    if (asInt(argAt(args, arg_scale))) |s| {
        scale = core_mod.decoder.Scale.fromInt(s) orelse
            return errorVal(env, "BRAWSource: scale must be 1, 2, 4 or 8");
    }

    const override_err_msg = struct {
        fn f(e: core_mod.decoder.OverrideError) []const u8 {
            return switch (e) {
                error.KelvinOutOfRange => "BRAWSource: kelvin out of range",
                error.TintOutOfRange => "BRAWSource: tint out of range",
                error.IsoOutOfRange => "BRAWSource: iso out of range",
                error.ExposureInvalid => "BRAWSource: exposure must be finite",
                error.ColorScienceOutOfRange => "BRAWSource: colorscience out of range",
            };
        }
    }.f;
    const frame_overrides = core_mod.decoder.frameOverridesFromParams(
        asInt(argAt(args, arg_kelvin)),
        asInt(argAt(args, arg_tint)),
        asFloat(argAt(args, arg_exposure)),
        asInt(argAt(args, arg_iso)),
    ) catch |e| return errorVal(env, override_err_msg(e));
    const clip_overrides = core_mod.decoder.clipOverridesFromParams(
        asStr(argAt(args, arg_gamma)),
        asStr(argAt(args, arg_gamut)),
        asInt(argAt(args, arg_colorscience)),
        asBool(argAt(args, arg_highlightrecovery)),
        asBool(argAt(args, arg_gamutcompression)),
        asBool(argAt(args, arg_lut)),
    ) catch |e| return errorVal(env, override_err_msg(e));

    const collect_all = asBool(argAt(args, arg_allmetaprops)) orelse false;
    const repeat_dropped = asBool(argAt(args, arg_repeatdropped)) orelse false;
    const threads: u32 = if (asInt(argAt(args, arg_threads))) |t| std.math.cast(u32, t) orelse
        return errorVal(env, "BRAWSource: threads must be >= 0") else 0;

    var path_arena: std.heap.ArenaAllocator = .init(allocator);
    defer path_arena.deinit();
    const source_utf8 = pathToUtf8(path_arena.allocator(), source) catch
        return errorVal(env, "BRAWSource: out of memory");
    const libpath = if (asStr(argAt(args, arg_libpath))) |p|
        pathToUtf8(path_arena.allocator(), p) catch return errorVal(env, "BRAWSource: out of memory")
    else
        null;

    var dir_buf: [1024]u8 = undefined;
    const plugin_dir = moduleDir(&dir_buf);

    var err_detail: ?[]u8 = null;
    const dec = core_mod.Decoder.open(allocator, source_utf8, .{
        .libpath = libpath,
        .plugin_dir = plugin_dir,
        .threads = threads,
        .depth = depth,
        .scale = scale,
        .collect_all_meta = collect_all,
        .repeat_dropped = repeat_dropped,
        .frame_overrides = frame_overrides,
        .clip_overrides = clip_overrides,
    }, &err_detail) catch |e| {
        defer if (err_detail) |ed| allocator.free(ed);
        const msg = std.fmt.allocPrint(allocator, "BRAWSource: failed to open '{s}': {s}{s}{s}", .{
            source,
            @errorName(e),
            if (err_detail != null) " - " else "",
            if (err_detail) |ed| ed else "",
        }) catch return errorVal(env, "BRAWSource: out of memory");
        defer allocator.free(msg);
        return errorVal(env, msg);
    };

    const info = dec.info;
    if (info.frame_count == 0 or info.frame_count > std.math.maxInt(c_int)) {
        dec.close();
        return errorVal(env, "BRAWSource: clip has no (or too many) frames");
    }

    const d = allocator.create(FilterData) catch {
        dec.close();
        return errorVal(env, "BRAWSource: out of memory");
    };

    var fi: [*c]FI = null;
    var child: Val = std.mem.zeroes(Val);
    child.type = 'v';
    const clip = api.avs_new_c_filter.?(env, &fi, child, 0) orelse {
        dec.close();
        allocator.destroy(d);
        return errorVal(env, "BRAWSource: avs_new_c_filter failed");
    };
    const f: *FI = fi;

    var au_info: ?core_mod.decoder.AudioInfo = null;
    if (want_audio) au_info = info.audio;

    d.* = .{
        .dec = dec,
        .fps = info.fps,
        .bit_depth = if (au_info) |au| au.bit_depth else 0,
        .channels = if (au_info) |au| au.channels else 0,
        .packed_bytes_per_sample_frame = if (au_info) |au| @as(usize, au.channels) * (au.bit_depth / 8) else 0,
    };

    f.vi = std.mem.zeroes(VI);
    f.vi.width = @intCast(info.out_width);
    f.vi.height = @intCast(info.out_height);
    f.vi.fps_numerator = @intCast(info.fps.num);
    f.vi.fps_denominator = @intCast(info.fps.den);
    f.vi.num_frames = @intCast(info.frame_count);
    f.vi.pixel_type = switch (dec.depth) {
        .u8_ => c.AVS_CS_RGBP,
        .u16_ => c.AVS_CS_RGBP16,
        .f32_ => c.AVS_CS_RGBPS,
        // auto never resolves to f16; explicit f16 was rejected above
        .f16 => unreachable,
    };
    if (au_info) |au| {
        if (au.bit_depth == 16 or au.bit_depth == 24 or au.bit_depth == 32) {
            f.vi.audio_samples_per_second = @intCast(au.sample_rate);
            f.vi.num_audio_samples = @intCast(au.sample_count);
            f.vi.nchannels = @intCast(au.channels);
            f.vi.sample_type = switch (au.bit_depth) {
                16 => c.AVS_SAMPLE_INT16,
                24 => c.AVS_SAMPLE_INT24,
                else => c.AVS_SAMPLE_INT32,
            };
        } else {
            // don't silently deliver a video-only clip when the user asked
            // for the audio track and it exists but we can't represent it
            d.dec.close();
            allocator.destroy(d);
            api.avs_release_clip.?(clip);
            return errorVal(env, "BRAWSource: unsupported audio bit depth (use audio=false to skip the audio track)");
        }
    }

    f.user_data = d;
    f.get_frame = &getFrame;
    f.get_parity = &getParity;
    f.set_cache_hints = &setCacheHints;
    f.free_filter = &freeFilter;
    if (f.vi.audio_samples_per_second != 0) {
        f.get_audio = &getAudio;
    }

    var out: Val = std.mem.zeroes(Val);
    api.avs_set_to_clip.?(&out, clip);
    api.avs_release_clip.?(clip);
    return out;
}

// --- plugin init ---------------------------------------------------------------

// V9 floor (AviSynth+ 3.7.1+). V8 hosts (3.6, 3.7.0) already have frame
// properties, but the C API calls for them crash inside AviSynth there.
const REQUIRED_INTERFACE_VERSION: c_int = 9;
const REQUIRED_BUGFIX_VERSION: c_int = 0;

// Everything called through `api` above. Loading fails if any is missing
// from the avisynth library; the rest of the table loads as optional.
const required_functions = [_][*:0]const u8{
    "avs_add_function",
    "avs_get_frame_props_rw",
    "avs_get_pitch_p",
    "avs_get_write_ptr_p",
    "avs_new_c_filter",
    "avs_new_video_frame_a",
    "avs_prop_set_data",
    "avs_prop_set_float",
    "avs_prop_set_float_array",
    "avs_prop_set_int",
    "avs_prop_set_int_array",
    "avs_release_clip",
    "avs_release_video_frame",
    "avs_save_string",
    "avs_set_to_clip",
};

// AviSynth+ 3.7.4 and 3.7.5 can mix up C functions registered with a null
// user_data and then run another plugin's function. They compare the bytes of
// the pointer up to the first zero, so its lowest byte must not be zero: the
// second byte of a 2-aligned array has an odd address.
var function_tag: [2]u8 align(2) = @splat(0);

fn pluginInit(env: ?*Env) [*c]const u8 {
    const e = env orelse return "BRAWSource: plugin init requires a script environment";
    api = avs.getApi(e, REQUIRED_INTERFACE_VERSION, REQUIRED_BUGFIX_VERSION, &required_functions) catch
        return avs.getLastError().ptr;
    _ = api.avs_add_function.?(e, "BRAWSource", params_string, &createBRAWSource, &function_tag[1]);
    return "Blackmagic RAW source";
}

export fn avisynth_c_plugin_init(env: ?*Env) callconv(.c) [*c]const u8 {
    return pluginInit(env);
}

export fn avisynth_c_plugin_init2(env: ?*Env) callconv(.c) [*c]const u8 {
    return pluginInit(env);
}
