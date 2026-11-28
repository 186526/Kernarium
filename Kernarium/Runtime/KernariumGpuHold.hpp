// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "KernariumRestartLoop.hpp"
#include "camera/background_video.hpp"
#include "vhost_user/request_gate.hpp"

#include <algorithm>
#include <chrono>
#include <mutex>
#include <type_traits>
#include <utility>

namespace kernarium::gpu_hold {

/*
 * What the application's hold of the guest's GPU requests does
 * (kernarium_runtime_set_gpu_hold), apart from the globals it works on: the
 * GPU service that a guest registers, the mutex that guards it, and the run
 * loop's Lifecycle belong to the runtime, which hands them in. The unit tests
 * hand in their own, so the sequence runs as the runtime runs it.
 */

/* The values of `held`. A value of 3 or more is the hold of a caller that has a
 * deadline: the milliseconds its deadline leaves. */
inline constexpr int released = 0;
inline constexpr int withCamera = 1;
inline constexpr int atOnce = 2;

struct Timing final {
    /* The longest the gate waits for a GPU request that is running. */
    std::chrono::milliseconds drain {1000};
    /* The longest a hold waits for the guest to stop its camera video. */
    std::chrono::nanoseconds camera {uml::camera::backgroundVideoBound};
};

/* How long a hold of `held` waits for the guest's camera video: the camera's
 * own bound, or, for a caller whose deadline leaves `held` milliseconds, what
 * is left of them after the second the gate's own wait for a running request
 * may take. None when nothing is left. The deadline limits this wait and not
 * that one: a hold always has its drain's second, so a deadline that leaves
 * less than a second is passed by the drain. */
[[nodiscard]] constexpr std::chrono::nanoseconds cameraWait(
    int held, const Timing& timing) noexcept
{
    if (held < 3)
        return timing.camera;
    const auto left = std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::milliseconds(held) - timing.drain);
    return std::clamp(left, std::chrono::nanoseconds::zero(), timing.camera);
}

/* How the hold that waits for the guest's GPU requests to be quiet ended
 * (`Gate::setWhenIdle`). */
enum class IdleOutcome : int {
    /* No guest runs: the hold is asked for and lands when one starts. Nothing
     * was waited for. */
    noGuest = 0,
    /* The requests were quiet for the asked time, and the gate closed then. */
    idle = 1,
    /* They never were, and the gate closed at the limit. */
    limit = 2,
    /* The gate was closed already (by the edge's own bound, say): nothing to
     * wait for. */
    alreadyHeld = 3,
};

struct IdleReport final {
    IdleOutcome outcome {IdleOutcome::noGuest};
    /* From the call to the closing (or to finding it closed), in
     * milliseconds: the camera's wait and the quiet wait together. */
    std::chrono::milliseconds waited {};
};

/* The hold on the guest's GPU service. `Gpu` is the in-process GPU service
 * (`holdRequests`, `releaseRequests`); `mutex` guards `gpu`, which is null when
 * no guest runs. */
template <class Gpu>
class Gate final {
public:
    Gate(std::mutex& mutex, Gpu*& gpu, restart::Lifecycle& lifecycle,
         Timing timing)
        : mutex_(mutex)
        , gpu_(gpu)
        , lifecycle_(lifecycle)
        , timing_(timing)
    {
    }

    /* Holds the guest's GPU requests: 1 when it is held, 0 when a request that
     * was running outlasted the drain, -1 when no guest runs (the hold then
     * waits for the next one). A gate that is held already was closed by a
     * hold that waited for its requests under this mutex, which this call
     * waited for: it does not wait for them again, so two holds that meet
     * cost the drain once, and it answers what that drain found, until the
     * requests are given back. */
    int close()
    {
        std::lock_guard lock(mutex_);
        lifecycle_.setGpuHoldRequested(true);
        if (gpu_ == nullptr)
            return -1;
        if (gpu_->requestsHeld())
            return timedOut_ == gpu_ ? 0 : 1;
        const bool drained = gpu_->holdRequests(timing_.drain);
        timedOut_ = drained ? nullptr : gpu_;
        return drained ? 1 : 0;
    }

