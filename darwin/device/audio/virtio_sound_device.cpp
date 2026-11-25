// SPDX-License-Identifier: GPL-2.0-or-later

#include "virtio_sound_device.hpp"

#include "protocol.hpp"

#include <algorithm>
#include <array>
#include <cstring>
#include <stdexcept>
#include <utility>

namespace uml::audio {
namespace {

using uml::virtio::fromBytes;
using uml::virtio::toBytes;

[[nodiscard]] uml::virtio::VhostUserQueueResult complete(
    std::vector<std::uint8_t> response)
{
    return {
        .action = uml::virtio::VhostUserQueueAction::complete,
        .response = std::move(response),
    };
}

[[nodiscard]] uml::virtio::VhostUserQueueResult status(
    protocol::Status value,
    std::size_t responseCapacity)
{
    if (responseCapacity < sizeof(protocol::Header))
        return complete({});
    return complete(toBytes(protocol::Header {
        .code = static_cast<std::uint32_t>(value),
    }));
}

[[nodiscard]] bool validStreamHeader(
    const protocol::PcmHeader& header) noexcept
{
    return header.streamId == protocol::streamId;
}

/* The parameters a stream of `minimumChannels` to `maximumChannels` accepts:
 * 48 kHz signed 16-bit frames, whole periods in a buffer of at most 256. */
[[nodiscard]] bool supportedParameters(
    const protocol::PcmSetParameters& parameters,
    std::uint8_t minimumChannels,
    std::uint8_t maximumChannels) noexcept
{
    return parameters.bufferBytes != 0 && parameters.periodBytes != 0 &&
        parameters.bufferBytes <= protocol::maximumBufferBytes &&
        parameters.bufferBytes % parameters.periodBytes == 0 &&
        parameters.bufferBytes / parameters.periodBytes <=
            protocol::maximumPeriods &&
        parameters.channels >= minimumChannels &&
        parameters.channels <= maximumChannels &&
        parameters.periodBytes %
                (parameters.channels * protocol::bytesPerSample) == 0 &&
        parameters.features == 0 &&
        parameters.format == protocol::PcmFormat::signed16 &&
        parameters.rate == protocol::PcmRate::rate48000 &&
        parameters.padding == 0;
}

/* A request for `count` consecutive entries of `entrySize` bytes each,
 * all of which exist. */
[[nodiscard]] bool validQuery(
    const protocol::QueryInfo& query,
    std::size_t entrySize) noexcept
{
    return query.count != 0 && query.startId < protocol::streamCount &&
        query.count <= protocol::streamCount - query.startId &&
        query.size == entrySize;
}

/* Whether every sample of the period is zero. */
[[nodiscard]] bool digitalSilence(std::span<const std::uint8_t> pcm) noexcept
{
    std::size_t offset = 0;
    for (; offset + sizeof(std::uint64_t) <= pcm.size();
         offset += sizeof(std::uint64_t)) {
        std::uint64_t word {};
        std::memcpy(&word, pcm.data() + offset, sizeof(word));
        if (word != 0)
            return false;
    }
    for (; offset < pcm.size(); ++offset) {
        if (pcm[offset] != 0)
            return false;
    }
    return true;
}

/* The idle count is exact: a span of time is that many nanoseconds times the
 * output's rate in units, and a frame is a billion of them. */
constexpr std::uint64_t unitsPerFrame = 1'000'000'000;

// The shortest wait the clock is asked for. A guest that chooses periods
// shorter than this is served in batches rather than woken for each one.
constexpr auto minimumWake = std::chrono::microseconds(250);

} // namespace

VirtioSoundDevice::VirtioSoundDevice(
    std::unique_ptr<PlaybackSink> sink,
    std::unique_ptr<CaptureSource> capture,
    std::shared_ptr<PeriodClock> clock,
    std::shared_ptr<AudioBackground> background)
    : teardown_(background)
    , sink_(std::move(sink))
    , capture_(std::move(capture))
    , clock_(std::move(clock))
    , background_(std::move(background))
{
    if (!sink_)
        throw std::invalid_argument("Virtio Sound requires a playback sink");
    if (!capture_)
        throw std::invalid_argument("Virtio Sound requires a capture source");
    if (!clock_)
        throw std::invalid_argument("Virtio Sound requires a period clock");
    if (background_) {
        background_->setWaker(clock_);
        // A new device holds no claim and has no thread that could take one,
        // so a hold in force is applied as it stands.
        if (const auto hold = background_->hold(); hold.on)
            background_->acknowledgeHold(hold.generation);
    }
}

VirtioSoundDevice::~VirtioSoundDevice()
{
    teardown_.arm();
    if (background_)
        background_->clearWaker(clock_.get());
    // The clock's one deadline may be the device's (the minute's end, a paced
    // period); nothing is left to serve it.
    clock_->cancel();
}

/* At the end of every call into the device: a hold in force is acknowledged
 * when the output has applied it. */
void VirtioSoundDevice::endCall() const noexcept
{
    if (!background_)
        return;
    const auto hold = background_->hold();
    if (hold.on && sink_->quietUnderHold(hold.generation))
        background_->acknowledgeHold(hold.generation);
}

bool VirtioSoundDevice::answersKicksBeforeRunning() const noexcept
{
    const Call call(*this);
    return true;
}

/* Publishes the output's state, then reports the event: the application that
 * hears a hint and asks for the state gets at least what the hint says. */
void VirtioSoundDevice::announce(ActivityEvent event, int detail) noexcept
{
    if (!background_)
        return;
    switch (event) {
    case ActivityEvent::started:
    case ActivityEvent::stopped:
    case ActivityEvent::released:
        streamActivity_ = event;
        break;
    case ActivityEvent::silent:
    case ActivityEvent::sound:
        silenceActivity_ = event;
        break;
    default:
        break;
    }
    background_->publishActivity({streamActivity_, silenceActivity_});
    background_->report(event, detail);
}

std::size_t VirtioSoundDevice::outstandingLimit() const noexcept
{
    if (parameters_.periodBytes == 0)
        return 0;
    return std::max<std::size_t>(
        1, parameters_.bufferBytes / parameters_.periodBytes);
}

bool VirtioSoundDevice::fold(
    SilenceTally& tally, bool silent, std::uint64_t frames) const noexcept
{
    if (!silent) {
        tally.frames = 0;
        tally.carry = 0;
        if (tally.level != ActivityEvent::silent)
            return false;
        tally.level = ActivityEvent::sound;
        return true;
    }
    if (tally.level == ActivityEvent::silent)
        return false;
    tally.frames += frames;
    if (tally.frames < silenceFrames)
        return false;
    tally.level = ActivityEvent::silent;
    return true;
}

void VirtioSoundDevice::applySilence(bool silent, std::uint64_t frames) noexcept
{
    SilenceTally tally {silentFrames_, idleCarry_, silenceActivity_};
    const bool changed = fold(tally, silent, frames);
    silentFrames_ = tally.frames;
    idleCarry_ = tally.carry;
    if (changed)
        announce(tally.level);
}

/* Counts one period the guest gave a running stream, and says so once a minute
 * of digital silence has passed, and again when sound returns. The silence is a
 * fact of the output, not of one stream: the minute accumulates across the
 * streams the guest runs (one that is stopped, released and opened again does
 * not restart it), an audible period on any stream ends it, and only a device
 * reset starts the count over. A period counts when the guest gives it to the
 * running stream, whatever the output does with it after; the periods handed in
 * while the stream only prepared count in their order when it starts. The
 * period also covers its own length of the stream's time, up to the buffer's
 * worth ahead of now, so that the time after it is the only time in which the
 * stream was given nothing. */
void VirtioSoundDevice::countGiven(bool silent) noexcept
{
    if (!background_)
        return;
    const auto now = clock_->now();
    // The time with nothing given until this period is counted first: the
    // minute it completes is said before the sound that follows it.
    settleIdle(now);
    applySilence(silent, parameters_.periodBytes / protocol::frameBytes);
    const auto period = playbackPeriod();
    fedUntil_ = std::min(
        std::max(fedUntil_, now) + period,
        now + period * static_cast<std::int64_t>(outstandingLimit()));
    rearmClock();
}

/* The time in which a running stream is given nothing counts toward the same
 * minute as digital silence, frame for frame, on the host's monotonic clock:
 * from the end of the time the given periods cover (or the last time counted,
 * whichever is later) to now. The host's hold on the guest stops it, and the
 * time the hold lasts is not counted: a hold that begins is first seen by the
 * count that finds it on, which counts the time up to that moment, and the
 * time from then to the hold's end is dropped. A hold the device never saw on
 * costs the time since the count before it, and every call into the device
 * counts at its start, so that is at most one call. */
void VirtioSoundDevice::settleIdle(ClockTime now) noexcept
{
    if (!background_ || state_ != StreamState::running)
        return;
    const auto hold = background_->hold();
    const bool begins = hold.on && !holdSeen_.on &&
        hold.generation == holdSeen_.generation + 1;
    const bool held = hold.on || holdSeen_.on ||
        hold.generation != holdSeen_.generation;
    holdSeen_ = hold;
    if (held && !begins) {
        // The held time passes for nothing, and the time the given periods
        // still cover waits through it.
        if (fedUntil_ > settledAt_)
            fedUntil_ += now - settledAt_;
        settledAt_ = std::max(settledAt_, now);
        return;
    }
    const auto from = std::max(settledAt_, fedUntil_);
    // Covered by the given periods, or counted below: the time is accounted
    // for, and a hold that begins here starts from this moment.
    settledAt_ = std::max(settledAt_, now);
    if (now <= from)
        return;
    countIdle(std::chrono::duration_cast<std::chrono::nanoseconds>(now - from));
}

/* Counts a span of idle time in frames. What is less than a frame is carried
 * to the next count, so that no pattern of short spans loses any time. More
 * than the minute saturates the count, and the rest is dropped. */
void VirtioSoundDevice::countIdle(std::chrono::nanoseconds span) noexcept
{
    span = std::min(span, std::chrono::nanoseconds(std::chrono::minutes(2)));
    const auto units = idleCarry_ +
        static_cast<std::uint64_t>(span.count()) * protocol::sampleRate;
    idleCarry_ = units % unitsPerFrame;
    applySilence(true, units / unitsPerFrame);
}

std::optional<ClockTime> VirtioSoundDevice::silenceDeadline() const noexcept
{
    // While the host holds the guest nothing counts, and the end of the hold
    // wakes the device.
    if (!background_ || state_ != StreamState::running ||
        silenceActivity_ == ActivityEvent::silent ||
        background_->hold().on) {
        return std::nullopt;
    }
    const auto remaining =
        silenceFrames > silentFrames_ ? silenceFrames - silentFrames_ : 0;
    const auto missing = remaining * unitsPerFrame;
    const auto units = missing > idleCarry_ ? missing - idleCarry_ : 0;
    // Rounded up, so that a wake on the deadline finds all of it past.
    return std::max(settledAt_, fedUntil_) +
        std::chrono::nanoseconds(static_cast<std::int64_t>(
            (units + protocol::sampleRate - 1) / protocol::sampleRate));
}

/* A period handed in while the stream only prepared is folded as the running
 * count would fold it, from the count the output stood at when the first of
 * them came (nothing counts between that one and the start), and nothing is
 * said until the start. */
void VirtioSoundDevice::countPrepared(bool silent) noexcept
{
    if (!prepared_.any)
        prepared_ = {
            .any = true,
            .tally = {silentFrames_, idleCarry_, silenceActivity_},
        };
    ++prepared_.periods;
    if (fold(prepared_.tally, silent, parameters_.periodBytes / protocol::frameBytes))
        ++prepared_.changes;
}

const char* VirtioSoundDevice::name() const noexcept
{
    const Call call(*this);
    return "Virtio Sound";
}

std::uint64_t VirtioSoundDevice::features() const noexcept
{
    const Call call(*this);
    return 0;
}

std::size_t VirtioSoundDevice::queueCount() const noexcept
{
    const Call call(*this);
    return protocol::queueCount;
}

std::vector<std::uint8_t> VirtioSoundDevice::configuration() const
{
    const Call call(*this);
    const protocol::Configuration configuration {
        .jacks = 0,
        .streams = protocol::streamCount,
        .channelMaps = protocol::streamCount,
        .controls = 0,
    };
    return toBytes(configuration);
}

void VirtioSoundDevice::writeConfiguration(
    std::uint32_t,
    std::uint32_t,
    std::span<const std::uint8_t> bytes)
{
    const Call call(*this);
    if (!bytes.empty())
        throw std::runtime_error("Virtio Sound configuration is read-only");
}

uml::virtio::VhostUserQueueResult VirtioSoundDevice::processControl(
    std::span<const std::uint8_t> request,
    std::size_t responseCapacity)
{
    if (request.size() < sizeof(protocol::Header))
        return status(protocol::Status::badMessage, responseCapacity);
    const auto header = fromBytes<protocol::Header>(request);
    switch (static_cast<protocol::Request>(header.code)) {
    case protocol::Request::pcmInfo: {
        if (request.size() != sizeof(protocol::QueryInfo))
            return status(protocol::Status::badMessage, responseCapacity);
        const auto query = fromBytes<protocol::QueryInfo>(request);
        if (!validQuery(query, sizeof(protocol::PcmInfo)))
            return status(protocol::Status::badMessage, responseCapacity);
        auto response = toBytes(protocol::Header {
            .code = static_cast<std::uint32_t>(protocol::Status::ok),
        });
        for (std::uint32_t id = query.startId;
             id < query.startId + query.count; ++id) {
            const bool input = id == protocol::inputStreamId;
            const auto info = toBytes(protocol::PcmInfo {
                .header = {.functionGroupNodeId = 0},
                .features = 0,
                .formats = 1ULL << static_cast<std::uint8_t>(
                    protocol::PcmFormat::signed16),
                .rates = 1ULL << static_cast<std::uint8_t>(
                    protocol::PcmRate::rate48000),
                .direction = input ? protocol::Direction::input
                                   : protocol::Direction::output,
                .minimumChannels =
                    input ? std::uint8_t {1} : protocol::channelCount,
                .maximumChannels = protocol::channelCount,
                .padding = {},
            });
            response.insert(response.end(), info.begin(), info.end());
        }
        if (responseCapacity < response.size())
            return status(protocol::Status::badMessage, responseCapacity);
        return complete(std::move(response));
    }
    case protocol::Request::channelMapInfo: {
        if (request.size() != sizeof(protocol::QueryInfo))
            return status(protocol::Status::badMessage, responseCapacity);
        const auto query = fromBytes<protocol::QueryInfo>(request);
        if (!validQuery(query, sizeof(protocol::ChannelMapInfo)))
            return status(protocol::Status::badMessage, responseCapacity);
        auto response = toBytes(protocol::Header {
            .code = static_cast<std::uint32_t>(protocol::Status::ok),
        });
        for (std::uint32_t id = query.startId;
             id < query.startId + query.count; ++id) {
            protocol::ChannelMapInfo info {
                .header = {.functionGroupNodeId = 0},
                .direction = id == protocol::inputChannelMapId
                    ? protocol::Direction::input
                    : protocol::Direction::output,
                .channels = protocol::channelCount,
                .positions = {},
            };
            info.positions[0] = static_cast<std::uint8_t>(
                protocol::ChannelPosition::frontLeft);
            info.positions[1] = static_cast<std::uint8_t>(
                protocol::ChannelPosition::frontRight);
            const auto bytes = toBytes(info);
            response.insert(response.end(), bytes.begin(), bytes.end());
        }
        if (responseCapacity < response.size())
            return status(protocol::Status::badMessage, responseCapacity);
        return complete(std::move(response));
    }
    case protocol::Request::pcmSetParameters: {
        if (request.size() != sizeof(protocol::PcmSetParameters))
            return status(protocol::Status::badMessage, responseCapacity);
        const auto parameters = fromBytes<protocol::PcmSetParameters>(request);
        if (parameters.header.streamId == protocol::inputStreamId) {
            return processCaptureControl(
                header.code, request, responseCapacity);
        }
        if (!validStreamHeader(parameters.header))
            return status(protocol::Status::badMessage, responseCapacity);
        if (deferredTransfers_ != 0)
            return status(protocol::Status::ioError, responseCapacity);
        if (state_ == StreamState::running ||
            state_ == StreamState::stopped ||
            !supportedParameters(
                parameters, protocol::channelCount, protocol::channelCount)) {
            return status(protocol::Status::notSupported, responseCapacity);
        }
        PlaybackParameters selected {
            .bufferBytes = parameters.bufferBytes,
            .periodBytes = parameters.periodBytes,
            .sampleRate = protocol::sampleRate,
            .channels = protocol::channelCount,
            .bytesPerSample = protocol::bytesPerSample,
        };
        if (!sink_->configure(selected))
            return status(protocol::Status::ioError, responseCapacity);
        parameters_ = selected;
        dropPreparedPeriods();
        state_ = StreamState::configured;
        return status(protocol::Status::ok, responseCapacity);
    }
    case protocol::Request::pcmPrepare:
    case protocol::Request::pcmRelease:
    case protocol::Request::pcmStart:
    case protocol::Request::pcmStop: {
        if (request.size() != sizeof(protocol::PcmHeader))
            return status(protocol::Status::badMessage, responseCapacity);
        const auto pcm = fromBytes<protocol::PcmHeader>(request);
        if (pcm.streamId == protocol::inputStreamId) {
            return processCaptureControl(
                header.code, request, responseCapacity);
        }
        if (!validStreamHeader(pcm))
            return status(protocol::Status::badMessage, responseCapacity);
        const auto command = static_cast<protocol::Request>(header.code);
        if (command == protocol::Request::pcmPrepare) {
            if ((state_ != StreamState::configured &&
                 state_ != StreamState::prepared &&
                 state_ != StreamState::released) ||
                !sink_->prepare()) {
                return status(protocol::Status::ioError, responseCapacity);
            }
            state_ = StreamState::prepared;
        } else if (command == protocol::Request::pcmStart) {
            if ((state_ != StreamState::prepared &&
                 state_ != StreamState::stopped) ||
                !sink_->start()) {
                return status(protocol::Status::ioError, responseCapacity);
            }
            state_ = StreamState::running;
            timePacedTransfers();
            announce(ActivityEvent::started);
            // The periods handed in while the stream only prepared reach it
            // now, in the order they came: the level changes they made, which
            // alternate from the level the output stands at, and the count
            // they leave.
            const auto changes = prepared_.changes;
            const auto frames = prepared_.tally.frames;
            const auto carry = prepared_.tally.carry;
            const auto periods = prepared_.periods;
            const bool any = prepared_.any;
            dropPreparedPeriods();
            for (std::size_t index = 0; index < changes; ++index) {
                announce(silenceActivity_ == ActivityEvent::silent
                        ? ActivityEvent::sound
                        : ActivityEvent::silent);
            }
            if (any) {
                silentFrames_ = frames;
                idleCarry_ = carry;
            }
            // The stream's time counts from here: the periods it holds cover
            // their length of it, up to its buffer, and the time before the
            // start counted for nothing.
            if (background_) {
                const auto now = clock_->now();
                const auto period = playbackPeriod();
                const auto limit = static_cast<std::int64_t>(outstandingLimit());
                settledAt_ = now;
                fedUntil_ = now + std::min(
                    coverLeft_ + period *
                        static_cast<std::int64_t>(std::min(
                            periods, outstandingLimit())),
                    period * limit);
                holdSeen_ = background_->hold();
            }
            coverLeft_ = {};
        } else if (command == protocol::Request::pcmStop) {
            if (state_ != StreamState::running)
                return status(protocol::Status::ioError, responseCapacity);
            // The time the stream ran was counted at the start of this call
            // and none after it counts; what the given periods still cover
            // waits for the start.
            const auto now = clock_->now();
            coverLeft_ = fedUntil_ > now
                ? std::chrono::duration_cast<std::chrono::nanoseconds>(
                      fedUntil_ - now)
                : std::chrono::nanoseconds {};
            sink_->stop();
            state_ = StreamState::stopped;
            for (auto& transfer : paced_)
                transfer.timed = false;
            announce(ActivityEvent::stopped);
        } else {
            if (state_ != StreamState::prepared &&
                state_ != StreamState::stopped) {
                return status(protocol::Status::ioError, responseCapacity);
            }
            sink_->release();
            state_ = StreamState::released;
            dropPreparedPeriods();
            coverLeft_ = {};
            // A release returns every queued period at once.
            for (const auto& transfer : paced_)
                ready_.push_back({.requestId = transfer.requestId});
            paced_.clear();
            announce(ActivityEvent::released);
        }
        rearmClock();
        return status(protocol::Status::ok, responseCapacity);
    }
    default:
        return status(protocol::Status::notSupported, responseCapacity);
    }
}

uml::virtio::VhostUserQueueResult VirtioSoundDevice::processTransmit(
    std::uint64_t requestId,
    std::span<const std::uint8_t> request,
    std::size_t responseCapacity)
{
    if (responseCapacity < sizeof(protocol::PcmStatus))
        return complete({});
    if (request.size() < sizeof(protocol::PcmTransfer))
        return complete(toBytes(protocol::PcmStatus {
            .status = protocol::Status::badMessage,
            .latencyBytes = 0,
        }));
    const auto transfer = fromBytes<protocol::PcmTransfer>(request);
    const auto pcm = request.subspan(sizeof(transfer));
    if (transfer.streamId != protocol::streamId ||
        (state_ != StreamState::prepared &&
         state_ != StreamState::running) ||
        pcm.size() != parameters_.periodBytes) {
        return complete(toBytes(protocol::PcmStatus {
            .status = protocol::Status::badMessage,
            .latencyBytes = 0,
        }));
    }
    // The guest has its buffer's worth of periods outstanding at most, whoever
    // holds them: a sink that discards, or a stream that waits to start, takes
    // no more than one that plays.
    if (deferredTransfers_ >= outstandingLimit())
        return {};
    const auto enqueueResult = sink_->enqueue(requestId, pcm);
    if (enqueueResult == PlaybackEnqueueResult::retry)
        return {};
    if (enqueueResult == PlaybackEnqueueResult::failed) {
        return complete(toBytes(protocol::PcmStatus {
            .status = protocol::Status::ioError,
            .latencyBytes = 0,
        }));
    }
    ++deferredTransfers_;
    if (background_) {
        const bool silent = digitalSilence(pcm);
        if (state_ == StreamState::running)
            countGiven(silent);
        else
            countPrepared(silent);
    }
    if (enqueueResult == PlaybackEnqueueResult::discarded)
        pace(requestId);
    return {
        .action = uml::virtio::VhostUserQueueAction::defer,
        .response = {},
    };
}

uml::virtio::VhostUserQueueResult VirtioSoundDevice::processQueue(
    std::uint32_t index,
    std::uint64_t requestId,
    std::span<const std::uint8_t> request,
    std::size_t responseCapacity)
{
    const Call call(*this);
    settleIdle(clock_->now());
    switch (index) {
    case protocol::controlQueue:
        return processControl(request, responseCapacity);
    case protocol::eventQueue:
        return {};
    case protocol::transmitQueue:
        return processTransmit(requestId, request, responseCapacity);
    case protocol::receiveQueue:
        return processReceive(request, responseCapacity);
    default:
        throw std::runtime_error("invalid Virtio Sound queue index");
    }
}

void VirtioSoundDevice::reset() noexcept
{
    const Call call(*this);
    // The output is back to released and sound in one publication, and then
    // the stream ends as the guest would end it.
    const bool running = state_ == StreamState::running;
    const bool live = running || state_ == StreamState::prepared ||
        state_ == StreamState::stopped;
    silentFrames_ = 0;
    idleCarry_ = 0;
    coverLeft_ = {};
    dropPreparedPeriods();
    if (background_) {
        streamActivity_ = ActivityEvent::released;
        silenceActivity_ = ActivityEvent::sound;
        background_->publishActivity({streamActivity_, silenceActivity_});
        if (running)
            background_->report(ActivityEvent::stopped, 0);
        if (live)
            background_->report(ActivityEvent::released, 0);
    }
    sink_->reset();
    capture_->reset();
    captureState_ = StreamState::unconfigured;
    captureParameters_ = {};
    captureBufferBytes_ = 0;
    captureCredit_ = 0;
    clock_->cancel();
    armed_.reset();
    state_ = StreamState::unconfigured;
    parameters_ = {};
    deferredTransfers_ = 0;
    paced_.clear();
    ready_.clear();
}

int VirtioSoundDevice::eventDescriptor() const noexcept
{
    const Call call(*this);
    return clock_->descriptor();
}

void VirtioSoundDevice::drainEventSource()
{
    const Call call(*this);
    clock_->drain();
    const auto now = clock_->now();
    // A deadline that has passed has fired; one still ahead is still armed,
    // and this wake was the sink's.
    if (armed_ && *armed_ <= now)
        armed_.reset();
    settleIdle(now);
    sink_->handleEvents();
    capture_->handleEvents();
    releasePacedTransfers(now);
    advanceCapture(now);
    rearmClock();
}

bool VirtioSoundDevice::takeQueueCompletion(
    uml::virtio::VhostUserQueueCompletion& completion)
{
    const Call call(*this);
    settleIdle(clock_->now());
    releasePacedTransfers(clock_->now());
    for (;;) {
        std::uint32_t latencyBytes {};
        auto outcome = PlaybackOutcome::played;
        std::uint64_t requestId {};
        if (!ready_.empty()) {
            requestId = ready_.front().requestId;
            ready_.pop_front();
        } else {
            PlaybackCompletion playback;
            if (!sink_->takeCompletion(playback)) {
                rearmClock();
                return false;
            }
            if (playback.outcome == PlaybackOutcome::discarded &&
                (state_ == StreamState::running ||
                    state_ == StreamState::prepared ||
                    state_ == StreamState::stopped)) {
                // The output dropped the period; the guest still waits for
                // a period of real time to pass, and a stream that has not
                // started, or is stopped, holds it until it runs again.
                pace(playback.requestId);
                continue;
            }
            requestId = playback.requestId;
            latencyBytes = playback.latencyBytes;
            outcome = playback.outcome;
        }
        if (deferredTransfers_ != 0)
            --deferredTransfers_;
        completion = {
            .requestId = requestId,
            .response = toBytes(protocol::PcmStatus {
                .status = outcome == PlaybackOutcome::failed
                    ? protocol::Status::ioError
                    : protocol::Status::ok,
                .latencyBytes = latencyBytes,
            }),
        };
        return true;
    }
}

std::chrono::nanoseconds VirtioSoundDevice::playbackPeriod() const noexcept
{
    const std::int64_t frames =
        parameters_.periodBytes / protocol::frameBytes;
    return std::chrono::nanoseconds(
        frames * 1'000'000'000LL / protocol::sampleRate);
}

void VirtioSoundDevice::pace(std::uint64_t requestId)
{
    PacedTransfer transfer {.requestId = requestId};
    if (state_ == StreamState::running) {
        playHead_ = std::max(playHead_, clock_->now()) + playbackPeriod();
        transfer.due = playHead_;
        transfer.timed = true;
    }
    paced_.push_back(transfer);
    rearmClock();
}

/* A stream that starts plays what it has queued from now on, one period
 * after another. */
void VirtioSoundDevice::timePacedTransfers()
{
    playHead_ = clock_->now();
    for (auto& transfer : paced_) {
        playHead_ += playbackPeriod();
        transfer.due = playHead_;
        transfer.timed = true;
    }
}

void VirtioSoundDevice::releasePacedTransfers(ClockTime now)
{
    while (!paced_.empty() && paced_.front().timed &&
           paced_.front().due <= now) {
        ready_.push_back({.requestId = paced_.front().requestId});
        paced_.pop_front();
    }
}

std::chrono::nanoseconds VirtioSoundDevice::capturePeriod() const noexcept
{
    const std::int64_t frames = captureParameters_.periodBytes /
        (captureParameters_.channels * captureParameters_.bytesPerSample);
    return std::chrono::nanoseconds(
        frames * 1'000'000'000LL / captureParameters_.sampleRate);
}

/* Credits the periods of real time that have passed since the last tick. */
void VirtioSoundDevice::advanceCapture(ClockTime now)
{
    if (captureState_ != StreamState::running || now < captureNextTick_)
        return;
    const auto period = capturePeriod();
    const auto elapsed = (now - captureNextTick_) / period + 1;
    captureNextTick_ += elapsed * period;
    const auto credit = static_cast<std::uint64_t>(captureCredit_) +
        static_cast<std::uint64_t>(elapsed) * captureParameters_.periodBytes;
    captureCredit_ = static_cast<std::uint32_t>(
        std::min<std::uint64_t>(credit, captureBufferBytes_));
}

void VirtioSoundDevice::rearmClock()
{
    std::optional<ClockTime> next;
    if (!paced_.empty() && paced_.front().timed)
        next = paced_.front().due;
    if (captureState_ == StreamState::running &&
        (!next || captureNextTick_ < *next)) {
        next = captureNextTick_;
    }
    // The minute's end, while a running stream could still reach it.
    if (const auto silence = silenceDeadline();
        silence && (!next || *silence < *next)) {
        next = silence;
    }
    if (next == armed_)
        return;
    armed_ = next;
    if (next)
        clock_->wakeAt(std::max(*next, clock_->now() + minimumWake));
    else
        clock_->cancel();
}

uml::virtio::VhostUserQueueResult VirtioSoundDevice::processCaptureControl(
    std::uint32_t code,
    std::span<const std::uint8_t> request,
    std::size_t responseCapacity)
{
    switch (static_cast<protocol::Request>(code)) {
    case protocol::Request::pcmSetParameters: {
        const auto parameters = fromBytes<protocol::PcmSetParameters>(request);
        if (captureState_ == StreamState::running ||
            captureState_ == StreamState::stopped ||
            !supportedParameters(parameters, 1, protocol::channelCount)) {
            return status(protocol::Status::notSupported, responseCapacity);
        }
        captureParameters_ = {
            .periodBytes = parameters.periodBytes,
            .sampleRate = protocol::sampleRate,
            .channels = parameters.channels,
            .bytesPerSample = protocol::bytesPerSample,
        };
        captureBufferBytes_ = parameters.bufferBytes;
        capture_->configure(captureParameters_);
        captureState_ = StreamState::configured;
        return status(protocol::Status::ok, responseCapacity);
    }
    case protocol::Request::pcmPrepare:
        if (captureState_ != StreamState::configured &&
            captureState_ != StreamState::prepared &&
            captureState_ != StreamState::released) {
            return status(protocol::Status::ioError, responseCapacity);
        }
        capture_->prepare();
        captureCredit_ = 0;
        captureState_ = StreamState::prepared;
        return status(protocol::Status::ok, responseCapacity);
    case protocol::Request::pcmStart:
        if (captureState_ != StreamState::prepared &&
            captureState_ != StreamState::stopped) {
            return status(protocol::Status::ioError, responseCapacity);
        }
        capture_->start();
        captureState_ = StreamState::running;
        captureCredit_ = 0;
        captureNextTick_ = clock_->now() + capturePeriod();
        break;
    case protocol::Request::pcmStop:
        if (captureState_ != StreamState::running)
            return status(protocol::Status::ioError, responseCapacity);
        capture_->stop();
        captureState_ = StreamState::stopped;
        captureCredit_ = 0;
        // The buffers still queued come back empty on the next pass.
        clock_->notify();
        break;
    case protocol::Request::pcmRelease:
        if (captureState_ != StreamState::prepared &&
            captureState_ != StreamState::stopped) {
            return status(protocol::Status::ioError, responseCapacity);
        }
        capture_->release();
        captureState_ = StreamState::released;
        captureCredit_ = 0;
        clock_->notify();
        break;
    default:
        return status(protocol::Status::notSupported, responseCapacity);
    }
    rearmClock();
    return status(protocol::Status::ok, responseCapacity);
}

/* A receive buffer is the data the guest asks for followed by a status. */
uml::virtio::VhostUserQueueResult VirtioSoundDevice::processReceive(
    std::span<const std::uint8_t> request,
    std::size_t responseCapacity)
{
    if (responseCapacity < sizeof(protocol::PcmStatus))
        return complete({});
    const auto reply = [&](protocol::Status value,
                           std::vector<std::uint8_t> pcm = {}) {
        const auto tail = toBytes(protocol::PcmStatus {
            .status = value,
            .latencyBytes = 0,
        });
        pcm.insert(pcm.end(), tail.begin(), tail.end());
        return complete(std::move(pcm));
    };
    if (request.size() < sizeof(protocol::PcmTransfer))
        return reply(protocol::Status::badMessage);
    const auto transfer = fromBytes<protocol::PcmTransfer>(request);
    if (transfer.streamId != protocol::inputStreamId)
        return reply(protocol::Status::badMessage);
    switch (captureState_) {
    case StreamState::prepared:
        // The driver queues its buffers before it starts the stream.
        return {};
    case StreamState::running:
        break;
    case StreamState::stopped:
    case StreamState::released:
        // A stream that is not recording returns its buffers without data.
        return reply(protocol::Status::ok);
    default:
        return reply(protocol::Status::badMessage);
    }
    const std::size_t pcmBytes = responseCapacity - sizeof(protocol::PcmStatus);
    if (pcmBytes != captureParameters_.periodBytes)
        return reply(protocol::Status::badMessage);
    advanceCapture(clock_->now());
    if (captureCredit_ < pcmBytes) {
        // The next period of real time has not passed yet; the clock wakes
        // the transport when it has.
        rearmClock();
        return {};
    }
    captureCredit_ -= captureParameters_.periodBytes;
    std::vector<std::uint8_t> pcm(pcmBytes);
    const auto filled = std::min(
        capture_->read(pcm), pcm.size());
    // What the source did not supply is silence.
    std::fill(pcm.begin() + static_cast<std::ptrdiff_t>(filled), pcm.end(), 0);
    return reply(protocol::Status::ok, std::move(pcm));
}

} // namespace uml::audio
