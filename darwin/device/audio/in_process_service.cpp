// SPDX-License-Identifier: GPL-2.0-or-later

#include "in_process_service.hpp"

#include "capture_source.hpp"
#include "microphone_capture_source.hpp"
#include "period_clock.hpp"
#include "playback_sink.hpp"
#include "vhost_user_server.hpp"
#include "virtio_sound_device.hpp"

namespace uml::audio {

std::unique_ptr<uml::gpu::InProcessVhostUserService> makeInProcessService(
    const ServiceOptions& options)
{
    return std::make_unique<uml::gpu::InProcessVhostUserService>(
        "Virtio Sound", "uml-audio", [options] {
            // The device's construction is busy from its first statement: the
            // host's hold does not stop its thread between the sink, the
            // microphone source and the device, whose constructors take locks
            // that other threads use.
            const AudioBackground::HoldBusy busy(options.background);
            auto clock = makePeriodClock();
            auto sink = options.output == OutputMode::null
                ? makeNullPlaybackSink()
                : makeApplePlaybackSink(clock, options.background);
            auto capture = options.microphone
                ? makeMicrophoneCaptureSource(
                      options.microphone, makeAppleMicrophoneInput(), clock)
                : makeSilentCaptureSource();
            return std::make_unique<VirtioSoundDevice>(
                std::move(sink), std::move(capture), std::move(clock),
                options.background);
        });
}

} // namespace uml::audio
