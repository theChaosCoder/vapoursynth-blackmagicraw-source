//! Synchronous bridge over the SDK's asynchronous job model.
//!
//! Clips share one codec (see shared_codec.zig). Each frame request submits
//! a read job carrying a `Request` as user data; the SDK calls back on its
//! own worker threads:
//!   ReadComplete    -> retain the frame (metadata is harvested later), set
//!                      format/scale, chain the decode+process job (same
//!                      user data)
//!   ProcessComplete -> validate the image, park it (retained image / Metal
//!                      staging blit) in the Request, signal the requester.
//! The REQUESTER thread then finishes the GPU readback, copies the pixels
//! into the destination planes and harvests the frame metadata
//! (finishRequest). The SDK dispatches completion callbacks serially, so any
//! per-frame heavy lifting done inside them caps throughput; deferring the
//! copy and the harvest lets them run in parallel across requesting threads.
//! Callbacks touch only the Request and raw memory — never host APIs.
//! Multiple requests may be in flight concurrently (the SDK decodes FIFO).

const std = @import("std");
pub const api = @import("braw/api.zig");
const strings = @import("braw/strings.zig");
const variant = @import("braw/variant.zig");
const loader = @import("braw/loader.zig");
const cuda = @import("braw/cuda.zig");
const metal = @import("braw/metal.zig");
const opencl = @import("braw/opencl.zig");
const formats = @import("formats.zig");
const meta = @import("meta.zig");
const shared_codec = @import("shared_codec.zig");
const sync = @import("sync.zig");

pub const Scale = enum(u8) {
    full = 1,
    half = 2,
    quarter = 4,
    eighth = 8,

    pub fn toApi(self: Scale) api.ResolutionScale {
        return switch (self) {
            .full => .full,
            .half => .half,
            .quarter => .quarter,
            .eighth => .eighth,
        };
    }

    pub fn fromInt(v: i64) ?Scale {
        return switch (v) {
            1 => .full,
            2 => .half,
            4 => .quarter,
            8 => .eighth,
            else => null,
        };
    }
};

pub const FrameOverrides = struct {
    kelvin: ?u32 = null,
    tint: ?i16 = null,
    exposure: ?f32 = null,
    iso: ?u32 = null,

    pub fn any(self: FrameOverrides) bool {
        return self.kelvin != null or self.tint != null or
            self.exposure != null or self.iso != null;
    }

    const Entry = struct {
        name: []const u8,
        attr: api.FrameProcessingAttribute,
        value: api.Variant,
        fail_stage: []const u8,
    };

    /// Set every override on `fa`. Returns the first one the SDK rejects.
    fn apply(self: FrameOverrides, fa: *api.IBlackmagicRawFrameProcessingAttributes) ?struct { entry: Entry, hr: api.HRESULT } {
        const entries = [_]?Entry{
            if (self.kelvin) |v| .{ .name = "kelvin", .attr = .white_balance_kelvin, .value = api.variantU32(v), .fail_stage = "apply 'kelvin'" } else null,
            if (self.tint) |v| .{ .name = "tint", .attr = .white_balance_tint, .value = api.variantI16(v), .fail_stage = "apply 'tint'" } else null,
            if (self.exposure) |v| .{ .name = "exposure", .attr = .exposure, .value = api.variantF32(v), .fail_stage = "apply 'exposure'" } else null,
            if (self.iso) |v| .{ .name = "iso", .attr = .iso, .value = api.variantU32(v), .fail_stage = "apply 'iso'" } else null,
        };
        for (entries) |maybe| {
            const entry = maybe orelse continue;
            var v = entry.value;
            const hr = fa.v.setFrameAttribute(fa, entry.attr, &v);
            if (hr != api.S_OK) return .{ .entry = entry, .hr = hr };
        }
        return null;
    }
};

pub const ClipOverrides = struct {
    gamma: ?[]const u8 = null,
    gamut: ?[]const u8 = null,
    colorscience: ?u16 = null,
    highlight_recovery: ?bool = null,
    gamut_compression: ?bool = null,
    /// false: switch off the 3D LUT the clip or its sidecar selects.
    lut: bool = true,

    pub fn any(self: ClipOverrides) bool {
        return self.gamma != null or self.gamut != null or self.colorscience != null or
            self.highlight_recovery != null or self.gamut_compression != null or !self.lut;
    }
};

pub const OverrideError = error{
    KelvinOutOfRange,
    TintOutOfRange,
    IsoOutOfRange,
    ExposureInvalid,
    ColorScienceOutOfRange,
};

/// Build FrameOverrides from raw host parameters with range validation —
/// shared by both adapters so limits live in exactly one place. The limits
/// of the clip itself are checked at open (checkFrameOverrides).
pub fn frameOverridesFromParams(kelvin: ?i64, tint: ?i64, exposure: ?f64, iso: ?i64) OverrideError!FrameOverrides {
    var o: FrameOverrides = .{};
    if (kelvin) |v| {
        if (v < 1) return error.KelvinOutOfRange;
        o.kelvin = std.math.cast(u32, v) orelse return error.KelvinOutOfRange;
    }
    if (tint) |v| o.tint = std.math.cast(i16, v) orelse return error.TintOutOfRange;
    if (exposure) |v| {
        if (!std.math.isFinite(v)) return error.ExposureInvalid;
        o.exposure = @floatCast(v);
    }
    if (iso) |v| {
        if (v < 1) return error.IsoOutOfRange;
        o.iso = std.math.cast(u32, v) orelse return error.IsoOutOfRange;
    }
    return o;
}

pub fn clipOverridesFromParams(
    gamma: ?[]const u8,
    gamut: ?[]const u8,
    colorscience: ?i64,
    highlight_recovery: ?bool,
    gamut_compression: ?bool,
    lut: ?bool,
) OverrideError!ClipOverrides {
    var o: ClipOverrides = .{
        .gamma = gamma,
        .gamut = gamut,
        .highlight_recovery = highlight_recovery,
        .gamut_compression = gamut_compression,
        .lut = lut orelse true,
    };
    if (colorscience) |v| o.colorscience = std.math.cast(u16, v) orelse return error.ColorScienceOutOfRange;
    return o;
}

pub const Pipeline = shared_codec.Pipeline;

pub const OpenOptions = struct {
    libpath: ?[]const u8 = null,
    plugin_dir: ?[]const u8 = null,
    threads: u32 = 0,
    pipeline: Pipeline = .cpu,
    /// null = automatic: 16-bit integer, except 32-bit float when the
    /// effective gamma is "Linear" (scene-linear values exceed 1.0 and
    /// would clip in integer formats).
    depth: ?formats.Depth = null,
    scale: Scale = .full,
    collect_all_meta: bool = false,
    /// Return the frame before a dropped one instead of failing.
    repeat_dropped: bool = false,
    frame_overrides: FrameOverrides = .{},
    clip_overrides: ClipOverrides = .{},
};

pub const AudioInfo = struct {
    bit_depth: u32,
    channels: u32,
    sample_rate: u32,
    sample_count: u64, // per channel
};

pub const Info = struct {
    width: u32, // full-resolution clip dimensions
    height: u32,
    out_width: u32, // after resolution scale
    out_height: u32,
    frame_count: u64,
    frame_rate: f32,
    fps: meta.Rational,
    sidecar_attached: bool,
    base_frame_index: u32,
    drop_frame_timecode: bool,
    audio: ?AudioInfo,
    /// CICP codes for the EFFECTIVE gamma/gamut (override, else clip
    /// metadata) when they correspond to a standard; null for the
    /// Blackmagic-native spaces and while a 3D LUT is applied, whose output
    /// space is unknown.
    cicp_transfer: ?i64,
    cicp_primaries: ?i64,
};

/// Clip prop with the sidecar problems reported by the SDK.
pub const sidecar_error_prop = "BRAWSidecarError";
/// Frame prop of a frame returned for a dropped one.
pub const dropped_frame_prop = "BRAWDroppedFrame";

pub const OpenError = error{
    LibraryNotFound,
    OtherLibraryLoaded,
    FactoryFailed,
    CodecFailed,
    UnsupportedRuntime,
    OpenClipFailed,
    InvalidProcessingAttribute,
    GpuUnavailable,
    PipelineUnsupported,
    OutOfMemory,
};

pub const DecodeError = error{
    DroppedFrame,
    DecodeFailed,
    OutOfMemory,
};

