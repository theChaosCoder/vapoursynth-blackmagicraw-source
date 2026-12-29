# GPU decoding — implementation & benchmarks

The `pipeline` option of `braw.Source` selects the decode backend:
`cuda` (NVIDIA, Linux/Windows), `metal` (Apple GPU, macOS) and `opencl`
(any OpenCL GPU — the option for AMD/Intel) decode on the GPU via the
Blackmagic RAW SDK's respective pipelines instead of the CPU.

Correctness is verified on both: a GPU-decoded frame matches the CPU decode
to within <0.6 % of the 16-bit range (GPU vs CPU rounding, the same order of
difference seen between the Linux and Windows CPU builds). CUDA was measured
on an RTX 3080 (Ryzen 5 9600X, PCIe gen4 x16), Metal on an Apple M1 Pro
(16-core GPU, macOS 26) and an Apple M4 (macOS 27).

## How it works

- **CUDA**: a context is created via the driver API (`libcuda.so`, no toolkit
  needed — `src/core/braw/cuda.zig` dlopens it) and handed to
  `IBlackmagicRawConfiguration::SetPipeline(CUDA, ctx, null)` before
  `OpenClip`. The decoded `IBlackmagicRawProcessedImage` lives in GPU memory;
  the decoder reads it back with `cuMemcpyDtoH` into a **pinned** host
  staging buffer (pooled, since pinned allocation is expensive), then the
  existing plane-copy path writes it into the host frame. Planar formats
  skip the staging buffer entirely (`cuMemcpy2D` straight into the frame
  planes).
- **Metal**: the SDK creates the device (`CreatePipelineDeviceIterator(Metal,
  InteropNone)` → `CreateDevice` → `SetFromDevice`). The decoded image is a
  private (GPU-only) `MTLBuffer`; `src/core/braw/metal.zig` blits it into a
  **managed staging `MTLBuffer`** (pooled — allocating 68 MB per frame costs
  more than the decode) via the device's command queue, waits, and feeds the
  staging buffer's contents pointer straight into the plane copy — no
  intermediate host copy. The Objective-C runtime is dlopened, so the plugin
  still cross-compiles from Linux without a macOS SDK.
- **OpenCL**: the SDK creates the device and its `cl_context`/
  `cl_command_queue` (`CreatePipelineDeviceIterator(OpenCL, InteropNone)` →
  `CreateDevice` → `SetFromDevice`); `src/core/braw/opencl.zig` dlopens
  `libOpenCL.so.1`/`OpenCL.dll` and adopts that context for readback. The
  SDK's output `cl_mem` forbids host access (`clEnqueueReadBuffer*` fails
  with `CL_INVALID_OPERATION`), so the readback mirrors the Metal pattern:
  a device-side `clEnqueueCopyBuffer` into a pooled pinned
  (`CL_MEM_ALLOC_HOST_PTR`) staging buffer, a zero-copy blocking map, then
  the shared plane copy. Transfers run on pooled queues separate from the
  SDK's in-order decode queue, so they overlap the decode of the next
  frame. A direct `clEnqueueReadBufferRect`-into-frame path is attempted
  once per clip in case a driver allows host reads on the SDK buffer.

Open clips with the same `pipeline` and `threads` share one SDK codec. On the
GPU they keep at most 4 frames in flight together, 8 for scaled output. With one
clip more frames only cost memory. Four interleaved 4.6K clips are about 15 %
slower with CUDA than with a codec each.

## Results — Metal (Apple M1 Pro and M4, unified memory)

**Raw decode throughput** (M1 Pro, standalone `test/bench/braw_bench_mac.mm`,
pipelined, 6 jobs in flight, reused staging buffer):

| clip | CPU | Metal + readback | Metal, no readback |
|---|---|---|---|
| 4.6K (4608×2592, u16) | 80 fps | 202 fps (**2.5×**) | 342 fps (4.3×) |
| 6K (6048×4032, u16) | 32 fps | 86 fps (**2.7×**) | 155 fps (4.8×) |

**In the plugin, via VapourSynth** (M4, `test/bench/bench_vs.py`, best thread
count, 2026-12-29):

| clip / resolution | CPU fps | Metal fps | speedup |
|---|---|---|---|
| 6048×4032 (6K, u16) | 32 | 67 | **2.1×** |
| 3024×2016 (scale=2) | 94 | 191 | **2.0×** |

**M1 Pro**, v0.3.1. The old script also counted cached frames, so these values
may be too high:

