#pragma once
// Hooks the application API sets around a render on the rendering thread.
//
// Work meter: a live count of the GPU thread invocations a render has
// dispatched, for progress display. It is observation only: nothing reads it
// to decide how a frame is rendered, so it never changes an image or the
// engine selection.
#include <atomic>
#include <cstdint>
#include <exception>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace mb3d {
// Opt-in diagnostics on the calling thread. No ABI fields or per-pixel data.
inline bool traceMetal() {
    static const bool enabled=[] {
        const auto value=std::getenv("MB3D_METAL_DIAGNOSTICS");
        return value && std::strcmp(value,"1")==0;
    }();
    return enabled;
}

struct CommandTrace {
    double session_ms=0, peak_ms=0, peak_wait_ms=0, pipeline_ms=0;
    std::uint64_t peak_threads=0, commands=0;
    char kernel[128]="none";
    void record(const char* label, std::uint64_t count, double gpu, double wait, long error) {
        ++commands;
        if (gpu>peak_ms) {
            peak_ms=gpu; peak_threads=count;
            std::snprintf(kernel,sizeof kernel,"%s",label);
        }
        if (wait>peak_wait_ms) peak_wait_ms=wait;
        if (error || wait>=100)
            std::fprintf(stderr,"MB3D command kernel=%s threads=%llu wait_ms=%.2f gpu_ms=%.2f error=%ld\n",
                         label,(unsigned long long)count,wait,gpu,error);
    }
};
inline thread_local CommandTrace* command_trace=nullptr;
struct CommandTraceScope {
    CommandTrace* previous=command_trace;
    explicit CommandTraceScope(CommandTrace* current) { command_trace=current; }
    ~CommandTraceScope() { command_trace=previous; }
};

// Set by the caller around a render on the rendering thread; null otherwise.
inline thread_local std::atomic<std::uint64_t>* render_work_meter = nullptr;

// Cancellation at GPU command boundaries. The flag is read before each
// command is encoded; a set flag ends the render with RenderCancelRequested
// and no image. A command already running finishes first.
inline thread_local const std::atomic<bool>* render_cancel = nullptr;

struct RenderCancelRequested : std::exception {
    const char* what() const noexcept override { return "Render cancelled"; }
};

inline bool renderCancelRequested() {
    return render_cancel && render_cancel->load(std::memory_order_relaxed);
}

struct RenderCancelScope {
    const std::atomic<bool>* previous;
    explicit RenderCancelScope(const std::atomic<bool>* flag) : previous(render_cancel) { render_cancel = flag; }
    ~RenderCancelScope() { render_cancel = previous; }
    RenderCancelScope(const RenderCancelScope&) = delete;
    RenderCancelScope& operator=(const RenderCancelScope&) = delete;
};

struct RenderWorkMeterScope {
    std::atomic<std::uint64_t>* previous;
    explicit RenderWorkMeterScope(std::atomic<std::uint64_t>* meter) : previous(render_work_meter) { render_work_meter = meter; }
    ~RenderWorkMeterScope() { render_work_meter = previous; }
    RenderWorkMeterScope(const RenderWorkMeterScope&) = delete;
    RenderWorkMeterScope& operator=(const RenderWorkMeterScope&) = delete;
};
}