/// Render the standard decode-failure message (shared by both adapters,
/// which only differ in the function-name prefix).
pub fn formatDecodeError(
    buf: []u8,
    comptime prefix: []const u8,
    e: DecodeError,
    n: i64,
    fm: *const FrameMeta,
) [:0]const u8 {
    const what = switch (e) {
        error.DroppedFrame => return std.mem.printSentinel(buf, prefix ++ ": the camera dropped frame {d} " ++
            "(repeatdropped=true returns the frame before it)", .{n}, 0) catch prefix ++ ": dropped frame",
        error.OutOfMemory => "out of memory",
        error.DecodeFailed => "decode failed",
    };
    return std.mem.printSentinel(buf, prefix ++ ": {s} for frame {d} ({s}, hr=0x{x})", .{
        what, n, fm.fail_stage, @as(u32, @bitCast(fm.fail_hr)),
    }, 0) catch prefix ++ ": decode failed";
}

/// Result metadata of a single decoded frame. Owned by the caller.
pub const FrameMeta = struct {
    timecode: ?[:0]u8 = null,
    sensor_rate: ?[2]f64 = null,
    props: meta.PropList = .{}, // curated BRAW* names
    props_all: meta.PropList = .{}, // raw keys (collect_all_meta only)
    fail_stage: []const u8 = "",
    fail_hr: api.HRESULT = api.S_OK,

    pub fn deinit(self: *FrameMeta, gpa: std.mem.Allocator) void {
        if (self.timecode) |t| gpa.free(t);
        self.props.deinit(gpa);
        self.props_all.deinit(gpa);
        self.* = .{};
    }
};

/// Read a boolean-ish env var (0/n/f -> false, anything else -> true).
fn envFlag(name: [:0]const u8, default: bool) bool {
    const v = std.c.getenv(name.ptr) orelse return default;
    return switch (v[0]) {
        0 => default,
        '0', 'n', 'N', 'f', 'F' => false,
        else => true,
    };
}

/// Formats the direct DtoH-into-frame path (CUDA and OpenCL) can handle:
/// three equal-size, tightly-packed device planes copied verbatim (no
/// de-interleave, no bit-depth conversion). u16/f16 planar always qualify;
/// f32 planar qualifies unless the destination is f16 (that narrowing needs
/// a CPU pass). The interleaved RGBA formats need a CPU de-interleave, so
/// they keep the staging path.
fn directCopyEligible(fmt: api.ResourceFormat, dst_depth: formats.Depth) bool {
    return switch (fmt) {
        .rgb_u16_planar, .rgb_f16_planar => true,
        .rgb_f32_planar => dst_depth == .f32_,
        else => false,
    };
}

/// Decoded-pixels handoff from cbProcessComplete to the requester thread:
/// whichever fields are set were acquired by the callback and must be
/// released by finishRequest, success or not.
const Pending = struct {
    frame: ?*api.IBlackmagicRawFrame = null, // retained; metadata harvested in finishRequest
    image: ?*api.IBlackmagicRawProcessedImage = null, // retained (CPU + CUDA: owns the source pixels)
    host_src: ?[*]const u8 = null,
    size: u32 = 0,
    cuda_dev: ?usize = null, // CUDA: device pointer of the decoded image
    ocl_mem: ?opencl.Mem = null, // OpenCL: cl_mem of the decoded image (owned by `image`)
    mtl_staging: ?metal.Staging = null,
    mtl_cmdbuf: ?*anyopaque = null, // in-flight blit; finishBlit before touching staging
};

const Request = struct {
    decoder: *Decoder,
    gpa: std.mem.Allocator,
    expected_index: u64,
    dest: ?*const formats.Dest, // null => metadata-probe read (no decode)
    resource_format: api.ResourceFormat,
    scale: api.ResolutionScale,
    collect_all_meta: bool,
    frame_attrs: ?*api.IBlackmagicRawFrameProcessingAttributes = null,

    event: sync.Event = .{},
    hr: api.HRESULT = api.S_OK,
    fail_stage: []const u8 = "",
    dropped: bool = false, // the camera did not record this frame
    oom: bool = false,
    pending: Pending = .{},

    timecode: ?[:0]u8 = null,
    sensor_rate: ?[2]f64 = null,
    props: meta.PropList = .{},
    props_all: meta.PropList = .{},

    fn fail(self: *Request, hr: api.HRESULT, stage: []const u8) void {
        self.hr = hr;
        self.fail_stage = stage;
    }
};

// ---------------------------------------------------------------------------
// Callback implementation (the one COM interface we provide to the SDK)
// ---------------------------------------------------------------------------

/// Holds no state (callbacks find their request through the job). Static, so
/// that a late callback->Release() of the SDK never hits freed memory.
const CallbackShell = extern struct {
    v: *const api.CallbackVTable,
};
var callback_shell: CallbackShell = .{ .v = &callback_vtable };

fn cbQi(_: *anyopaque, _: api.RefIid, out: *?*anyopaque) callconv(.c) api.HRESULT {
    out.* = null;
    return api.E_NOTIMPL;
}

fn cbAddRef(_: *anyopaque) callconv(.c) api.ULONG {
    return 0;
}

fn cbRelease(_: *anyopaque) callconv(.c) api.ULONG {
    return 0;
}

fn cbNoopDtor(_: *anyopaque) callconv(.c) void {}

fn reqFromJob(job: *api.IBlackmagicRawJob) ?*Request {
    return job.userData(Request);
}

fn failAndSignal(req: *Request, hr: api.HRESULT, stage: []const u8) void {
    req.fail(hr, stage);
    releaseFrameAttrs(req);
    req.event.set();
}

fn releaseFrameAttrs(req: *Request) void {
    if (req.frame_attrs) |fa| api.release(fa);
    req.frame_attrs = null;
}

fn cbReadComplete(_: *anyopaque, job: *api.IBlackmagicRawJob, hr: api.HRESULT, frame_opt: ?*api.IBlackmagicRawFrame) callconv(.c) void {
    defer api.release(job);
    const req = reqFromJob(job) orelse return;

    if (hr != api.S_OK) {
        req.dropped = hr == api.E_UNEXPECTED;
        return failAndSignal(req, hr, "read frame");
    }
    const frame = frame_opt orelse
        return failAndSignal(req, api.E_FAIL, "read frame (no frame object)");

    // Defer the metadata harvest (iterator walk, string dups, prop
    // allocations) to the requester thread: these callbacks dispatch
    // serially, so per-frame work here caps decode throughput. The frame is
    // retained and finishRequest harvests + releases it.
    api.addRef(frame);
    req.pending.frame = frame;

    // frame-accuracy invariant: the SDK must hand us exactly the frame we asked for
    var got_index: u64 = 0;
    if (frame.v.getFrameIndex(frame, &got_index) == api.S_OK and got_index != req.expected_index) {
        return failAndSignal(req, api.E_FAIL, "frame index mismatch");
    }

    if (req.dest == null) {
        // metadata probe only
        req.event.set();
        return;
    }

    if (req.scale != .full) {
        const shr = frame.v.setResolutionScale(frame, req.scale);
        if (shr != api.S_OK) return failAndSignal(req, shr, "set resolution scale");
    }
    const fhr = frame.v.setResourceFormat(frame, req.resource_format);
    if (fhr != api.S_OK) return failAndSignal(req, fhr, "set resource format");

    if (req.decoder.frame_overrides.any()) {
        const chr = frame.v.cloneFrameProcessingAttributes(frame, &req.frame_attrs);
        const fa = req.frame_attrs orelse
            return failAndSignal(req, if (chr != api.S_OK) chr else api.E_FAIL, "get frame attributes");
        if (req.decoder.frame_overrides.apply(fa)) |rejected|
            return failAndSignal(req, rejected.hr, rejected.entry.fail_stage);
    }

    var decode_job: ?*api.IBlackmagicRawJob = null;
    const dhr = frame.v.createJobDecodeAndProcessFrame(frame, req.decoder.clip_attrs, req.frame_attrs, &decode_job);
    if (dhr != api.S_OK or decode_job == null) {
        return failAndSignal(req, if (dhr != api.S_OK) dhr else api.E_FAIL, "create decode job");
    }
    const dj = decode_job.?;
    // an unset user data pointer would strand the request forever: the
    // completion callback couldn't find it to signal the event
    const uhr = dj.v.setUserData(dj, req);
    if (uhr != api.S_OK) {
        api.release(dj);
        return failAndSignal(req, uhr, "set decode job user data");
    }
    const shr2 = dj.v.submit(dj);
    if (shr2 != api.S_OK) {
        api.release(dj);
        return failAndSignal(req, shr2, "submit decode job");
    }
}

