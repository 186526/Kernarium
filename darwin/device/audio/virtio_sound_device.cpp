// SPDX-License-Identifier: GPL-2.0-or-later

#include "virtio_sound_device.hpp"

#include "pcm_silence.hpp"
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

/* A request for `count` consecutive entries of `entrySize` bytes each, of
 * `available` entries, all of which exist. */
[[nodiscard]] bool validQuery(
    const protocol::QueryInfo& query,
    std::size_t entrySize,
    std::uint32_t available) noexcept
{
    return query.count != 0 && query.startId < available &&
        query.count <= available - query.startId &&
        query.size == entrySize;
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
    PlaybackSinkFactory secondSink,
    std::unique_ptr<CaptureSource> capture,
    std::shared_ptr<PeriodClock> clock,
    std::shared_ptr<AudioBackground> background)
    : teardown_(background)
    , capture_(std::move(capture))
    , clock_(std::move(clock))
    , background_(std::move(background))
{
    if (!sink || !secondSink) {
        throw std::invalid_argument(
            "Virtio Sound requires a playback sink for each stream");
    }
    playback_[0].sink = std::move(sink);
    // The second stream's output is made when the guest first sets the stream
    // up: until then nothing of it exists to claim the audio session.
    playback_[1].sink = makeNullPlaybackSink();
    playback_[1].make = std::move(secondSink);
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
    if (!hold.on)
        return;
    // Both outputs have applied the hold, and neither holds a claim.
    for (const auto& stream : playback_) {
        if (!stream.sink->quietUnderHold(hold.generation))
            return;
    }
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

std::size_t VirtioSoundDevice::outstandingLimit(
    const PlaybackStream& stream) noexcept
{
    if (stream.parameters.periodBytes == 0)
        return 0;
    return std::max<std::size_t>(
        1, stream.parameters.bufferBytes / stream.parameters.periodBytes);
}

bool VirtioSoundDevice::anyRunning() const noexcept
{
    return std::any_of(playback_.begin(), playback_.end(),
        [](const PlaybackStream& stream) {
            return stream.state == StreamState::running;
        });
}

bool VirtioSoundDevice::anyLive() const noexcept
{
    return std::any_of(playback_.begin(), playback_.end(),
        [](const PlaybackStream& stream) {
            return stream.state == StreamState::running ||
                stream.state == StreamState::prepared ||
                stream.state == StreamState::stopped;
        });
}

bool VirtioSoundDevice::runningSilent() const noexcept
{
    bool running = false;
    for (const auto& stream : playback_) {
        if (stream.state != StreamState::running)
            continue;
        if (stream.tally.level != ActivityEvent::silent)
            return false;
        running = true;
    }
    return running;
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

void VirtioSoundDevice::applySilence(
    PlaybackStream& stream, bool silent, std::uint64_t frames) noexcept
{
    if (fold(stream.tally, silent, frames))
        levelChanged(stream);
}

/* The output's silence follows its streams' counts. A stream's audible period
 * ends it at once, whichever stream gave it; it is said once the streams that
 * run have all counted their minute, so that a stream that plays is never
 * called silent because the other one is. The silence the output says stays
 * through the time no stream runs. */
void VirtioSoundDevice::levelChanged(const PlaybackStream& stream) noexcept
{
    if (stream.tally.level == ActivityEvent::sound) {
        if (silenceActivity_ == ActivityEvent::silent)
            announce(ActivityEvent::sound);
        return;
    }
    if (silenceActivity_ == ActivityEvent::sound && runningSilent())
        announce(ActivityEvent::silent);
}

void VirtioSoundDevice::settleLevel() noexcept
{
    if (silenceActivity_ == ActivityEvent::sound && runningSilent())
        announce(ActivityEvent::silent);
}

/* The count a stream that starts begins from. The output's silence is the one
 * the guest hears, so the stream agrees with it: a stream that starts while
 * the output is silent joins the silence, and only its own audible period ends
 * it, as with the one stream the output had; a stream whose own count is
 * silent that starts while the output is sound starts a fresh count, since an
 * audible period anywhere restarts the minute. With one stream its count is
 * always the output's, and nothing changes. */
VirtioSoundDevice::SilenceTally VirtioSoundDevice::entryTally(
    const PlaybackStream& stream) const noexcept
{
    if (silenceActivity_ == ActivityEvent::silent &&
        stream.tally.level != ActivityEvent::silent) {
        return {.frames = silenceFrames, .carry = 0,
            .level = ActivityEvent::silent};
    }
    if (silenceActivity_ == ActivityEvent::sound &&
        stream.tally.level == ActivityEvent::silent) {
        return {.frames = 0, .carry = 0, .level = ActivityEvent::sound};
    }
    return stream.tally;
}

/* The periods handed in while the stream prepared reach it as the running
 * count would fold them: the silent frames before the first audible period
 * first, against the count the stream starts with (which only the start knows:
 * the output's silence may have changed since the first of them came), then
 * that period, then the level changes the rest of them made, in their order. */
void VirtioSoundDevice::replayPrepared(
    PlaybackStream& stream, const PreparedPeriods& prepared) noexcept
{
    if (!prepared.any)
        return;
    if (prepared.leadFrames != 0 &&
        fold(stream.tally, true, prepared.leadFrames))
        levelChanged(stream);
    if (!prepared.audible)
        return;
    if (fold(stream.tally, false, 0))
        levelChanged(stream);
    auto level = ActivityEvent::sound;
    for (std::size_t index = 0; index < prepared.changes; ++index) {
        level = level == ActivityEvent::silent ? ActivityEvent::sound
                                               : ActivityEvent::silent;
        stream.tally.level = level;
        levelChanged(stream);
    }
    stream.tally = prepared.after;
}

/* Counts one period the guest gave a running stream, and says so once a minute
 * of digital silence has passed, and again when sound returns. The silence is a
 * fact of the output, not of one stream: the minute accumulates across the
 * streams the guest runs one after the other (one that is stopped, released and
 * opened again does not restart it), an audible period on any stream ends it,
 * and only a device reset starts the count over. Streams that run together each
 * count their own minute, and the output is silent when they all have. A
 * period counts when the guest gives it to the running stream, whatever the
 * output does with it after; the periods handed in while the stream only
 * prepared count in their order when it starts. The period also covers its own
 * length of the stream's time, up to the buffer's worth ahead of now, so that
 * the time after it is the only time in which the stream was given nothing. */
void VirtioSoundDevice::countGiven(PlaybackStream& stream, bool silent) noexcept
{
    if (!background_)
        return;
    const auto now = clock_->now();
    // The time with nothing given until this period is counted first: the
    // minute it completes is said before the sound that follows it.
    settleIdle(stream, now);
    applySilence(stream, silent,
        stream.parameters.periodBytes / protocol::frameBytes);
    const auto period = playbackPeriod(stream);
    stream.fedUntil = std::min(
        std::max(stream.fedUntil, now) + period,
        now + period * static_cast<std::int64_t>(outstandingLimit(stream)));
    rearmClock();
}

void VirtioSoundDevice::settleIdle(ClockTime now) noexcept
{
    for (auto& stream : playback_)
        settleIdle(stream, now);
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
void VirtioSoundDevice::settleIdle(PlaybackStream& stream, ClockTime now) noexcept
{
    if (!background_ || stream.state != StreamState::running)
        return;
    const auto hold = background_->hold();
    const bool begins = hold.on && !stream.holdSeen.on &&
        hold.generation == stream.holdSeen.generation + 1;
    const bool held = hold.on || stream.holdSeen.on ||
        hold.generation != stream.holdSeen.generation;
    stream.holdSeen = hold;
    if (held && !begins) {
        // The held time passes for nothing, and the time the given periods
        // still cover waits through it.
        if (stream.fedUntil > stream.settledAt)
            stream.fedUntil += now - stream.settledAt;
        stream.settledAt = std::max(stream.settledAt, now);
        return;
    }
    const auto from = std::max(stream.settledAt, stream.fedUntil);
    // Covered by the given periods, or counted below: the time is accounted
    // for, and a hold that begins here starts from this moment.
    stream.settledAt = std::max(stream.settledAt, now);
    if (now <= from)
        return;
    countIdle(stream,
        std::chrono::duration_cast<std::chrono::nanoseconds>(now - from));
}

/* Counts a span of idle time in frames. What is less than a frame is carried
 * to the next count, so that no pattern of short spans loses any time. More
 * than the minute saturates the count, and the rest is dropped. */
void VirtioSoundDevice::countIdle(
    PlaybackStream& stream, std::chrono::nanoseconds span) noexcept
{
    span = std::min(span, std::chrono::nanoseconds(std::chrono::minutes(2)));
    const auto units = stream.tally.carry +
        static_cast<std::uint64_t>(span.count()) * protocol::sampleRate;
    stream.tally.carry = units % unitsPerFrame;
    applySilence(stream, true, units / unitsPerFrame);
}

std::optional<ClockTime> VirtioSoundDevice::silenceDeadline(
    const PlaybackStream& stream) const noexcept
{
    // While the host holds the guest nothing counts, and the end of the hold
    // wakes the device.
    if (!background_ || stream.state != StreamState::running ||
        stream.tally.level == ActivityEvent::silent ||
        background_->hold().on) {
        return std::nullopt;
    }
    const auto remaining = silenceFrames > stream.tally.frames
        ? silenceFrames - stream.tally.frames
        : 0;
    const auto missing = remaining * unitsPerFrame;
    const auto units =
        missing > stream.tally.carry ? missing - stream.tally.carry : 0;
    // Rounded up, so that a wake on the deadline finds all of it past.
    return std::max(stream.settledAt, stream.fedUntil) +
        std::chrono::nanoseconds(static_cast<std::int64_t>(
            (units + protocol::sampleRate - 1) / protocol::sampleRate));
}

/* A period handed in while the stream only prepared is kept as far as the
 * start needs it (PreparedPeriods), and nothing is said until the start,
 * which folds them against the count the stream starts with: nothing counts
 * between the first of them and the start, and the output's silence may
 * change meanwhile. */
void VirtioSoundDevice::countPrepared(
    PlaybackStream& stream, bool silent) noexcept
{
    auto& prepared = stream.prepared;
    prepared.any = true;
    ++prepared.periods;
    const std::uint64_t frames =
        stream.parameters.periodBytes / protocol::frameBytes;
    if (!prepared.audible) {
        if (silent) {
            prepared.leadFrames += frames;
            return;
        }
        prepared.audible = true;
        prepared.after = {
            .frames = 0, .carry = 0, .level = ActivityEvent::sound};
        return;
    }
    if (fold(prepared.after, silent, frames))
        ++prepared.changes;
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
        .channelMaps = protocol::channelMapCount,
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
        if (!validQuery(query, sizeof(protocol::PcmInfo),
                protocol::streamCount))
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
        if (!validQuery(query, sizeof(protocol::ChannelMapInfo),
                protocol::channelMapCount))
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
        const auto index = playbackIndex(parameters.header.streamId);
        if (!index)
            return status(protocol::Status::badMessage, responseCapacity);
        return processPlaybackControl(
            playback_[*index], header.code, request, responseCapacity);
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
        const auto index = playbackIndex(pcm.streamId);
        if (!index)
            return status(protocol::Status::badMessage, responseCapacity);
        return processPlaybackControl(
            playback_[*index], header.code, request, responseCapacity);
    }
    default:
        return status(protocol::Status::notSupported, responseCapacity);
    }
}

/* The playback stream a request names, by the index of its output: stream 0 is
 * the first and stream 2 the second. */
std::optional<std::size_t> VirtioSoundDevice::playbackIndex(
    std::uint32_t streamId) noexcept
{
    for (std::size_t index = 0; index < protocol::playbackStreamCount; ++index) {
        if (protocol::playbackStreamIds[index] == streamId)
            return index;
    }
    return std::nullopt;
}

uml::virtio::VhostUserQueueResult VirtioSoundDevice::processPlaybackControl(
    PlaybackStream& stream,
    std::uint32_t code,
    std::span<const std::uint8_t> request,
    std::size_t responseCapacity)
{
    // The other playback stream, whose state decides what the output as a
    // whole reports.
    const auto& other = playback_[&stream == &playback_[0] ? 1 : 0];
    switch (static_cast<protocol::Request>(code)) {
    case protocol::Request::pcmSetParameters: {
        const auto parameters = fromBytes<protocol::PcmSetParameters>(request);
        if (stream.deferredTransfers != 0)
            return status(protocol::Status::ioError, responseCapacity);
        if (stream.state == StreamState::running ||
            stream.state == StreamState::stopped ||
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
        // The output of a stream that has none yet is made now.
        if (stream.make && !stream.made) {
            auto made = stream.make();
            if (!made)
                return status(protocol::Status::ioError, responseCapacity);
            stream.idle = std::move(stream.sink);
            stream.sink = std::move(made);
            stream.made = true;
        }
        if (!stream.sink->configure(selected))
            return status(protocol::Status::ioError, responseCapacity);
        stream.parameters = selected;
        dropPreparedPeriods(stream);
        stream.state = StreamState::configured;
        return status(protocol::Status::ok, responseCapacity);
    }
    case protocol::Request::pcmPrepare:
    case protocol::Request::pcmRelease:
    case protocol::Request::pcmStart:
    case protocol::Request::pcmStop: {
        const auto command = static_cast<protocol::Request>(code);
        if (command == protocol::Request::pcmPrepare) {
            if ((stream.state != StreamState::configured &&
                 stream.state != StreamState::prepared &&
                 stream.state != StreamState::released) ||
                !stream.sink->prepare()) {
                return status(protocol::Status::ioError, responseCapacity);
            }
            stream.state = StreamState::prepared;
        } else if (command == protocol::Request::pcmStart) {
            if ((stream.state != StreamState::prepared &&
                 stream.state != StreamState::stopped) ||
                !stream.sink->start()) {
                return status(protocol::Status::ioError, responseCapacity);
            }
            stream.state = StreamState::running;
            timePacedTransfers(stream);
            // The output starts when its first stream does.
            if (other.state != StreamState::running)
                announce(ActivityEvent::started);
            // The stream joins the output's silence (entryTally), and the
            // periods handed in while it only prepared reach it now, in the
            // order they came, against the count it starts with.
            const auto prepared = stream.prepared;
            dropPreparedPeriods(stream);
            stream.tally = entryTally(stream);
            replayPrepared(stream, prepared);
            // The stream runs: the streams that run agree on the silence.
            settleLevel();
            // The stream's time counts from here: the periods it holds cover
            // their length of it, up to its buffer, and the time before the
            // start counted for nothing.
            if (background_) {
                const auto now = clock_->now();
                const auto period = playbackPeriod(stream);
                const auto limit =
                    static_cast<std::int64_t>(outstandingLimit(stream));
                stream.settledAt = now;
                stream.fedUntil = now + std::min(
                    stream.coverLeft + period *
                        static_cast<std::int64_t>(std::min(
                            prepared.periods, outstandingLimit(stream))),
                    period * limit);
                stream.holdSeen = background_->hold();
            }
            stream.coverLeft = {};
        } else if (command == protocol::Request::pcmStop) {
            if (stream.state != StreamState::running)
                return status(protocol::Status::ioError, responseCapacity);
            // The time the stream ran was counted at the start of this call
            // and none after it counts; what the given periods still cover
            // waits for the start.
            const auto now = clock_->now();
            stream.coverLeft = stream.fedUntil > now
                ? std::chrono::duration_cast<std::chrono::nanoseconds>(
                      stream.fedUntil - now)
                : std::chrono::nanoseconds {};
            stream.sink->stop();
            stream.state = StreamState::stopped;
            for (auto& transfer : stream.paced)
                transfer.timed = false;
            // The output stops when its last running stream does.
            if (other.state != StreamState::running)
                announce(ActivityEvent::stopped);
            settleLevel();
        } else {
            if (stream.state != StreamState::prepared &&
                stream.state != StreamState::stopped) {
                return status(protocol::Status::ioError, responseCapacity);
            }
            stream.sink->release();
            stream.state = StreamState::released;
            dropPreparedPeriods(stream);
            stream.coverLeft = {};
            // A release returns every queued period at once.
            for (const auto& transfer : stream.paced)
                stream.ready.push_back({.requestId = transfer.requestId});
            stream.paced.clear();
            // The output is released when no stream is left to run or to
            // start again.
            if (other.state != StreamState::running &&
                other.state != StreamState::stopped) {
                announce(ActivityEvent::released);
            }
            settleLevel();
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
    const auto index = playbackIndex(transfer.streamId);
    if (!index ||
        (playback_[*index].state != StreamState::prepared &&
         playback_[*index].state != StreamState::running) ||
        pcm.size() != playback_[*index].parameters.periodBytes) {
        return complete(toBytes(protocol::PcmStatus {
            .status = protocol::Status::badMessage,
            .latencyBytes = 0,
        }));
    }
    auto& stream = playback_[*index];
    // The guest has its buffer's worth of periods outstanding at most, whoever
    // holds them: a sink that discards, or a stream that waits to start, takes
    // no more than one that plays.
    if (stream.deferredTransfers >= outstandingLimit(stream))
        return {};
    const auto enqueueResult = stream.sink->enqueue(requestId, pcm);
    if (enqueueResult == PlaybackEnqueueResult::retry)
        return {};
    if (enqueueResult == PlaybackEnqueueResult::failed) {
        return complete(toBytes(protocol::PcmStatus {
            .status = protocol::Status::ioError,
            .latencyBytes = 0,
        }));
    }
    ++stream.deferredTransfers;
    if (background_) {
        const bool silent = digitalSilence(pcm);
        if (stream.state == StreamState::running)
            countGiven(stream, silent);
        else
            countPrepared(stream, silent);
    }
    if (enqueueResult == PlaybackEnqueueResult::discarded)
        pace(stream, requestId);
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
    // the streams end as the guest would end them.
    const bool running = anyRunning();
    const bool live = anyLive();
    for (auto& stream : playback_) {
        stream.tally = {};
        stream.coverLeft = {};
        dropPreparedPeriods(stream);
    }
    if (background_) {
        streamActivity_ = ActivityEvent::released;
        silenceActivity_ = ActivityEvent::sound;
        background_->publishActivity({streamActivity_, silenceActivity_});
        if (running)
            background_->report(ActivityEvent::stopped, 0);
        if (live)
            background_->report(ActivityEvent::released, 0);
    }
    for (auto& stream : playback_) {
        stream.sink->reset();
        if (stream.made) {
            // The output goes with the guest it served; the next one is made
            // when the next guest sets the stream up.
            auto served = std::move(stream.sink);
            stream.sink = std::move(stream.idle);
            stream.made = false;
            served.reset();
        }
        stream.state = StreamState::unconfigured;
        stream.parameters = {};
        stream.deferredTransfers = 0;
        stream.paced.clear();
        stream.ready.clear();
    }
    capture_->reset();
    captureState_ = StreamState::unconfigured;
    captureParameters_ = {};
    captureBufferBytes_ = 0;
    captureCredit_ = 0;
    clock_->cancel();
    armed_.reset();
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
    for (auto& stream : playback_)
        stream.sink->handleEvents();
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
    for (auto& stream : playback_) {
        if (takeStreamCompletion(stream, completion))
            return true;
    }
    rearmClock();
    return false;
}

/* The next period of one stream that has completed, the ones the device
 * completes itself first. */
bool VirtioSoundDevice::takeStreamCompletion(
    PlaybackStream& stream,
    uml::virtio::VhostUserQueueCompletion& completion)
{
    for (;;) {
        std::uint32_t latencyBytes {};
        auto outcome = PlaybackOutcome::played;
        std::uint64_t requestId {};
        if (!stream.ready.empty()) {
            requestId = stream.ready.front().requestId;
            stream.ready.pop_front();
        } else {
            PlaybackCompletion playback;
            if (!stream.sink->takeCompletion(playback))
                return false;
            if (playback.outcome == PlaybackOutcome::discarded &&
                (stream.state == StreamState::running ||
                    stream.state == StreamState::prepared ||
                    stream.state == StreamState::stopped)) {
                // The output dropped the period; the guest still waits for
                // a period of real time to pass, and a stream that has not
                // started, or is stopped, holds it until it runs again.
                pace(stream, playback.requestId);
                continue;
            }
            requestId = playback.requestId;
            latencyBytes = playback.latencyBytes;
            outcome = playback.outcome;
        }
        if (stream.deferredTransfers != 0)
            --stream.deferredTransfers;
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

std::chrono::nanoseconds VirtioSoundDevice::playbackPeriod(
    const PlaybackStream& stream) noexcept
{
    const std::int64_t frames =
        stream.parameters.periodBytes / protocol::frameBytes;
    return std::chrono::nanoseconds(
        frames * 1'000'000'000LL / protocol::sampleRate);
}

void VirtioSoundDevice::pace(PlaybackStream& stream, std::uint64_t requestId)
{
    PacedTransfer transfer {.requestId = requestId};
    if (stream.state == StreamState::running) {
        stream.playHead =
            std::max(stream.playHead, clock_->now()) + playbackPeriod(stream);
        transfer.due = stream.playHead;
        transfer.timed = true;
    }
    stream.paced.push_back(transfer);
    rearmClock();
}

/* A stream that starts plays what it has queued from now on, one period
 * after another. */
void VirtioSoundDevice::timePacedTransfers(PlaybackStream& stream)
{
    stream.playHead = clock_->now();
    for (auto& transfer : stream.paced) {
        stream.playHead += playbackPeriod(stream);
        transfer.due = stream.playHead;
        transfer.timed = true;
    }
}

void VirtioSoundDevice::releasePacedTransfers(ClockTime now)
{
    for (auto& stream : playback_) {
        while (!stream.paced.empty() && stream.paced.front().timed &&
               stream.paced.front().due <= now) {
            stream.ready.push_back({.requestId = stream.paced.front().requestId});
            stream.paced.pop_front();
        }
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
    const auto earlier = [&next](ClockTime time) {
        if (!next || time < *next)
            next = time;
    };
    for (const auto& stream : playback_) {
        if (!stream.paced.empty() && stream.paced.front().timed)
            earlier(stream.paced.front().due);
    }
    if (captureState_ == StreamState::running)
        earlier(captureNextTick_);
    // The minute's end, while a running stream could still reach it.
    for (const auto& stream : playback_) {
        if (const auto silence = silenceDeadline(stream))
            earlier(*silence);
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
