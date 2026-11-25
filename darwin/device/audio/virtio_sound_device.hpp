// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "audio_background.hpp"
#include "capture_source.hpp"
#include "period_clock.hpp"
#include "playback_sink.hpp"
#include "protocol.hpp"
#include "vhost_user_device.hpp"

#include <cstddef>
#include <cstdint>
#include <deque>
#include <memory>
#include <optional>
#include <span>
#include <vector>

namespace uml::audio {

class VirtioSoundDevice final : public uml::virtio::VhostUserDevice {
public:
    /* `clock` is the one the sink signals its completions on. `background`,
     * when given, is told how the guest's playback stream goes (see
     * ActivityEvent) and wakes the clock when the host sets its mode. */
    VirtioSoundDevice(
        std::unique_ptr<PlaybackSink> sink,
        std::unique_ptr<CaptureSource> capture,
        std::shared_ptr<PeriodClock> clock,
        std::shared_ptr<AudioBackground> background = {});
    ~VirtioSoundDevice() override;

    [[nodiscard]] const char* name() const noexcept override;
    [[nodiscard]] std::uint64_t features() const noexcept override;
    [[nodiscard]] std::size_t queueCount() const noexcept override;
    [[nodiscard]] std::vector<std::uint8_t> configuration() const override;
    void writeConfiguration(
        std::uint32_t offset,
        std::uint32_t flags,
        std::span<const std::uint8_t> bytes) override;
    [[nodiscard]] uml::virtio::VhostUserQueueResult processQueue(
        std::uint32_t index,
        std::uint64_t requestId,
        std::span<const std::uint8_t> request,
        std::size_t responseCapacity) override;
    void reset() noexcept override;
    // Starting the output takes tens of milliseconds on the host.
    [[nodiscard]] bool answersKicksBeforeRunning() const noexcept override;
    [[nodiscard]] int eventDescriptor() const noexcept override;
    void drainEventSource() override;
    [[nodiscard]] bool takeQueueCompletion(
        uml::virtio::VhostUserQueueCompletion& completion) override;

private:
    /* A call into the device, which the host's hold on the guest does not stop
     * the device's thread in: the device is busy for its length, and at its
     * end tells the hub whether the output has applied the hold. */
    class Call final {
    public:
        explicit Call(const VirtioSoundDevice& device) noexcept
            : device_(device)
            , busy_(device.background_)
        {
        }
        Call(const Call&) = delete;
        Call& operator=(const Call&) = delete;
        ~Call() { device_.endCall(); }

    private:
        const VirtioSoundDevice& device_;
        AudioBackground::HoldBusy busy_;
    };

    void endCall() const noexcept;

    enum class StreamState : std::uint8_t {
        unconfigured,
        configured,
        prepared,
        running,
        stopped,
        released,
    };

    [[nodiscard]] uml::virtio::VhostUserQueueResult processControl(
        std::span<const std::uint8_t> request,
        std::size_t responseCapacity);
    [[nodiscard]] uml::virtio::VhostUserQueueResult processTransmit(
        std::uint64_t requestId,
        std::span<const std::uint8_t> request,
        std::size_t responseCapacity);
    [[nodiscard]] uml::virtio::VhostUserQueueResult processCaptureControl(
        std::uint32_t code,
        std::span<const std::uint8_t> request,
        std::size_t responseCapacity);
    [[nodiscard]] uml::virtio::VhostUserQueueResult processReceive(
        std::span<const std::uint8_t> request,
        std::size_t responseCapacity);

    // A period the sink could not play, completed on the period clock.
    struct PacedTransfer final {
        std::uint64_t requestId {};
        // Meaningful while the stream runs; a stopped stream holds its
        // periods and times them again when it starts.
        ClockTime due {};
        bool timed {};
    };