fn cbProcessComplete(_: *anyopaque, job: *api.IBlackmagicRawJob, hr: api.HRESULT, image_opt: ?*api.IBlackmagicRawProcessedImage) callconv(.c) void {
    const req = reqFromJob(job) orelse {
        api.release(job);
        return;
    };
    defer {
        releaseFrameAttrs(req);
        api.release(job);
        req.event.set();
    }

    if (hr != api.S_OK) {
        req.decoder.codec.failed.store(true, .monotonic);
        req.fail(hr, "decode/process");
        return;
    }
    const image = image_opt orelse {
        req.fail(api.E_FAIL, "decode/process (no image)");
        return;
    };
    const dest = req.dest orelse return;

    var w: u32 = 0;
    var h: u32 = 0;
    _ = image.v.getWidth(image, &w);
    _ = image.v.getHeight(image, &h);
    if (w != dest.width or h != dest.height) {
        req.fail(api.E_FAIL, "unexpected output dimensions");
        return;
    }
    var got_fmt: api.ResourceFormat = @fromBackingInt(@intCast(0));
    _ = image.v.getResourceFormat(image, &got_fmt);
    if (got_fmt != req.resource_format) {
        req.fail(api.E_FAIL, "unexpected resource format");
        return;
    }
    var size_bytes: u32 = 0;
    _ = image.v.getResourceSizeBytes(image, &size_bytes);
    var resource: ?*anyopaque = null;
    if (image.v.getResource(image, &resource) != api.S_OK or resource == null) {
        req.fail(api.E_FAIL, "get resource");
        return;
    }

    // Don't copy here — the SDK dispatches these callbacks serially, so any
    // per-frame heavy lifting (plane copies, PCIe transfers) would cap
    // throughput. Park the pixels in the Request (keeping their owner alive)
    // and let the requester thread do the readback + copy in finishRequest.
    // Metal only enqueues its blit here (cheap) and waits later.
    req.pending.size = size_bytes;
    if (req.decoder.codec.cuda_ctx != null) {
        // Retain the image to keep the device buffer alive and park its
        // pointer; finishRequest either DtoHs the planar planes straight
        // into the frame (direct-eligible formats) or stages through a
        // pooled pinned buffer — both off the serial callback thread.
        api.addRef(image);
        req.pending.image = image;
        req.pending.cuda_dev = @intFromPtr(resource.?);
    } else if (req.decoder.codec.ocl_ctx != null) {
        // Same deal as CUDA: the resource is a cl_mem owned by the image;
        // retain the image and let finishRequest do the readback off the
        // serial callback thread.
        api.addRef(image);
        req.pending.image = image;
        req.pending.ocl_mem = resource.?;
    } else if (req.decoder.codec.metal_queue) |queue| {
        const stg = req.decoder.codec.acquireMetalStaging(size_bytes) catch {
            req.oom = true;
            return;
        };
        req.pending.mtl_staging = stg;
        req.pending.mtl_cmdbuf = metal.beginBlit(queue, resource.?, stg, size_bytes) catch {
            req.fail(api.E_FAIL, "GPU readback (Metal blit)");
            return;
        };
        req.pending.host_src = stg.contents;
    } else {
        // CPU pipeline: the resource is host memory owned by the image;
        // retain the image until the requester has copied the planes.
        api.addRef(image);
        req.pending.image = image;
        req.pending.host_src = @ptrCast(resource.?);
    }
}

// Audio uses IBlackmagicRawClipAudio synchronously; no audio read jobs are submitted.
fn cbReadAudioComplete(_: *anyopaque, _: *api.IBlackmagicRawJob, _: api.HRESULT, _: ?*anyopaque) callconv(.c) void {}
fn cbDecodeComplete(_: *anyopaque, _: *api.IBlackmagicRawJob, _: api.HRESULT) callconv(.c) void {}
fn cbTrimProgress(_: *anyopaque, _: *api.IBlackmagicRawJob, _: f32) callconv(.c) void {}
fn cbTrimComplete(_: *anyopaque, _: *api.IBlackmagicRawJob, _: api.HRESULT) callconv(.c) void {}

/// Collects what the SDK reports about a broken sidecar. It calls back from
/// inside OpenClip, on the thread that opens the clip.
const SidecarReport = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    warnings: usize = 0,

    const max_warnings = 10;
    const Kind = enum { ignored, @"error" };
    threadlocal var active: ?*SidecarReport = null;

    fn add(kind: Kind, file_raw: api.StringRaw, line: u32, info_raw: api.StringRaw) void {
        const self = active orelse return;
        if (kind == .ignored) {
            self.warnings += 1;
            if (self.warnings > max_warnings) return;
        }
        const file = strings.dupe(self.gpa, file_raw, false) catch return;
        defer self.gpa.free(file);
        const info = strings.dupe(self.gpa, info_raw, false) catch return;
        defer self.gpa.free(info);
        self.text.print(self.gpa, "{s}{s}:{d}: {s}: {s}", .{
            if (self.text.items.len > 0) "\n" else "", file, line, @tagName(kind), info,
        }) catch {};
    }

    /// Owned text, null if there was no report.
    fn finish(self: *SidecarReport) std.mem.Allocator.Error!?[:0]u8 {
        if (self.text.items.len == 0) return null;
        if (self.warnings > max_warnings) {
            try self.text.print(self.gpa, "\n{d} more ignored", .{self.warnings - max_warnings});
        }
        return try self.text.toOwnedSliceSentinel(self.gpa, 0);
    }
};

fn cbSidecarWarn(_: *anyopaque, _: *api.IBlackmagicRawClip, file: api.StringRaw, line: u32, info: api.StringRaw) callconv(.c) void {
    SidecarReport.add(.ignored, file, line, info);
}

fn cbSidecarErr(_: *anyopaque, _: *api.IBlackmagicRawClip, file: api.StringRaw, line: u32, info: api.StringRaw) callconv(.c) void {
    SidecarReport.add(.@"error", file, line, info);
}

fn cbPreparePipeline(_: *anyopaque, _: ?*anyopaque, _: api.HRESULT) callconv(.c) void {}

const callback_methods: api.CallbackMethods = .{
    .readComplete = cbReadComplete,
    .readAudioComplete = cbReadAudioComplete,
    .decodeComplete = cbDecodeComplete,
    .processComplete = cbProcessComplete,
    .trimProgress = cbTrimProgress,
    .trimComplete = cbTrimComplete,
    .sidecarMetadataParseWarning = cbSidecarWarn,
    .sidecarMetadataParseError = cbSidecarErr,
    .preparePipelineComplete = cbPreparePipeline,
};

const callback_vtable: api.CallbackVTable = if (api.is_windows) .{
    .unknown = .{ .qi = cbQi, .addRef = cbAddRef, .release = cbRelease },
    .methods = callback_methods,
} else .{
    .unknown = .{ .qi = cbQi, .addRef = cbAddRef, .release = cbRelease },
    .methods = callback_methods,
    .dtor_complete = cbNoopDtor,
    .dtor_deleting = cbNoopDtor,
};

// ---------------------------------------------------------------------------
// Metadata harvesting (called on SDK threads; touches only Request memory)
// ---------------------------------------------------------------------------

/// Walk a metadata iterator: getKey -> Variant -> MetaValue, then hand each
/// entry to `handler`. The handler returns true when it took ownership of
/// the value; otherwise it is freed here. Allocation failures propagate.
fn iterateMetadata(
    lib: *loader.Lib,
    gpa: std.mem.Allocator,
    it: *api.IBlackmagicRawMetadataIterator,
    ctx: anytype,
    comptime handler: fn (@TypeOf(ctx), []const u8, *variant.MetaValue) std.mem.Allocator.Error!bool,
) std.mem.Allocator.Error!void {
    var key_raw: api.StringRaw = null;
    while (it.v.getKey(it, &key_raw) == api.S_OK) {
        defer {
            key_raw = null;
            _ = it.v.next(it);
        }
        // dupe's error set is platform-dependent (UTF-16 decode errors on
        // Windows); only OOM aborts, malformed keys are skipped
        const key = strings.dupe(gpa, key_raw, true) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        defer gpa.free(key);

        var v: api.Variant = .empty;
        variant.variantInit(lib, &v);
        if (it.v.getData(it, &v) != api.S_OK) continue;
        defer variant.variantClear(lib, &v);

        // toMeta's error set is platform-dependent (StringConversionFailed
        // exists only on macOS), so no exhaustive switch here
        var mv = variant.toMeta(gpa, lib, &v) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        errdefer mv.deinit(gpa);
        if (!try handler(ctx, key, &mv)) mv.deinit(gpa);
    }
}