    /* The hold of `set`, taken once the guest's GPU requests have been quiet
     * for `quiet`, or at `limit` after the call, whichever comes first; the
     * answer is the one of `close`, and `report` says which it was and how
     * long the call waited. The gate is open meanwhile, so what the guest is
     * finishing finishes; the decision and the closing are one step in the
     * service, so no request slips between them. A hold of the camera's wait
     * (`video`) comes first as in `set`, inside the limit.
     *
     * The runtime's mutex is held for the wait, which ends by the limit at
     * the latest: the bound the application arms for the edge, which takes the
     * hold at its deadline, meets this call at that same moment and finds the
     * gate closed. */
    template <class Video, class Log>
    int setWhenIdle(std::chrono::milliseconds quiet, std::chrono::milliseconds limit,
                    Video video, Log&& log, IdleReport& report)
    {
        static_cast<void>(log);
        const auto began = std::chrono::steady_clock::now();
        report = {};
        /* The application has asked: the next boot waits from here on. */
        lifecycle_.setGpuHoldRequested(true);
        const auto left = [&] {
            const auto spent = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - began);
            return std::max(limit - spent, std::chrono::milliseconds::zero());
        };
        const auto closeWhenIdle = [&] {
            const int result = closeWhenQuiet(quiet, left(), report);
            report.waited = std::chrono::duration_cast<std::chrono::milliseconds>(
                std::chrono::steady_clock::now() - began);
            return result;
        };
        if constexpr (std::is_null_pointer_v<Video>) {
            return closeWhenIdle();
        } else {
            const auto wait = std::min(
                timing_.camera,
                std::chrono::duration_cast<std::chrono::nanoseconds>(limit));
            if (video == nullptr || wait <= std::chrono::nanoseconds::zero())
                return closeWhenIdle();
            return uml::camera::holdAfterVideoEnds(
                       *video, closeWhenIdle, wait, std::forward<Log>(log))
                .held;
        }
    }

    int release()
    {
        std::lock_guard lock(mutex_);
        lifecycle_.setGpuHoldRequested(false);
        timedOut_ = nullptr;
        if (gpu_ != nullptr)
            gpu_->releaseRequests();
        /* A restarted guest waits for this. */
        lifecycle_.changed();
        return gpu_ != nullptr ? 1 : -1;
    }

    /* `video` is the camera's way to end the guest's video: a
     * `uml::camera::BackgroundVideo*` (null for none), or a null pointer
     * constant for a guest with no camera. `log` takes what the camera's wait
     * has to say. */
    template <class Video, class Log>
    int set(int held, Video video, Log&& log)
    {
        static_cast<void>(log);
        if (held == released)
            return release();
        if (held == atOnce) {
            /* The bound's hold, when the edge is already late: no wait for the
             * camera, and a hold that waits for it meanwhile is of no use once
             * this has landed, and ends. */
            const int result = close();
            if constexpr (!std::is_null_pointer_v<Video>) {
                if (video != nullptr)
                    video->abandon();
            }
            return result;
        }
        /* The application has asked: the next boot waits from here on, though
         * the gate closes only after the camera's wait. */
        lifecycle_.setGpuHoldRequested(true);
        if constexpr (std::is_null_pointer_v<Video>) {
            return close();
        } else {
            const auto wait = cameraWait(held, timing_);
            if (video == nullptr || wait <= std::chrono::nanoseconds::zero())
                return close();
            return uml::camera::holdAfterVideoEnds(
                       *video, [this] { return close(); }, wait,
                       std::forward<Log>(log))
                .held;
        }
    }

private:
    /* `close`, for a service that holds when its requests are quiet. */
    int closeWhenQuiet(std::chrono::milliseconds quiet, std::chrono::milliseconds limit,
                       IdleReport& report)
    {
        std::lock_guard lock(mutex_);
        lifecycle_.setGpuHoldRequested(true);
        if (gpu_ == nullptr) {
            report.outcome = IdleOutcome::noGuest;
            return -1;
        }
        if (gpu_->requestsHeld()) {
            report.outcome = IdleOutcome::alreadyHeld;
            return timedOut_ == gpu_ ? 0 : 1;
        }
        const auto hold = gpu_->holdRequestsWhenQuiet(quiet, limit, timing_.drain);
        using Quiet = uml::gpu::RequestGate::Quiet;
        switch (hold.outcome) {
        case Quiet::idle: report.outcome = IdleOutcome::idle; break;
        case Quiet::limit: report.outcome = IdleOutcome::limit; break;
        case Quiet::alreadyHeld: report.outcome = IdleOutcome::alreadyHeld; break;
        }
        /* A gate that was closed by someone else has their drain's answer. */
        if (hold.outcome != Quiet::alreadyHeld)
            timedOut_ = hold.drained ? nullptr : gpu_;
        return hold.drained ? 1 : 0;
    }

    std::mutex& mutex_;
    Gpu*& gpu_;
    restart::Lifecycle& lifecycle_;
    const Timing timing_;
    /* The service whose drain a request outlasted, while its gate stays held:
     * what a later hold of it answers. Guarded by `mutex_`. */
    const Gpu* timedOut_ {};
};

} // namespace kernarium::gpu_hold
