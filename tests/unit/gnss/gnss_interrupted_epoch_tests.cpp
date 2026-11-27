// SPDX-License-Identifier: GPL-2.0-or-later
//
// The test launcher's `interrupted:` source (darwin/device/gnss/test_source.hpp)
// behind the real GNSS device, read by the guest HAL's own parser and listener
// policy in the driver's 256-byte buffers. It is what the guest row
// tests/integration/android/run_android_gnss_listener.py relies on: the source
// takes an approximate position back in the second buffer of one epoch, the
// device closes that epoch with a no-fix sentence, and an NMEA listener must be
// given nothing of it. Neither the device nor the HAL is changed for the row.
// This test is GPL-2.0-or-later and includes the overlay's Apache-2.0 headers;
// the binary is built and run by the test suite only and is never distributed.

#include "gnss_device_guest.hpp"
#include "gnss_hal_reader.hpp"
#include "named_tests.hpp"
#include "require.hpp"
#include "test_source.hpp"
#include "watchdog.hpp"

#include <cstdint>
#include <cstdio>
#include <memory>
#include <string>
#include <vector>

namespace {

using namespace gnssdevicetest;
using uml::gnss::Fix;

constexpr double tokyo = 35.6895;
constexpr unsigned cutGroup = 3;

/* What iOS gives with reduced accuracy, and the launcher's form of it. */
Fix approximateFix()
{
    Fix fix;
    fix.latitude = tokyo;
    fix.longitude = 139.6917;
    fix.approximate = true;
    fix.altitude = 40.0;
    fix.ellipsoidalAltitude = 40.0;
    fix.horizontalAccuracy = 5000.0;
    fix.verticalAccuracy = 10.0;
    fix.speed = 2.0;
    fix.course = 90.0;
    return fix;
}

struct Query final {
    unsigned number {};
    unsigned group {};
    unsigned index {};
    long long utcMs {};
    long long gapMs {};
    bool withdrawn {};
};

/* The source's own record, as the launcher writes it to the runner. */
struct Record final {
    uml::gnss::RecordSink sink()
    {
        return [this](const std::string& line) { lines.push_back(line); };
    }

    std::vector<Query> queries() const
    {
        std::vector<Query> out;
        for (const auto& line : lines) {
            Query query;
            char answer[16] = {};
            if (std::sscanf(
                    line.c_str(),
                    "GNSS test source: query %u group %u index %u at %lld ms gap %lld ms: %15s",
                    &query.number, &query.group, &query.index, &query.utcMs, &query.gapMs,
                    answer) == 6) {
                query.withdrawn = std::string(answer) == "withdrawn";
                out.push_back(query);
            }
        }
        return out;
    }

    /* The queries of a group, as the answers the source gave. */
    std::string answers(unsigned group) const
    {
        std::string text;
        for (const auto& query : queries())
            if (query.group == group)
                text += query.withdrawn ? 'w' : 'f';
        return text;
    }

    std::vector<std::string> lines;
};

/* The guest as the transport serves it: power on, then one epoch a second. */
struct Run final {
    explicit Run(unsigned cut = cutGroup)
        : guest(uml::gnss::makeInterruptedSource(approximateFix(), cut, record.sink()))
    {
    }

    /* Lets one more epoch's second pass and reads it to the end. */
    void epoch()
    {
        guest.now += second;
        hal.next(guest);
    }

