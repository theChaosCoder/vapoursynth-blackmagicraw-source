//! One SDK codec for all open clips with the same pipeline and thread count.
//!
//! Every codec keeps its own frame buffers and 13 to 20 threads, on a GPU also
//! its own context. With one codec per clip, scripts with many clips ran out
//! of memory. The SDK decodes the jobs of all clips in order of submission.
//! Its jobs keep their clip alive, so a clip can be closed at any time.

const std = @import("std");
const api = @import("braw/api.zig");
const loader = @import("braw/loader.zig");
const cuda = @import("braw/cuda.zig");
const metal = @import("braw/metal.zig");
const opencl = @import("braw/opencl.zig");
const sync = @import("sync.zig");

/// A codec can outlive the decoder that created it.
const process_gpa = std.heap.c_allocator;

pub const Pipeline = enum {
    cpu,
    cuda, // NVIDIA (Linux/Windows)
    metal, // Apple GPU (macOS)
    opencl, // any OpenCL GPU (AMD/Intel/NVIDIA)

    pub fn parse(s: []const u8) ?Pipeline {
        if (std.ascii.eqlIgnoreCase(s, "cpu")) return .cpu;
        if (std.ascii.eqlIgnoreCase(s, "cuda")) return .cuda;
        if (std.ascii.eqlIgnoreCase(s, "metal")) return .metal;
        if (std.ascii.eqlIgnoreCase(s, "opencl")) return .opencl;
        return null;
    }
};

pub const Error = error{
    FactoryFailed,
    CodecFailed,
    UnsupportedRuntime,
    GpuUnavailable,
    PipelineUnsupported,
    OutOfMemory,
};

var registry: ?*SharedCodec = null;
var registry_mutex: sync.Mutex = .{};