/// Append `mv` to the curated list when the key is known, or (optionally)
/// to the raw list as BRAW_<key>. Returns whether the value was consumed.
fn dispatchMeta(
    gpa: std.mem.Allocator,
    key: []const u8,
    mv: *variant.MetaValue,
    prop_name: ?[]const u8,
    collect_all: bool,
    curated: *meta.PropList,
    all: *meta.PropList,
) std.mem.Allocator.Error!bool {
    if (prop_name) |name| {
        try curated.append(gpa, name, mv.*);
        return true;
    }
    if (collect_all and !meta.isLutData(key)) {
        var namebuf: [128]u8 = undefined;
        const pname = std.fmt.bufPrint(&namebuf, "BRAW_{s}", .{key}) catch key;
        try all.append(gpa, pname, mv.*);
        return true;
    }
    return false;
}

fn frameMetaHandler(req: *Request, key: []const u8, mv: *variant.MetaValue) std.mem.Allocator.Error!bool {
    if (std.mem.eql(u8, key, "sensor_rate")) {
        switch (mv.*) {
            .float_array => |a| if (a.len >= 2) {
                req.sensor_rate = .{ a[0], a[1] };
            },
            .int_array => |a| if (a.len >= 2) {
                req.sensor_rate = .{ @floatFromInt(a[0]), @floatFromInt(a[1]) };
            },
            else => {},
        }
    }
    return dispatchMeta(req.gpa, key, mv, meta.framePropName(key), req.collect_all_meta, &req.props, &req.props_all);
}

/// Sink for the clip-level metadata pass: curated/all props on the decoder
/// plus capture of the viewing gamma/gamut names for depth/CICP resolution.
const ClipMetaCtx = struct {
    dec: *Decoder,
    gamma_buf: [64]u8 = undefined,
    gamma_len: usize = 0,
    gamut_buf: [64]u8 = undefined,
    gamut_len: usize = 0,
};

fn clipMetaHandler(ctx: *ClipMetaCtx, key: []const u8, mv: *variant.MetaValue) std.mem.Allocator.Error!bool {
    switch (mv.*) {
        .string => |s| {
            if (std.mem.eql(u8, key, "viewing_gamma") and s.len <= ctx.gamma_buf.len) {
                @memcpy(ctx.gamma_buf[0..s.len], s);
                ctx.gamma_len = s.len;
            } else if (std.mem.eql(u8, key, "viewing_gamut") and s.len <= ctx.gamut_buf.len) {
                @memcpy(ctx.gamut_buf[0..s.len], s);
                ctx.gamut_len = s.len;
            }
        },
        else => {},
    }
    const dec = ctx.dec;
    return dispatchMeta(dec.gpa, key, mv, meta.clipPropName(key), dec.collect_all_meta, &dec.clip_props, &dec.clip_props_all);
}

fn harvestFrameMeta(req: *Request, frame: *api.IBlackmagicRawFrame) void {
    const gpa = req.gpa;

    var tc_raw: api.StringRaw = null;
    if (frame.v.getTimecode(frame, &tc_raw) == api.S_OK) {
        req.timecode = strings.dupe(gpa, tc_raw, true) catch null;
    }

    var it_opt: ?*api.IBlackmagicRawMetadataIterator = null;
    if (frame.v.getMetadataIterator(frame, &it_opt) != api.S_OK) return;
    const it = it_opt orelse return;
    defer api.release(it);

    iterateMetadata(req.decoder.lib, gpa, it, req, frameMetaHandler) catch {
        req.oom = true;
    };
}

// ---------------------------------------------------------------------------
// Decoder
// ---------------------------------------------------------------------------

const SharedCodec = shared_codec.SharedCodec;