| clip / resolution | CPU fps | Metal fps | speedup |
|---|---|---|---|
| 4608×2592 (4.6K, u16) | 73 | 196 | **2.70×** |
| 4608×2592 (4.6K, f16) | 72 | 170 | **2.37×** |
| 2304×1296 (scale=2) | 269 | 446 | **1.66×** |
| 6048×4032 (6K, u16) | 33 | 59 | **1.82×** |

Metal needs about a quarter of the CPU time per frame. Unified memory keeps the
readback on the chip.

## Results — CUDA (RTX 3080, discrete, PCIe)

**Raw decode throughput** (standalone `test/bench/braw_bench.cpp`, pipelined,
reused buffer, pinned readback):

| clip | CPU | CUDA + readback |
|---|---|---|
| 4.6K (4608×2592, u16) | 105 fps | 290 fps (**2.8×**) |
| 6K (6048×4032, u16) | 50 fps | 153 fps (**3.1×**) |

**In the plugin, via VapourSynth** (`test/bench/bench_vs.py`, best thread
count, 2026-12-28):

| clip / resolution | CPU fps | CUDA fps | speedup |
|---|---|---|---|
| 4608×2592 (4.6K, u16) | 105 | 185 | **1.8×** |
| 2304×1296 (scale=2) | 329 | 392 | **1.2×** |
| 6048×4032 (6K, u16) | 48 | 91 | **1.9×** |

## Results — OpenCL (RTX 3080 via NVIDIA's OpenCL ICD)

Same script and day as the CUDA table:

| clip / resolution | CPU fps | OpenCL fps | speedup |
|---|---|---|---|
| 4608×2592 (4.6K, u16) | 105 | 173 | **1.6×** |
| 2304×1296 (scale=2) | 329 | 356 | **1.1×** |

On NVIDIA `cuda` is the better choice. `opencl` is for AMD and Intel GPUs.

## How the plugin keeps up (two fixes)

Initially the plugin capped both pipelines at the latency of ONE sequential
request (~45 fps CPU / ~95 fps Metal at 4.6K, flat across VS thread counts)
while the raw standalone benchmarks pipelined to 80/202 fps. Two changes
closed the gap:

1. **`fmParallel` filter mode.** The source was registered `fmUnordered`,
   which makes VapourSynth serialize `getFrame` calls — only one decode
   request was ever in flight, so the SDK could never pipeline and extra VS
   threads did nothing. `decodeFrame` is fully thread-safe (per-request
   state, mutexed job submission, pooled staging), so the filter is now
   `fmParallel`: N VS threads = N SDK jobs in flight (GPU: at most 4, or 8
   for scaled output).
2. **Deferred plane copy.** The SDK dispatches completion callbacks
   serially; the plugin used to do the GPU readback wait *and* the 68 MB
   plane copy inside `ProcessComplete`, making that the serial bottleneck
   under concurrency. The callback now only validates and parks the decoded
   image (retained `IBlackmagicRawProcessedImage` on CPU, committed-but-not-
   awaited blit + staging buffer on Metal, pinned buffer on CUDA) in the
   request; the REQUESTING thread waits for the blit and copies the planes —
   in parallel across VS worker threads.

## Takeaway

- **macOS / Apple Silicon**: use `pipeline="metal"`. It is about 2× faster and
  needs about a quarter of the CPU time per frame.
- **Linux/Windows + NVIDIA**: `pipeline="cuda"` is about 1.8× faster at full
  resolution. At half resolution it is about 1.2× faster and needs about 40 %
  less CPU time per frame.
- `cpu` stays the default. It behaves the same everywhere.

Reproduce:

```sh
# raw decode, Linux/Windows (CUDA)
g++ -O2 -std=c++11 -Ithird_party/braw/sdk/Linux/Include test/bench/braw_bench.cpp \
    third_party/braw/sdk/Linux/Include/BlackmagicRawAPIDispatch.cpp -o braw_bench -lcuda -ldl -lpthread
BRAW_LIBRARY=$PWD/third_party/braw/runtime/linux-x86_64 ./braw_bench <clip.braw> cuda 6 3

# raw decode, macOS (Metal)
clang++ -O2 -std=c++14 -fobjc-arc -Ivendor/braw-sdk/Mac test/bench/braw_bench_mac.mm \
    vendor/braw-sdk/Mac/BlackmagicRawAPIDispatch.cpp -framework CoreFoundation -framework Metal -o braw_bench_mac
BRAW_LIBRARY=$PWD/third_party/braw/runtime/macos-universal ./braw_bench_mac <clip.braw> metal 6 3

# plugin, via VapourSynth (picks the platform's GPU pipeline automatically)
zig build --release=fast
encode_test/.venv/bin/python test/bench/bench_vs.py <clip.braw> [pipeline] [scale]
```
