// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "playback_sink.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>

namespace uml::audio {

/* The IO cycle the host output is asked to run at while a guest stream plays,
 * in frames of the stream. The output consumes a whole cycle at a time, so the
 * guest's buffer has to hold a cycle plus the period it is refilling, plus the
 * time a completion takes to reach the guest. A quarter of the buffer leaves
 * the guest at least a quarter of it for that, however few periods the buffer
 * has. The cycle never exceeds 512 frames, the usual output default, so that a
 * large guest buffer does not lengthen it, nor falls below 64 frames, under
 * which the output's per-cycle cost dominates. */
struct OutputCycle final {
    static constexpr std::uint32_t minimumFrames = 64;
    static constexpr std::uint32_t maximumFrames = 512;

    [[nodiscard]] static constexpr std::uint32_t frames(
        const PlaybackParameters& parameters) noexcept
    {
        const std::uint32_t frameBytes =
            static_cast<std::uint32_t>(parameters.channels) *
            parameters.bytesPerSample;
        if (frameBytes == 0)
            return maximumFrames;
        return std::clamp(parameters.bufferBytes / frameBytes / 4U,
            minimumFrames, maximumFrames);
    }

    /* The same cycle in seconds, which is what the platform is asked for. */
    [[nodiscard]] static constexpr double seconds(
        const PlaybackParameters& parameters) noexcept
    {
        if (parameters.sampleRate == 0)
            return 0.0;
        return static_cast<double>(frames(parameters)) /
            static_cast<double>(parameters.sampleRate);
    }
};

/* What each playback output asks of the host's IO cycle. The output device
 * keeps one cycle for the process, so the cycle it is set to is the shortest
 * any output asks: a stream with a deep buffer never lengthens the cycle of a
 * stream that needs a short one, and a stream that ends asks nothing. A
 * stream that asks nothing (0) does not count. For any thread. */
class OutputCycles final {
public:
    static constexpr std::size_t outputs = 2;

    void ask(std::size_t output, double seconds) noexcept
    {
        asked_[output].store(seconds > 0.0 ? seconds : 0.0,
            std::memory_order_release);
    }

    /* The shortest cycle asked, or 0 when no output asks one. */
    [[nodiscard]] double shortest() const noexcept
    {
        double cycle = 0.0;
        for (const auto& asked : asked_) {
            const double seconds = asked.load(std::memory_order_acquire);
            if (seconds > 0.0 && (cycle == 0.0 || seconds < cycle))
                cycle = seconds;
        }
        return cycle;
    }

private:
    std::array<std::atomic<double>, outputs> asked_ {};
};

} // namespace uml::audio