pub const SharedCodec = struct {
    next: ?*SharedCodec = null,
    refs: usize = 1,
    pipeline: Pipeline,
    threads: u32,

    factory: *api.IBlackmagicRawFactory,
    codec: *api.IBlackmagicRaw,
    submit_mutex: sync.Mutex = .{},
    // A decode job failed. FlushJobs may then wait forever, and new clips get
    // a new codec.
    failed: std.atomic.Value(bool) = .init(false),

    // GPU pipeline state. CUDA: context + a pool of pinned host staging
    // buffers for the device->host readback (pinned alloc per frame is slow).
    // Metal: the SDK pipeline device, whose MTLCommandQueue drives the blit
    // readback into a pool of managed staging MTLBuffers (a full-res frame
    // is tens of MB; allocating one per frame is slow).
    // OpenCL: the SDK pipeline device's cl_context, plus pools of readback
    // queues (transfers must not ride the SDK's in-order decode queue) and
    // pinned staging buffers.
    cuda_ctx: ?cuda.Context = null,
    metal_device: ?*api.IBlackmagicRawPipelineDevice = null,
    metal_queue: ?*anyopaque = null,
    ocl_ctx: ?opencl.Context = null,
    ocl_device: ?*api.IBlackmagicRawPipelineDevice = null,
    pinned_pool: std.ArrayList([]u8) = .empty,
    stream_pool: std.ArrayList(cuda.Stream) = .empty,
    metal_pool: std.ArrayList(metal.Staging) = .empty,
    ocl_pool: std.ArrayList(opencl.Staging) = .empty,
    ocl_queue_pool: std.ArrayList(opencl.Queue) = .empty,
    pool_mutex: sync.Mutex = .{},
    // Caps the decoded images held in GPU memory: 4 at full resolution (two
    // slots each) or 8 scaled ones. The host may call from every hardware
    // thread, but with one clip more frames in flight only cost memory.
    gpu_slots: sync.Semaphore = .{ .permits = 8 },

    /// The open codec with these settings, or a new one. `callback` must stay
    /// valid for the whole process. On failure `err_detail` may receive a
    /// reason, allocated with `gpa`.
    pub fn acquire(
        lib: *loader.Lib,
        pipeline: Pipeline,
        threads: u32,
        callback: *anyopaque,
        gpa: std.mem.Allocator,
        err_detail: *?[]u8,
    ) Error!*SharedCodec {
        registry_mutex.lock();
        defer registry_mutex.unlock();

        var it = registry;
        while (it) |c| : (it = c.next) {
            if (c.pipeline == pipeline and c.threads == threads and !c.failed.load(.monotonic)) {
                c.refs += 1;
                return c;
            }
        }
        const self = try create(lib, pipeline, threads, callback, gpa, err_detail);
        self.next = registry;
        registry = self;
        return self;
    }

    pub fn release(self: *SharedCodec) void {
        {
            registry_mutex.lock();
            defer registry_mutex.unlock();
            self.refs -= 1;
            if (self.refs > 0) return;
            var link = &registry;
            while (link.*) |c| : (link = &c.next) {
                if (c == self) {
                    link.* = self.next;
                    break;
                }
            }
        }
        self.destroy();
    }

    fn create(
        lib: *loader.Lib,
        pipeline: Pipeline,
        threads: u32,
        callback: *anyopaque,
        gpa: std.mem.Allocator,
        err_detail: *?[]u8,
    ) Error!*SharedCodec {
        const factory = lib.createFactory() orelse return error.FactoryFailed;
        errdefer api.release(factory);

        const self = try process_gpa.create(SharedCodec);
        errdefer process_gpa.destroy(self);
        self.* = .{ .pipeline = pipeline, .threads = threads, .factory = factory, .codec = undefined };
        errdefer self.destroyGpu(); // after the codec that uses it
        const codec = try factory.createCodec();
        errdefer api.release(codec);
        self.codec = codec;

        // configuration is read at the first OpenClip, so pipeline + threads
        // must be set beforehand
        if (threads > 0 or pipeline != .cpu) {
            const cfg = api.queryInterface(codec, api.IBlackmagicRawConfiguration, &api.iid_configuration) orelse {
                if (pipeline != .cpu) return error.PipelineUnsupported;
                return error.FactoryFailed;
            };
            defer api.release(cfg);

            if (threads > 0 and cfg.v.setCPUThreads(cfg, threads) != api.S_OK) {
                err_detail.* = std.fmt.allocPrint(gpa, "the SDK rejected threads={d} (SetCPUThreads failed)", .{threads}) catch null;
                return error.CodecFailed;
            }
            switch (pipeline) {
                .cpu => {},
                .cuda => try self.setupCuda(cfg, gpa, err_detail),
                .metal => try self.setupMetal(cfg, gpa, err_detail),
                .opencl => try self.setupOpenCl(cfg, gpa, err_detail),
            }
        }

        // without the callback every submitted job would complete into the
        // void and each decodeFrame would hang; refuse to open instead
        if (codec.setCallback(callback) != api.S_OK) {
            err_detail.* = std.fmt.allocPrint(gpa, "the SDK rejected the completion callback (SetCallback failed)", .{}) catch null;
            return error.CodecFailed;
        }
        return self;
    }

    fn destroy(self: *SharedCodec) void {
        // All requests are done, this only lets the SDK leave its last callback.
        // After a failed GPU decode the SDK can lose count of its jobs, and
        // FlushJobs would never return.
        if (!self.failed.load(.monotonic)) self.codec.flushJobs();
        api.release(self.codec);
        self.destroyGpu();
        api.release(self.factory);
        process_gpa.destroy(self);
    }

    /// Release the pools, then the context or device behind them.
    fn destroyGpu(self: *SharedCodec) void {
        if (self.cuda_ctx) |*ctx| {
            for (self.pinned_pool.items) |buf| ctx.freePinned(buf);
            for (self.stream_pool.items) |s| ctx.destroyStream(s);
            ctx.destroy();
        }
        for (self.metal_pool.items) |stg| metal.destroyStaging(stg);
        if (self.ocl_ctx) |*ctx| {
            for (self.ocl_pool.items) |stg| ctx.destroyStaging(stg);
            for (self.ocl_queue_pool.items) |q| ctx.destroyQueue(q);
            ctx.destroy();
        }
        if (self.metal_device) |d| api.release(d);
        if (self.ocl_device) |d| api.release(d);
        self.pinned_pool.deinit(process_gpa);
        self.stream_pool.deinit(process_gpa);
        self.metal_pool.deinit(process_gpa);
        self.ocl_pool.deinit(process_gpa);
        self.ocl_queue_pool.deinit(process_gpa);
    }

    pub fn openClip(self: *SharedCodec, path: api.StringRaw) !*api.IBlackmagicRawClip {
        self.submit_mutex.lock();
        defer self.submit_mutex.unlock();
        return self.codec.openClip(path);
    }

    fn setupCuda(self: *SharedCodec, cfg: *api.IBlackmagicRawConfiguration, gpa: std.mem.Allocator, err_detail: *?[]u8) Error!void {
        self.cuda_ctx = cuda.Context.create() catch |e| {
            err_detail.* = std.fmt.allocPrint(gpa, "CUDA pipeline requested but unavailable: {s}", .{@errorName(e)}) catch null;
            return error.GpuUnavailable;
        };
        var supported = api.FALSE;
        _ = cfg.v.isPipelineSupported(cfg, .cuda, &supported);
        if (!api.isTrue(supported)) {
            err_detail.* = std.fmt.allocPrint(gpa, "the BlackmagicRaw CUDA decoder is not available (libDecoderCUDA missing?)", .{}) catch null;
            return error.PipelineUnsupported;
        }
        if (cfg.v.setPipeline(cfg, .cuda, self.cuda_ctx.?.handle, null) != api.S_OK) return error.PipelineUnsupported;
    }

    // --- Metal pipeline setup (macOS) ---

    fn setupMetal(self: *SharedCodec, cfg: *api.IBlackmagicRawConfiguration, gpa: std.mem.Allocator, err_detail: *?[]u8) Error!void {
        if (!metal.available()) {
            err_detail.* = std.fmt.allocPrint(gpa, "Metal pipeline requested but the Objective-C/Metal runtime could not be loaded", .{}) catch null;
            return error.GpuUnavailable; // GPU runtime not loadable
        }
        // the SDK creates the Metal device for us (no manual MTLDevice)
        var iter_opt: ?*api.IBlackmagicRawPipelineDeviceIterator = null;
        if (self.factory.v.createPipelineDeviceIterator(self.factory, .metal, .none, &iter_opt) != api.S_OK or iter_opt == null) {
            err_detail.* = std.fmt.allocPrint(gpa, "the BlackmagicRaw Metal decoder is not available on this system", .{}) catch null;
            return error.PipelineUnsupported;
        }
        const iter = iter_opt.?;
        defer api.release(iter);

        var dev_opt: ?*api.IBlackmagicRawPipelineDevice = null;
        if (iter.v.createDevice(iter, &dev_opt) != api.S_OK or dev_opt == null) {
            return error.PipelineUnsupported;
        }
        self.metal_device = dev_opt.?;

        if (cfg.v.setFromDevice(cfg, self.metal_device.?) != api.S_OK) {
            return error.PipelineUnsupported;
        }
        // cache the native MTLCommandQueue for the readback path
        var pl: api.Pipeline = .metal;
        var ctx_out: ?*anyopaque = null;
        var queue_out: ?*anyopaque = null;
        if (self.metal_device.?.v.getPipeline(self.metal_device.?, &pl, &ctx_out, &queue_out) != api.S_OK or queue_out == null) {
            return error.PipelineUnsupported;
        }
        self.metal_queue = queue_out;
    }

    // --- OpenCL pipeline setup ---

    fn setupOpenCl(self: *SharedCodec, cfg: *api.IBlackmagicRawConfiguration, gpa: std.mem.Allocator, err_detail: *?[]u8) Error!void {
        if (!opencl.available()) {
            err_detail.* = std.fmt.allocPrint(gpa, "OpenCL pipeline requested but the OpenCL runtime (libOpenCL) could not be loaded", .{}) catch null;
            return error.GpuUnavailable;
        }
        var supported = api.FALSE;
        _ = cfg.v.isPipelineSupported(cfg, .opencl, &supported);
        if (!api.isTrue(supported)) {
            err_detail.* = std.fmt.allocPrint(gpa, "the BlackmagicRaw OpenCL decoder is not available (libDecoderOpenCL missing?)", .{}) catch null;
            return error.PipelineUnsupported;
        }
        // let the SDK pick the device and create the cl_context/cl_command_queue
        var iter_opt: ?*api.IBlackmagicRawPipelineDeviceIterator = null;
        if (self.factory.v.createPipelineDeviceIterator(self.factory, .opencl, .none, &iter_opt) != api.S_OK or iter_opt == null) {
            err_detail.* = std.fmt.allocPrint(gpa, "no OpenCL device available to the BlackmagicRaw SDK", .{}) catch null;
            return error.PipelineUnsupported;
        }
        const iter = iter_opt.?;
        defer api.release(iter);

        var dev_opt: ?*api.IBlackmagicRawPipelineDevice = null;
        if (iter.v.createDevice(iter, &dev_opt) != api.S_OK or dev_opt == null) {
            err_detail.* = std.fmt.allocPrint(gpa, "no OpenCL device available to the BlackmagicRaw SDK", .{}) catch null;
            return error.PipelineUnsupported;
        }
        self.ocl_device = dev_opt.?;

        if (cfg.v.setFromDevice(cfg, self.ocl_device.?) != api.S_OK) {
            return error.PipelineUnsupported;
        }
        // adopt the context/device behind the SDK's queue for our readback queues
        var pl: api.Pipeline = .opencl;
        var ctx_out: ?*anyopaque = null;
        var queue_out: ?*anyopaque = null;
        if (self.ocl_device.?.v.getPipeline(self.ocl_device.?, &pl, &ctx_out, &queue_out) != api.S_OK or queue_out == null) {
            return error.PipelineUnsupported;
        }
        self.ocl_ctx = opencl.Context.fromSdkQueue(queue_out.?) catch |e| {
            err_detail.* = std.fmt.allocPrint(gpa, "OpenCL readback setup failed: {s}", .{@errorName(e)}) catch null;
            return error.GpuUnavailable;
        };
    }

    // --- staging pools (GPU readback) ---
    // CUDA pools pinned host buffers (faster DtoH, pinned alloc is slow);
    // Metal pools managed MTLBuffers (blit destination, read in place).

    pub fn acquirePinned(self: *SharedCodec, size: u32) ![]u8 {
        const ctx = if (self.cuda_ctx) |*c| c else return error.OutOfMemory;
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        while (self.pinned_pool.pop()) |buf| {
            if (buf.len >= size) return buf;
            ctx.freePinned(buf); // stale (smaller) buffer; drop it
        }
        return ctx.allocPinned(size) catch error.OutOfMemory;
    }

    pub fn releasePinned(self: *SharedCodec, buf: []u8) void {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        self.pinned_pool.append(process_gpa, buf) catch {
            if (self.cuda_ctx) |*ctx| ctx.freePinned(buf);
        };
    }

    /// Borrow a non-blocking stream from the pool (creating one on demand).
    /// Returns null if CUDA is absent or stream creation fails, in which case
    /// the caller uses the default-stream path. Grows to one live stream per
    /// concurrent DtoH, limited by gpu_slots.
    pub fn acquireStream(self: *SharedCodec) ?cuda.Stream {
        const ctx = if (self.cuda_ctx) |*c| c else return null;
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        if (self.stream_pool.pop()) |s| return s;
        return ctx.createStream() catch return null;
    }

    pub fn releaseStream(self: *SharedCodec, s: cuda.Stream) void {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        self.stream_pool.append(process_gpa, s) catch {
            if (self.cuda_ctx) |*ctx| ctx.destroyStream(s);
        };
    }

    /// Borrow a readback queue from the pool (creating one on demand).
    /// Returns null if creation fails, in which case the caller falls back
    /// to the context's service queue.
    pub fn acquireOclQueue(self: *SharedCodec) ?opencl.Queue {
        const ctx = if (self.ocl_ctx) |*c| c else return null;
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        if (self.ocl_queue_pool.pop()) |q| return q;
        return ctx.createQueue() catch null;
    }

    pub fn releaseOclQueue(self: *SharedCodec, q: opencl.Queue) void {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        self.ocl_queue_pool.append(process_gpa, q) catch {
            if (self.ocl_ctx) |*ctx| ctx.destroyQueue(q);
        };
    }

    pub fn acquireOclStaging(self: *SharedCodec, size: u32) !opencl.Staging {
        const ctx = if (self.ocl_ctx) |*c| c else return error.OutOfMemory;
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        while (self.ocl_pool.pop()) |stg| {
            if (stg.len >= size) return stg;
            ctx.destroyStaging(stg); // stale (smaller) buffer; drop it
        }
        return ctx.createStaging(size) catch error.OutOfMemory;
    }

    pub fn releaseOclStaging(self: *SharedCodec, stg: opencl.Staging) void {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        self.ocl_pool.append(process_gpa, stg) catch {
            if (self.ocl_ctx) |*ctx| ctx.destroyStaging(stg);
        };
    }

    pub fn acquireMetalStaging(self: *SharedCodec, size: u32) !metal.Staging {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        while (self.metal_pool.pop()) |stg| {
            if (stg.len >= size) return stg;
            metal.destroyStaging(stg); // stale (smaller) buffer; drop it
        }
        return metal.createStaging(self.metal_queue.?, size) catch error.OutOfMemory;
    }

    pub fn releaseMetalStaging(self: *SharedCodec, stg: metal.Staging) void {
        self.pool_mutex.lock();
        defer self.pool_mutex.unlock();
        self.metal_pool.append(process_gpa, stg) catch {
            metal.destroyStaging(stg);
        };
    }
};

test "Pipeline.parse: all backends, case-insensitive, no opengl" {
    try std.testing.expectEqual(Pipeline.cpu, Pipeline.parse("cpu").?);
    try std.testing.expectEqual(Pipeline.cuda, Pipeline.parse("CUDA").?);
    try std.testing.expectEqual(Pipeline.metal, Pipeline.parse("Metal").?);
    try std.testing.expectEqual(Pipeline.opencl, Pipeline.parse("OpenCL").?);
    // the SDK has no OpenGL decode pipeline (display interop only)
    try std.testing.expectEqual(@as(?Pipeline, null), Pipeline.parse("opengl"));
    try std.testing.expectEqual(@as(?Pipeline, null), Pipeline.parse(""));
}