    [[nodiscard]] std::chrono::nanoseconds playbackPeriod() const noexcept;
    void pace(std::uint64_t requestId);
    void timePacedTransfers();
    void releasePacedTransfers(ClockTime now);
    [[nodiscard]] std::chrono::nanoseconds capturePeriod() const noexcept;
    void advanceCapture(ClockTime now);
    void rearmClock();
    void announce(ActivityEvent event, int detail = 0) noexcept;
    // How many periods the guest may have outstanding: its buffer's worth.
    [[nodiscard]] std::size_t outstandingLimit() const noexcept;
    // The silence count: the frames of digital silence in a row, the part of
    // a frame the idle time in them holds beyond the whole frames (in a
    // billionth of a frame), and whether the output last published SILENT or
    // SOUND. An audible period leaves nothing of it.
    struct SilenceTally final {
        std::uint64_t frames {};
        std::uint64_t carry {};
        ActivityEvent level {ActivityEvent::sound};
    };
    // Folds `frames` frames, silent or audible, into a count; true when the
    // level changed.
    [[nodiscard]] bool fold(
        SilenceTally& tally, bool silent, std::uint64_t frames) const noexcept;
    // Folds frames into the output's count and publishes the level change.
    void applySilence(bool silent, std::uint64_t frames) noexcept;
    // One period the guest gave a running stream, silent or not (the silence
    // count and the pair the output publishes), and the time it covers.
    void countGiven(bool silent) noexcept;
    // Counts into the silence the host's time in which the running stream was
    // given nothing, from the last time it was counted to `now`.
    void settleIdle(ClockTime now) noexcept;
    // One span of that time in frames; less than a frame is carried over.
    void countIdle(std::chrono::nanoseconds span) noexcept;
    // When the running stream's idle time reaches the minute, if it is given
    // nothing more; none while it does not run or the output is silent.
    [[nodiscard]] std::optional<ClockTime> silenceDeadline() const noexcept;
    // One period the guest handed in while the stream only prepared.
    void countPrepared(bool silent) noexcept;
    // The periods handed in while prepared are dropped: a release, new
    // parameters or a reset ends the stream they were for.
    void dropPreparedPeriods() noexcept { prepared_ = {}; }

    // First, so that it is destroyed last: the device's teardown is busy from
    // the first statement of its destructor to the end of it.
    AudioBackground::TeardownBusy teardown_;
    std::unique_ptr<PlaybackSink> sink_;
    std::unique_ptr<CaptureSource> capture_;
    std::shared_ptr<PeriodClock> clock_;
    std::shared_ptr<AudioBackground> background_;
    StreamState state_ {StreamState::unconfigured};
    // Frames of digital silence the guest gave a running stream in a row,
    // and frames' worth of the host's time in which the running stream was
    // given nothing, across the streams it ran. Only a device reset clears
    // them.
    std::uint64_t silentFrames_ {};
    // The part of a frame the idle time counted so far holds beyond the whole
    // frames, in a billionth of a frame; the count's `carry`.
    std::uint64_t idleCarry_ {};
    // The running stream's idle time, on the host's clock: the time the
    // periods the guest gave it cover (up to its buffer's worth ahead of now)
    // ends at `fedUntil_`, and the time up to `settledAt_` is counted. The
    // time after both is idle. `holdSeen_` is the host's hold as the last
    // count found it. A stopped stream keeps what its periods still cover in
    // `coverLeft_` for its start.
    ClockTime settledAt_ {};
    ClockTime fedUntil_ {};
    std::chrono::nanoseconds coverLeft_ {};
    AudioBackground::Hold holdSeen_ {};
    // The pair the device published last: the stream's state and the silence.
    ActivityEvent streamActivity_ {ActivityEvent::released};
    ActivityEvent silenceActivity_ {ActivityEvent::sound};
    // The periods handed in while the stream only prepared, folded in the
    // order they came into the count they leave and the level changes they
    // make. Every one has the stream's period length, so the count and the
    // changes, which alternate, are all that a start replays. The output may
    // give periods back before the start, so no bound of the periods
    // outstanding bounds the periods accepted, and no record of each one
    // could keep them all.
    struct PreparedPeriods final {
        bool any {};
        SilenceTally tally;
        std::size_t changes {};
        std::size_t periods {};
    };
    PreparedPeriods prepared_;
    PlaybackParameters parameters_ {};
    // Transfers handed to the sink, or held for pacing, whose completions
    // have not been taken. Their buffers belong to the stream's current
    // configuration, so new parameters are refused until they come back, as
    // Linux itself does.
    std::size_t deferredTransfers_ {};
    // While the sink cannot play, the device completes playback on the
    // period clock and drops the data. The guest's playback pointer follows
    // its completions, so completing at once would drain it in no time and
    // underrun every write.
    std::deque<PacedTransfer> paced_;
    // The requests of periods the device completes itself, paced or
    // released. Nothing of theirs is heard after they complete, so their
    // status reports no latency. A paced period went through its time; a
    // released one never played.
    struct ReadyTransfer final {
        std::uint64_t requestId {};
    };
    std::deque<ReadyTransfer> ready_;
    // When the paced data queued so far would finish playing.
    ClockTime playHead_ {};

    // The capture stream. While it runs, the device credits one period of
    // real time per period, and each receive buffer completes once a period
    // is credited, filled from the capture source and zero-padded. The
    // credit is capped at the stream's buffer, as a recorder's would be: a
    // guest that falls behind loses the oldest audio.
    StreamState captureState_ {StreamState::unconfigured};
    CaptureParameters captureParameters_ {};
    std::uint32_t captureBufferBytes_ {};
    std::uint32_t captureCredit_ {};
    ClockTime captureNextTick_ {};
    // The deadline the clock is armed for, cleared when it signals.
    std::optional<ClockTime> armed_;
};

} // namespace uml::audio