pub const Decoder = struct {
    gpa: std.mem.Allocator,
    lib: *loader.Lib,
    codec: *SharedCodec,
    clip: *api.IBlackmagicRawClip,
    clip_ex: ?*api.IBlackmagicRawClipEx,
    audio_if: ?*api.IBlackmagicRawClipAudio,
    clip_attrs: ?*api.IBlackmagicRawClipProcessingAttributes,
    audio_mutex: sync.Mutex = .{},

    pipeline: Pipeline,
    ocl_direct: bool = true,
    // The SDK's output buffer usually forbids host reads (see opencl.zig).
    // That rejection (CL_INVALID_OPERATION) is deterministic per buffer
    // flags, so it permanently disables the direct path; transient copy
    // failures fall back for the frame and retry, like the CUDA path.
    ocl_direct_broken: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // CUDA-direct: DtoH straight into the VS frame planes, bypassing the
    // pinned staging buffer + CPU plane copy. Toggled by env for A/B.
    cuda_direct: bool = true,
    // Async-stream spike: issue the direct DtoH on a pooled non-blocking stream
    // (instead of the default stream) so it overlaps the SDK's next decode.
    cuda_stream: bool = true,
    // direct-vs-fallback copy counters, shared by the CUDA and OpenCL paths
    // (pipelines are mutually exclusive per decoder)
    gpu_fast: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    gpu_slow: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    depth: formats.Depth,
    scale: Scale,
    resource_format: api.ResourceFormat,
    collect_all_meta: bool,
    repeat_dropped: bool,
    frame_overrides: FrameOverrides,

    info: Info,
    camera_type: [:0]u8,
    clip_props: meta.PropList,
    clip_props_all: meta.PropList,

    /// On open failure, a human-readable detail (e.g. searched paths) is
    /// written to `err_detail` (caller owns and frees).
    pub fn open(
        gpa: std.mem.Allocator,
        path: []const u8,
        opts: OpenOptions,
        err_detail: *?[]u8,
    ) OpenError!*Decoder {
        err_detail.* = null;

        var diag: ?[]u8 = null;
        const lib = loader.acquire(gpa, opts.libpath, opts.plugin_dir, &diag) catch |e| {
            if (diag) |dtext| {
                err_detail.* = (switch (e) {
                    error.OtherLibraryLoaded => std.fmt.allocPrint(gpa, "'libpath' is not the library this process " ++
                        "already uses:\n{s}\nRestart the program to switch.", .{dtext}),
                    error.UnsupportedRuntime => std.fmt.allocPrint(gpa, "Blackmagic RAW 6.0 or newer is required; searched:\n{s}", .{dtext}),
                    else => std.fmt.allocPrint(gpa, "no usable Blackmagic RAW library; searched:\n{s}", .{dtext}),
                }) catch null;
                gpa.free(dtext);
            }
            return e;
        };
        errdefer loader.release(lib);

        const self = try gpa.create(Decoder);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .lib = lib,
            .codec = undefined,
            .clip = undefined,
            .clip_ex = null,
            .audio_if = null,
            .clip_attrs = null,
            .pipeline = opts.pipeline,
            .cuda_direct = envFlag("BRAW_CUDA_DIRECT", true),
            .cuda_stream = envFlag("BRAW_CUDA_STREAM", true),
            .ocl_direct = envFlag("BRAW_OCL_DIRECT", true),
            // provisional when depth is auto; finalized in collectClipInfo
            // once the effective gamma is known
            .depth = opts.depth orelse .u16_,
            .scale = opts.scale,
            .resource_format = formats.resourceFormat(opts.depth orelse .u16_, opts.pipeline != .cpu),
            .collect_all_meta = opts.collect_all_meta,
            .repeat_dropped = opts.repeat_dropped,
            .frame_overrides = opts.frame_overrides,
            .info = undefined,
            .camera_type = @constCast(""),
            .clip_props = .{},
            .clip_props_all = .{},
        };

        self.codec = try SharedCodec.acquire(lib, opts.pipeline, opts.threads, &callback_shell, gpa, err_detail);
        errdefer self.codec.release();

        var path_s = strings.make(gpa, path) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            err_detail.* = gpa.dupe(u8, "the path is not valid UTF-8") catch null;
            return error.OpenClipFailed;
        };
        defer path_s.deinit(gpa);
        var report: SidecarReport = .{ .gpa = gpa };
        defer report.text.deinit(gpa);
        SidecarReport.active = &report;
        const opened = self.codec.openClip(path_s.raw);
        SidecarReport.active = null;
        self.clip = opened catch {
            err_detail.* = std.fmt.allocPrint(gpa, "OpenClip failed for '{s}' (not a .braw file, or unreadable)", .{path}) catch null;
            return error.OpenClipFailed;
        };
        errdefer api.release(self.clip);

        self.clip_ex = api.queryInterface(self.clip, api.IBlackmagicRawClipEx, &api.iid_clip_ex);
        self.audio_if = api.queryInterface(self.clip, api.IBlackmagicRawClipAudio, &api.iid_clip_audio);
        errdefer {
            if (self.clip_attrs) |a| api.release(a);
            if (self.audio_if) |a| api.release(a);
            if (self.clip_ex) |e| api.release(e);
        }

        if (opts.clip_overrides.any()) {
            self.applyClipOverrides(opts.clip_overrides, err_detail) catch |e| return e;
        }

        errdefer {
            if (self.camera_type.len > 0) gpa.free(self.camera_type);
            self.clip_props.deinit(gpa);
            self.clip_props_all.deinit(gpa);
        }
        try self.collectClipInfo(opts, err_detail);
        if (try report.finish()) |text| try self.clip_props.append(gpa, sidecar_error_prop, .{ .string = text });
        return self;
    }

    fn attrRejected(self: *Decoder, err_detail: *?[]u8, name: []const u8) OpenError {
        err_detail.* = std.fmt.allocPrint(
            self.gpa,
            "the SDK rejected the '{s}' override (invalid value for this clip; " ++
                "valid values can be listed with braw-probe or DaVinci Resolve)",
            .{name},
        ) catch null;
        return error.InvalidProcessingAttribute;
    }

    fn setClipAttr(
        self: *Decoder,
        err_detail: *?[]u8,
        ca: *api.IBlackmagicRawClipProcessingAttributes,
        attr: api.ClipProcessingAttribute,
        value: api.Variant,
        name: []const u8,
    ) OpenError!void {
        var v = value;
        if (ca.v.setClipAttribute(ca, attr, &v) != api.S_OK) {
            return self.attrRejected(err_detail, name);
        }
    }

    fn setClipAttrString(
        self: *Decoder,
        err_detail: *?[]u8,
        ca: *api.IBlackmagicRawClipProcessingAttributes,
        attr: api.ClipProcessingAttribute,
        value: []const u8,
        name: []const u8,
    ) OpenError!void {
        var owned = strings.make(self.gpa, value) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return self.attrRejected(err_detail, name);
        };
        defer owned.deinit(self.gpa);
        try self.setClipAttr(err_detail, ca, attr, api.variantString(owned.raw), name);
    }

    fn applyClipOverrides(self: *Decoder, o: ClipOverrides, err_detail: *?[]u8) OpenError!void {
        var ca_opt: ?*api.IBlackmagicRawClipProcessingAttributes = null;
        if (self.clip.v.cloneClipProcessingAttributes(self.clip, &ca_opt) != api.S_OK) {
            return self.attrRejected(err_detail, "clip processing attributes");
        }
        const ca = ca_opt orelse return self.attrRejected(err_detail, "clip processing attributes");
        self.clip_attrs = ca;

        if (o.colorscience) |g| {
            try self.setClipAttr(err_detail, ca, .color_science_gen, api.variantU16(g), "colorscience");
        }
        if (o.gamma) |s| {
            try self.setClipAttrString(err_detail, ca, .gamma, s, "gamma");
        }
        if (o.gamut) |s| {
            try self.setClipAttrString(err_detail, ca, .gamut, s, "gamut");
        }
        if (o.highlight_recovery) |b| {
            try self.setClipAttr(err_detail, ca, .highlight_recovery, api.variantU16(@intFromBool(b)), "highlightrecovery");
        }
        if (o.gamut_compression) |b| {
            try self.setClipAttr(err_detail, ca, .gamut_compression_enable, api.variantU16(@intFromBool(b)), "gamutcompression");
        }
        if (!o.lut) {
            try self.setClipAttrString(err_detail, ca, .post_3dlut_mode, "Disabled", "lut");
        }
    }

    /// Read one effective clip processing attribute: the overrides, or the
    /// as-shot/sidecar defaults decode uses without them. `.empty` when the
    /// SDK has no value. Caller frees the result.
    fn readClipAttr(self: *Decoder, attr: api.ClipProcessingAttribute) std.mem.Allocator.Error!variant.MetaValue {
        var ca_opt = self.clip_attrs;
        const owned = ca_opt == null;
        if (owned and self.clip.v.cloneClipProcessingAttributes(self.clip, &ca_opt) != api.S_OK) return .empty;
        const ca = ca_opt orelse return .empty;
        defer if (owned) api.release(ca);

        var v: api.Variant = .empty;
        variant.variantInit(self.lib, &v);
        defer variant.variantClear(self.lib, &v);
        if (ca.v.getClipAttribute(ca, attr, &v) != api.S_OK) return .empty;
        return variant.toMeta(self.gpa, self.lib, &v) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return .empty;
        };
    }

    /// These SDK 6 flags are processing attributes, not metadata iterator
    /// entries. Missing/unsupported ones must not look like a known 0.
    fn collectLensCorrectionProps(self: *Decoder) std.mem.Allocator.Error!void {
        const attrs = [_]struct { attr: api.ClipProcessingAttribute, prop: []const u8 }{
            .{ .attr = .lens_shading_enable, .prop = "BRAWLensShadingEnabled" },
            .{ .attr = .lens_distortion_correction_enable, .prop = "BRAWLensDistortionCorrectionEnabled" },
            .{ .attr = .lens_chromatic_aberration_correction_enable, .prop = "BRAWLensChromaticAberrationCorrectionEnabled" },
        };
        for (attrs) |entry| {
            var mv = try self.readClipAttr(entry.attr);
            defer mv.deinit(self.gpa);
            switch (mv) {
                .int => |enabled| try self.clip_props.append(self.gpa, entry.prop, .{ .int = @intFromBool(enabled != 0) }),
                else => {},
            }
        }
    }

    /// Whether the SDK applies a 3D LUT ("Embedded" or "Sidecar") on top of
    /// the selected gamma and gamut.
    fn lutActive(self: *Decoder) std.mem.Allocator.Error!bool {
        var mode = try self.readClipAttr(.post_3dlut_mode);
        defer mode.deinit(self.gpa);
        const name = switch (mode) {
            .string => |s| s,
            else => return false,
        };
        // A sidecar can select a LUT that does not exist. Its size is missing.
        const size_attr: api.ClipProcessingAttribute = if (std.mem.eql(u8, name, "Embedded"))
            .embedded_3dlut_size
        else if (std.mem.eql(u8, name, "Sidecar"))
            .sidecar_3dlut_size
        else
            return false;
        var size = try self.readClipAttr(size_attr);
        defer size.deinit(self.gpa);
        return switch (size) {
            .int => |n| n > 0,
            else => false,
        };
    }

    /// Let frame 0 check the frame overrides, so that a bad value fails at open
    /// and the message names the valid ones.
    fn checkFrameOverrides(self: *Decoder, frame: *api.IBlackmagicRawFrame, err_detail: *?[]u8) error{InvalidProcessingAttribute}!void {
        if (!self.frame_overrides.any()) return;
        var fa_opt: ?*api.IBlackmagicRawFrameProcessingAttributes = null;
        _ = frame.v.cloneFrameProcessingAttributes(frame, &fa_opt);
        const fa = fa_opt orelse return;
        defer api.release(fa);
        const rejected = self.frame_overrides.apply(fa) orelse return;
        err_detail.* = self.describeRejected(fa, rejected.entry) catch null;
        return error.InvalidProcessingAttribute;
    }

    fn describeRejected(self: *Decoder, fa: *api.IBlackmagicRawFrameProcessingAttributes, entry: FrameOverrides.Entry) ![]u8 {
        const gpa = self.gpa;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        if (entry.attr == .iso) {
            // GetISOList has only the values for the gain of the recording, but
            // the SDK accepts more. So try every value.
            for (1..102_401) |iso| {
                var v = api.variantU32(@intCast(iso));
                if (fa.v.setFrameAttribute(fa, .iso, &v) != api.S_OK) continue;
                try text.print(gpa, "{s} {d}", .{ if (text.items.len == 0) "'iso' must be one of" else ",", iso });
            }
            if (text.items.len > 0) try text.appendSlice(gpa, " for this clip");
        } else {
            var read_only = api.FALSE;
            var min: api.Variant = .empty;
            var max: api.Variant = .empty;
            variant.variantInit(self.lib, &min);
            defer variant.variantClear(self.lib, &min);
            variant.variantInit(self.lib, &max);
            defer variant.variantClear(self.lib, &max);
            if (fa.v.getFrameAttributeRange(fa, entry.attr, &min, &max, &read_only) == api.S_OK) {
                var lo = try variant.toMeta(gpa, self.lib, &min);
                defer lo.deinit(gpa);
                var hi = try variant.toMeta(gpa, self.lib, &max);
                defer hi.deinit(gpa);
                try text.print(gpa, "'{s}' must be between {f} and {f} for this clip", .{ entry.name, lo, hi });
            }
        }
        if (text.items.len == 0) try text.print(gpa, "the SDK rejected '{s}'", .{entry.name});
        return text.toOwnedSlice(gpa);
    }

    fn collectClipInfo(self: *Decoder, opts: OpenOptions, err_detail: *?[]u8) OpenError!void {
        const gpa = self.gpa;
        const clip = self.clip;

        var w: u32 = 0;
        var h: u32 = 0;
        var rate: f32 = 0;
        var count: u64 = 0;
        _ = clip.v.getWidth(clip, &w);
        _ = clip.v.getHeight(clip, &h);
        _ = clip.v.getFrameRate(clip, &rate);
        _ = clip.v.getFrameCount(clip, &count);
        // failed getters leave their out-params at 0; a 0x0 clip would ripple
        // NaNs/div-by-zero through geometry and frame allocation downstream
        if (w == 0 or h == 0) return error.OpenClipFailed;

        var camera_raw: api.StringRaw = null;
        if (clip.v.getCameraType(clip, &camera_raw) == api.S_OK) {
            self.camera_type = strings.dupe(gpa, camera_raw, true) catch return error.OutOfMemory;
        }

        var sidecar = api.FALSE;
        _ = clip.v.getSidecarFileAttached(clip, &sidecar);

        var base_frame: u32 = 0;
        var drop = api.FALSE;
        if (self.clip_ex) |ex| {
            _ = ex.v.queryTimecodeInfo(ex, &base_frame, &drop);
        }

        // clip-level metadata
        var clip_ctx: ClipMetaCtx = .{ .dec = self };
        var it_opt: ?*api.IBlackmagicRawMetadataIterator = null;
        if (clip.v.getMetadataIterator(clip, &it_opt) == api.S_OK) {
            if (it_opt) |it| {
                defer api.release(it);
                try iterateMetadata(self.lib, gpa, it, &clip_ctx, clipMetaHandler);
            }
        }
        const gamma_buf = clip_ctx.gamma_buf;
        const gamma_len = clip_ctx.gamma_len;
        const gamut_buf = clip_ctx.gamut_buf;
        const gamut_len = clip_ctx.gamut_len;

        try self.collectLensCorrectionProps();

        // metadata-probe frame 0 for the sensor_rate rational; it can be a
        // dropped frame, so a failed read is not an error
        var probe_meta: FrameMeta = .{};
        defer probe_meta.deinit(gpa);
        var sensor: ?[2]f64 = null;
        if (count > 0) {
            if (self.probeFrame(0, &probe_meta, err_detail)) {
                sensor = probe_meta.sensor_rate;
            } else |e| if (e == error.InvalidProcessingAttribute) return error.InvalidProcessingAttribute;
        }

        // output dimensions under resolution scale
        var out_w = w;
        var out_h = h;
        if (opts.scale != .full) {
            if (api.queryInterface(self.clip, api.IBlackmagicRawClipResolutions, &api.iid_clip_resolutions)) |res| {
                defer api.release(res);
                var rw: u32 = 0;
                var rh: u32 = 0;
                if (res.v.getClosestResolutionForScale(res, opts.scale.toApi(), &rw, &rh) == api.S_OK and rw > 0 and rh > 0) {
                    out_w = rw;
                    out_h = rh;
                } else {
                    const div: u32 = @backingInt(opts.scale);
                    out_w = (w + div - 1) / div;
                    out_h = (h + div - 1) / div;
                }
            } else {
                const div: u32 = @backingInt(opts.scale);
                out_w = (w + div - 1) / div;
                out_h = (h + div - 1) / div;
            }
        }

        var audio_info: ?AudioInfo = null;
        if (self.audio_if) |au| {
            var bits: u32 = 0;
            var ch: u32 = 0;
            var sr: u32 = 0;
            var sc: u64 = 0;
            _ = au.v.getAudioBitDepth(au, &bits);
            _ = au.v.getAudioChannelCount(au, &ch);
            _ = au.v.getAudioSampleRate(au, &sr);
            _ = au.v.getAudioSampleCount(au, &sc);
            if (ch > 0 and sr > 0 and sc > 0 and bits > 0) {
                audio_info = .{ .bit_depth = bits, .channels = ch, .sample_rate = sr, .sample_count = sc };
            }
        }

        const eff_gamma: []const u8 = opts.clip_overrides.gamma orelse gamma_buf[0..gamma_len];
        const eff_gamut: []const u8 = opts.clip_overrides.gamut orelse gamut_buf[0..gamut_len];
        const lut = try self.lutActive();

        // automatic depth: 16-bit int, except scene-linear -> 32-bit float
        if (opts.depth == null) {
            self.depth = if (std.mem.eql(u8, eff_gamma, "Linear")) .f32_ else .u16_;
            self.resource_format = formats.resourceFormat(self.depth, self.pipeline != .cpu);
        }

        self.info = .{
            .width = w,
            .height = h,
            .out_width = out_w,
            .out_height = out_h,
            .frame_count = count,
            .frame_rate = rate,
            .fps = meta.rationalizeFps(rate, sensor),
            .sidecar_attached = api.isTrue(sidecar),
            .base_frame_index = base_frame,
            .drop_frame_timecode = api.isTrue(drop),
            .audio = audio_info,
            .cicp_transfer = if (lut) null else meta.cicpTransferFromGamma(eff_gamma),
            .cicp_primaries = if (lut) null else meta.cicpPrimariesFromGamut(eff_gamut),
        };
    }

    fn printDirectStats(self: *const Decoder, comptime label: []const u8) void {
        const fast = self.gpu_fast.load(.monotonic);
        const slow = self.gpu_slow.load(.monotonic);
        if (fast + slow == 0) return;
        std.debug.print("[" ++ label ++ "-direct] fast={d} fallback={d} ({d:.1}% fast)\n", .{
            fast, slow, 100.0 * @as(f64, @floatFromInt(fast)) / @as(f64, @floatFromInt(fast + slow)),
        });
    }

    pub fn close(self: *Decoder) void {
        const gpa = self.gpa;
        if (self.clip_attrs) |a| api.release(a);
        if (self.audio_if) |a| api.release(a);
        if (self.clip_ex) |e| api.release(e);
        api.release(self.clip);
        if (self.pipeline == .cuda and self.cuda_direct and envFlag("BRAW_CUDA_STATS", false)) self.printDirectStats("cuda");
        if (self.pipeline == .opencl and self.ocl_direct and envFlag("BRAW_OCL_STATS", false)) self.printDirectStats("ocl");
        self.codec.release();
        loader.release(self.lib);
        if (self.camera_type.len > 0) gpa.free(self.camera_type);
        self.clip_props.deinit(gpa);
        self.clip_props_all.deinit(gpa);
        gpa.destroy(self);
    }

    /// Submit the read job for frame `n`. `req` gets the result, also if the
    /// job cannot be submitted.
    fn submitRead(self: *Decoder, n: u64, req: *Request) void {
        self.codec.submit_mutex.lock();
        defer self.codec.submit_mutex.unlock();
        var job_opt: ?*api.IBlackmagicRawJob = null;
        const chr = self.clip.v.createJobReadFrame(self.clip, n, &job_opt);
        if (chr != api.S_OK or job_opt == null) {
            return failAndSignal(req, if (chr != api.S_OK) chr else api.E_FAIL, "create read job");
        }
        const job = job_opt.?;
        // without user data the callback can't find the request and the
        // event would never be signaled (permanent hang)
        const uhr = job.v.setUserData(job, req);
        if (uhr != api.S_OK) {
            api.release(job);
            return failAndSignal(req, uhr, "set read job user data");
        }
        const shr = job.v.submit(job);
        if (shr != api.S_OK) {
            api.release(job);
            return failAndSignal(req, shr, "submit read job");
        }
    }

    /// Requester-side completion: finish the GPU readback, copy the decoded
    /// planes into the destination, and release whatever cbProcessComplete
    /// parked in `req.pending` — also on failure paths, so it must run for
    /// every awaited request.
    fn finishRequest(self: *Decoder, req: *Request) void {
        const p = &req.pending;
        defer {
            if (p.frame) |fr| api.release(fr);
            if (p.mtl_staging) |s| self.codec.releaseMetalStaging(s);
            if (p.image) |img| api.release(img);
            p.* = .{};
        }
        // Always drain an in-flight blit before the staging buffer can be
        // pooled again, even when the request already failed.
        if (p.mtl_cmdbuf) |cb| {
            p.mtl_cmdbuf = null;
            metal.finishBlit(cb) catch {
                if (req.hr == api.S_OK) req.fail(api.E_FAIL, "GPU readback (Metal blit)");
                return;
            };
        }
        if (req.hr != api.S_OK or req.oom) return;
        // Deferred metadata harvest (see cbReadComplete): walk the retained
        // frame's metadata here, in parallel across requester threads.
        if (p.frame) |fr| harvestFrameMeta(req, fr);
        const dest = req.dest orelse return;

        // CUDA: either DtoH each already-planar device plane straight into
        // the frame plane (no staging buffer, no CPU copy), or stage through
        // a pinned buffer for formats that need CPU conversion.
        // Direct paths derive their device plane geometry from the resource
        // size, so they additionally require the size to be EXACTLY the
        // tightly-packed layout — a padded buffer silently lands misaligned
        // planes. The staging paths read the expected layout from the front
        // (copyImage tolerates trailing slack), so they stay the fallback.
        const size_exact = req.pending.size ==
            formats.expectedSizeBytes(req.resource_format, dest.width, dest.height);

        if (p.cuda_dev) |dev| {
            if (self.cuda_direct and size_exact and directCopyEligible(req.resource_format, self.depth)) {
                self.copyCudaPlanesDirect(req, dest, dev);
            } else {
                self.cudaStagingCopy(req, dest, dev);
            }
            return;
        }

        // OpenCL: same split as CUDA — ReadBufferRect straight into the
        // frame planes for the planar formats, pinned staging otherwise.
        if (p.ocl_mem) |mem| {
            if (self.ocl_direct and size_exact and !self.ocl_direct_broken.load(.monotonic) and
                directCopyEligible(req.resource_format, self.depth))
            {
                self.copyOclPlanesDirect(req, dest, mem);
            } else {
                self.oclStagingCopy(req, dest, mem);
            }
            return;
        }

        const src = p.host_src orelse return;

        formats.copyImage(req.resource_format, src, p.size, dest, self.depth) catch |e| {
            req.fail(api.E_FAIL, switch (e) {
                error.SizeMismatch => "resource size mismatch (padded buffer?)",
                error.UnsupportedFormat => "unsupported resource format",
            });
        };
    }

    /// DtoH the three tightly-packed device planes into the VS frame planes.
    /// The planes are not page-locked: the host frees and recycles them, and
    /// a stale registration sends the copy to the wrong memory. Device plane
    /// size is derived from the resource size (3 equal planes), so this is
    /// bit-depth agnostic.
    fn copyCudaPlanesDirect(self: *Decoder, req: *Request, dest: *const formats.Dest, dev: usize) void {
        const ctx = if (self.codec.cuda_ctx) |*c| c else return;
        const plane_bytes: usize = @as(usize, req.pending.size) / 3;
        const wbytes = plane_bytes / dest.height;
        var planes: [3]cuda.PlaneCopy = undefined;
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            const dp = dest.planes[i] orelse {
                req.fail(api.E_FAIL, "missing destination plane");
                return;
            };
            planes[i] = .{
                .dst = dp,
                .dst_pitch = dest.strides[i],
                .device_ptr = dev + i * plane_bytes,
                .width_bytes = wbytes,
                .height = dest.height,
            };
        }
        // On any failure fall back to the pinned-staging path for this frame.
        //
        // Default stream serializes the transfer against the SDK's decode; a
        // pooled non-blocking stream lets them overlap. copyPlanesDtoHAsync
        // waits internally, so the stream carries no in-flight work once it
        // returns and is safe to recycle.
        const copy_result = if (self.cuda_stream) blk: {
            const stream = self.codec.acquireStream() orelse break :blk ctx.copyPlanesDtoH(&planes);
            defer self.codec.releaseStream(stream);
            break :blk ctx.copyPlanesDtoHAsync(&planes, stream);
        } else ctx.copyPlanesDtoH(&planes);
        copy_result catch {
            _ = self.gpu_slow.fetchAdd(1, .monotonic);
            self.cudaStagingCopy(req, dest, dev);
            return;
        };
        _ = self.gpu_fast.fetchAdd(1, .monotonic);
    }

    /// Staging path: DtoH into a pooled pinned buffer (async on a pooled
    /// stream when enabled, so it overlaps the SDK's decode work), then CPU
    /// plane copy/de-interleave. Serves the formats the direct path can't
    /// handle and any frame whose direct cuMemcpy2D failed.
    fn cudaStagingCopy(self: *Decoder, req: *Request, dest: *const formats.Dest, dev: usize) void {
        const ctx = if (self.codec.cuda_ctx) |*c| c else return;
        const size = req.pending.size;
        const buf = self.codec.acquirePinned(size) catch {
            req.oom = true;
            return;
        };
        defer self.codec.releasePinned(buf);
        const copy_result = if (self.cuda_stream) blk: {
            const stream = self.codec.acquireStream() orelse break :blk ctx.readback(buf.ptr, dev, size);
            defer self.codec.releaseStream(stream);
            break :blk ctx.readbackAsync(buf.ptr, dev, size, stream);
        } else ctx.readback(buf.ptr, dev, size);
        copy_result catch {
            req.fail(api.E_FAIL, "GPU readback (cuMemcpyDtoH)");
            return;
        };
        formats.copyImage(req.resource_format, buf.ptr, size, dest, self.depth) catch |e| {
            req.fail(api.E_FAIL, switch (e) {
                error.SizeMismatch => "resource size mismatch (padded buffer?)",
                error.UnsupportedFormat => "unsupported resource format",
            });
        };
    }

    /// Read the three tightly-packed device planes straight into the frame
    /// planes via clEnqueueReadBufferRect on a pooled readback queue — no
    /// staging buffer, no CPU copy. The destination is not page-locked
    /// (OpenCL has no host-register API), but skipping the CPU plane copy
    /// still wins; falls back to the pinned-staging path on any failure.
    /// HostAccessForbidden (deterministic per buffer flags) disables the
    /// direct path for the rest of the decoder's life; other failures
    /// retry next frame like the CUDA path.
    fn copyOclPlanesDirect(self: *Decoder, req: *Request, dest: *const formats.Dest, mem: opencl.Mem) void {
        const ctx = if (self.codec.ocl_ctx) |*c| c else return;
        const layout = opencl.planarLayout(req.pending.size, dest.height) orelse {
            // padded/misreported buffer: rect addressing would misalign
            self.oclStagingCopy(req, dest, mem);
            return;
        };
        var planes: [3]opencl.PlaneCopy = undefined;
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            const dp = dest.planes[i] orelse {
                req.fail(api.E_FAIL, "missing destination plane");
                return;
            };
            planes[i] = .{
                .dst = dp,
                .dst_pitch = dest.strides[i],
                .origin_y = i * dest.height,
                .width_bytes = layout.width_bytes,
                .height = dest.height,
            };
        }
        // release (or on QueueBroken destroy) the queue before the staging
        // fallback borrows its own
        const copy_result = blk: {
            const queue = self.codec.acquireOclQueue() orelse ctx.service_queue;
            const r = ctx.copyPlanesToHost(queue, mem, &planes);
            if (queue != ctx.service_queue) {
                const broken = if (r) |_| false else |e| e == error.QueueBroken;
                if (broken) ctx.destroyQueue(queue) else self.codec.releaseOclQueue(queue);
            }
            break :blk r;
        };
        copy_result catch |e| {
            _ = self.gpu_slow.fetchAdd(1, .monotonic);
            if (e == error.HostAccessForbidden) self.ocl_direct_broken.store(true, .monotonic);
            if (e == error.QueueBroken) {
                // commands may still be writing the frame planes; the device
                // is effectively lost — fail instead of racing a fallback
                req.fail(api.E_FAIL, "GPU readback (OpenCL queue broken)");
                return;
            }
            self.oclStagingCopy(req, dest, mem);
            return;
        };
        _ = self.gpu_fast.fetchAdd(1, .monotonic);
    }

    /// Staging path: device-side clEnqueueCopyBuffer into a pooled pinned
    /// buffer (the SDK's buffer forbids host reads), blocking map, CPU plane
    /// copy/de-interleave, unmap. All on a pooled queue so the copy overlaps
    /// the SDK's decode work on its own queue.
    fn oclStagingCopy(self: *Decoder, req: *Request, dest: *const formats.Dest, mem: opencl.Mem) void {
        const ctx = if (self.codec.ocl_ctx) |*c| c else return;
        const size = req.pending.size;
        const stg = self.codec.acquireOclStaging(size) catch {
            req.oom = true;
            return;
        };
        const queue = self.codec.acquireOclQueue() orelse ctx.service_queue;
        // QueueBroken means the queue may still hold in-flight work touching
        // the staging buffer — destroy both instead of pooling them.
        var broken = false;
        defer {
            if (broken) {
                if (queue != ctx.service_queue) ctx.destroyQueue(queue);
                ctx.destroyStaging(stg);
            } else {
                if (queue != ctx.service_queue) self.codec.releaseOclQueue(queue);
                self.codec.releaseOclStaging(stg);
            }
        }
        const src = ctx.stageAndMap(queue, mem, stg, size) catch |e| {
            broken = (e == error.QueueBroken);
            req.fail(api.E_FAIL, "GPU readback (clEnqueueCopyBuffer/Map)");
            return;
        };
        defer ctx.unmapStaging(queue, stg, src) catch {
            broken = true;
        };
        formats.copyImage(req.resource_format, src, size, dest, self.depth) catch |e| {
            req.fail(api.E_FAIL, switch (e) {
                error.SizeMismatch => "resource size mismatch (padded buffer?)",
                error.UnsupportedFormat => "unsupported resource format",
            });
        };
    }

    /// Read frame `n` without decoding it: its metadata, and whether it accepts
    /// the frame overrides.
    fn probeFrame(self: *Decoder, n: u64, out: *FrameMeta, err_detail: *?[]u8) (DecodeError || error{InvalidProcessingAttribute})!void {
        var req = Request{
            .decoder = self,
            .gpa = self.gpa,
            .expected_index = n,
            .dest = null,
            .resource_format = self.resource_format,
            .scale = self.scale.toApi(),
            .collect_all_meta = false,
        };
        self.submitRead(n, &req);
        req.event.wait();
        const overrides = if (req.hr == api.S_OK) self.checkFrameOverrides(req.pending.frame.?, err_detail) else {};
        self.finishRequest(&req);
        moveReqMeta(&req, out);
        try overrides;
        if (req.oom) return error.OutOfMemory;
        if (req.hr != api.S_OK) return error.DecodeFailed;
    }

    /// Decode frame `n` into `dest` (plane pointers/strides prepared by the
    /// adapter). Frame metadata lands in `out`, which must be empty. For a
    /// dropped frame both can come from the frame before it.
    pub fn decodeFrame(self: *Decoder, n: u64, dest: *const formats.Dest, out: *FrameMeta) DecodeError!void {
        // Scaled images are smaller, and their speed drops with only 4.
        const slots: usize = if (self.pipeline == .cpu) 0 else if (self.scale == .full) 2 else 1;
        self.codec.gpu_slots.acquire(slots);
        defer self.codec.gpu_slots.release(slots);
        var source = n;
        while (true) {
            if (self.decodeRecorded(source, dest, out)) break else |e| {
                if (e != error.DroppedFrame or !self.repeat_dropped or source == 0) return e;
            }
            source -= 1;
        }
        if (source != n) try out.props.append(self.gpa, dropped_frame_prop, .{ .int = 1 });
    }

    fn decodeRecorded(self: *Decoder, n: u64, dest: *const formats.Dest, out: *FrameMeta) DecodeError!void {
        var req = Request{
            .decoder = self,
            .gpa = self.gpa,
            .expected_index = n,
            .dest = dest,
            .resource_format = self.resource_format,
            .scale = self.scale.toApi(),
            .collect_all_meta = self.collect_all_meta,
        };
        self.submitRead(n, &req);
        req.event.wait();
        self.finishRequest(&req);
        moveReqMeta(&req, out);
        out.fail_stage = req.fail_stage;
        out.fail_hr = req.hr;
        if (req.oom) return error.OutOfMemory;
        if (req.dropped) return error.DroppedFrame;
        if (req.hr == api.E_OUTOFMEMORY) return error.OutOfMemory;
        if (req.hr != api.S_OK) return error.DecodeFailed;
    }

    /// List the valid values for a string-valued clip processing attribute
    /// (gamma/gamut). Caller owns the returned list.
    pub fn listClipAttribute(self: *Decoder, attr: api.ClipProcessingAttribute, gpa: std.mem.Allocator) ![][:0]u8 {
        var ca_opt: ?*api.IBlackmagicRawClipProcessingAttributes = self.clip_attrs;
        var owned_ca = false;
        if (ca_opt == null) {
            if (self.clip.v.cloneClipProcessingAttributes(self.clip, &ca_opt) != api.S_OK) return error.AttrFailed;
            owned_ca = true;
        }
        const ca = ca_opt orelse return error.AttrFailed;
        defer if (owned_ca) api.release(ca);

        var count: u32 = 0;
        var read_only = api.FALSE;
        if (ca.v.getClipAttributeList(ca, attr, null, &count, &read_only) != api.S_OK) return error.AttrFailed;
        if (count == 0) return try gpa.alloc([:0]u8, 0);

        const variants = try gpa.alloc(api.Variant, count);
        defer gpa.free(variants);
        for (variants) |*v| {
            v.* = .empty;
            variant.variantInit(self.lib, v);
        }
        if (ca.v.getClipAttributeList(ca, attr, variants.ptr, &count, &read_only) != api.S_OK) return error.AttrFailed;
        defer for (variants) |*v| variant.variantClear(self.lib, v);

        var list: std.ArrayList([:0]u8) = .empty;
        errdefer {
            for (list.items) |s| gpa.free(s);
            list.deinit(gpa);
        }
        for (variants[0..count]) |*v| {
            var mv = try variant.toMeta(gpa, self.lib, v);
            defer mv.deinit(gpa);
            switch (mv) {
                .string => |s| try list.append(gpa, try gpa.dupeSentinel(u8, s, 0)),
                .int => |i| {
                    const s = try std.fmt.allocPrintSentinel(gpa, "{d}", .{i}, 0);
                    try list.append(gpa, s);
                },
                else => {},
            }
        }
        return try list.toOwnedSlice(gpa);
    }

    /// Read packed interleaved PCM starting at `start_sample` (per-channel
    /// index). Returns samples/bytes read. Thread-safe.
    pub fn readAudio(self: *Decoder, start_sample: i64, buf: []u8, max_samples: u32) DecodeError!struct { samples: u32, bytes: u32 } {
        const au = self.audio_if orelse return error.DecodeFailed;
        self.audio_mutex.lock();
        defer self.audio_mutex.unlock();
        var samples_read: u32 = 0;
        var bytes_read: u32 = 0;
        const hr = au.v.getAudioSamples(au, start_sample, buf.ptr, @intCast(buf.len), max_samples, &samples_read, &bytes_read);
        if (hr != api.S_OK) return error.DecodeFailed;
        return .{ .samples = samples_read, .bytes = bytes_read };
    }
};

fn moveReqMeta(req: *Request, out: *FrameMeta) void {
    out.timecode = req.timecode;
    out.sensor_rate = req.sensor_rate;
    out.props = req.props;
    out.props_all = req.props_all;
    req.timecode = null;
    req.props = .{};
    req.props_all = .{};
}

test {
    _ = @import("braw/api.zig");
    _ = @import("braw/opencl.zig");
}

test "directCopyEligible: verbatim planar copies only" {
    // planar formats copy verbatim
    try std.testing.expect(directCopyEligible(.rgb_u16_planar, .u16_));
    try std.testing.expect(directCopyEligible(.rgb_f16_planar, .f16));
    try std.testing.expect(directCopyEligible(.rgb_f32_planar, .f32_));
    // f32 -> f16 narrowing needs a CPU pass
    try std.testing.expect(!directCopyEligible(.rgb_f32_planar, .f16));
    // interleaved formats need a CPU de-interleave
    try std.testing.expect(!directCopyEligible(.rgba_u8, .u8_));
    try std.testing.expect(!directCopyEligible(.rgba_f16, .f16));
    try std.testing.expect(!directCopyEligible(.rgb_u16, .u16_));
}