    Record record;
    Guest guest;
    Hal hal;
};

bool carriesAltitudeAndSpeedAsWritten(const nmea::Epoch& epoch)
{
    bool altitude = false;
    bool speed = false;
    for (const auto& sentence : epoch.sentences) {
        altitude |= sentence.find(",40.0,M") != std::string::npos;
        speed |= sentence.find("3.89") != std::string::npos;
    }
    return altitude && speed;
}

void theSecondBufferOfTheChosenEpochIsTheOneWithdrawn()
{
    Run run;
    run.guest.power(true);
    run.hal.drain(run.guest);
    for (unsigned epoch = 1; epoch <= cutGroup + 2; ++epoch)
        run.epoch();

    // The epochs before the cut are each a make and the two buffers; the cut
    // epoch's make and first buffer are answered, its second buffer is the
    // withdrawn one, and the device's new epoch is made and read to its end.
    for (unsigned group = 1; group < cutGroup; ++group)
        require(run.record.answers(group) == "fff");
    require(run.record.answers(cutGroup) == "ffwff");
    require(run.record.answers(cutGroup + 1) == "fff");
    require(run.record.answers(cutGroup + 2) == "fff");
    unsigned withdrawn = 0;
    for (const auto& query : run.record.queries())
        withdrawn += query.withdrawn ? 1U : 0U;
    require(withdrawn == 1);
}

void theCutEpochReachesTheParserAsAnEpochWithNoFixThatCarriesAPosition()
{
    Run run;
    run.guest.power(true);
    run.hal.drain(run.guest);
    for (unsigned epoch = 1; epoch <= cutGroup + 2; ++epoch)
        run.epoch();

    // The one epoch the parser ended with no fix: the cut one. As written it
    // carries the approximate fix's altitude and speed, so a policy that gave
    // an epoch with no fix to a listener as written would leak them.
    int torn = 0;
    for (const auto& epoch : run.hal.parsed) {
        if (epoch.position.fix_class != nmea::FixClass::none)
            continue;
        ++torn;
        require(andarium::gnss::carries_position(epoch));
        require(carriesAltitudeAndSpeedAsWritten(epoch));
    }
    require(torn == 1);
}

void aListenerIsGivenNothingOfTheCutEpochAndHearsTheOnesAfterIt()
{
    Run run;
    run.guest.power(true);
    run.hal.drain(run.guest);
    for (unsigned epoch = 1; epoch <= cutGroup + 2; ++epoch)
        run.epoch();

    // Not the altitude and not the speed of the approximate fix, in any
    // sentence the listener heard.
    require(!run.hal.listener.empty());
    for (const auto& sentence : run.hal.listener) {
        require(sentence.find(",40.0,M") == std::string::npos);
        require(sentence.find("3.89") == std::string::npos);
    }
    // And the epochs of the fix still arrive: before the cut and after it.
    int complete = 0;
    for (const auto& epoch : run.hal.parsed)
        complete += epoch.position.fix_class == nmea::FixClass::approximate ? 1 : 0;
    require(complete >= static_cast<int>(cutGroup) + 2);
    require(run.hal.positions.size() == static_cast<std::size_t>(complete));
}

void aStallBetweenTheBuffersMovesTheCutAndTheRecordShowsIt()
{
    Run run;
    run.guest.power(true);
    run.hal.drain(run.guest);
    for (unsigned epoch = 1; epoch < cutGroup; ++epoch)
        run.epoch();

    // A guest that takes the front of the cut epoch and nothing for more than
    // the gap that separates two epochs: the source cannot tell it from the
    // next epoch's first query, so the epoch is two groups, and neither is the
    // three queries (make, buffer 1, buffer 2) the cut counts.
    run.guest.now += second;
    while (!run.hal.read(run.guest))
        run.guest.serve();
    run.guest.now += uml::gnss::groupGapNs;
    run.hal.drain(run.guest);
    require(run.record.answers(cutGroup) == "ff");
    require(run.record.answers(cutGroup + 1) == "f");
    // The cut is still ahead, in a group that is not an epoch's three.
    require(run.record.answers(cutGroup).find('w') == std::string::npos);
}

void aPowerCycleStartsANewRunOfEpochsThatCutsOnceMore()
{
    Run run;
    run.guest.power(true);
    run.hal.drain(run.guest);
    for (unsigned epoch = 1; epoch <= cutGroup + 1; ++epoch)
        run.epoch();
    require(run.record.answers(cutGroup) == "ffwff");

    run.guest.power(false);
    run.guest.now += second;
    run.guest.power(true);
    run.hal.drain(run.guest);
    for (unsigned epoch = 1; epoch <= cutGroup + 1; ++epoch)
        run.epoch();

    // The record has both power-ons, each with its own numbering.
    int powerOns = 0;
    int withdrawals = 0;
    for (const auto& line : run.record.lines) {
        powerOns += line.find("power on at") != std::string::npos ? 1 : 0;
        withdrawals += line.find(": withdrawn") != std::string::npos ? 1 : 0;
    }
    require(powerOns == 2);
    require(withdrawals == 2);
}

} // namespace

int main()
{
    uml::testing::Watchdog watchdog("the GNSS interrupted-epoch tests", 120s);
    static constexpr uml::testing::NamedTest tests[] = {
        {"the-second-buffer-of-the-chosen-epoch-is-the-one-withdrawn",
         theSecondBufferOfTheChosenEpochIsTheOneWithdrawn},
        {"the-cut-epoch-has-no-fix-and-carries-a-position",
         theCutEpochReachesTheParserAsAnEpochWithNoFixThatCarriesAPosition},
        {"a-listener-is-given-nothing-of-the-cut-epoch",
         aListenerIsGivenNothingOfTheCutEpochAndHearsTheOnesAfterIt},
        {"a-stall-between-the-buffers-shows-in-the-record",
         aStallBetweenTheBuffersMovesTheCutAndTheRecordShowsIt},
        {"a-power-cycle-starts-a-new-run-that-cuts-once-more",
         aPowerCycleStartsANewRunOfEpochsThatCutsOnceMore},
    };
    return uml::testing::runNamedTests(tests);
}
