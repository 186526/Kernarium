// SPDX-License-Identifier: GPL-2.0-or-later

#include "named_tests.hpp"
#include "require.hpp"
#include "test_source.hpp"

#include <cstdint>
#include <memory>
#include <string>

namespace {

using uml::gnss::FixSource;
using uml::testing::require;

constexpr std::int64_t second = 1'000'000'000;
constexpr std::int64_t start = 1'794'318'330 * second;

std::unique_ptr<FixSource> make(const std::string& specification)
{
    std::string error;
    auto source = uml::gnss::makeTestLocationSource(specification, error);
    require((source != nullptr) == error.empty());
    return source;
}

void silentReportsOnceAtPowerOnAndIsHeld()
{
    auto source = make("silent:35.5,139.5,10,6");
    // Nothing is reported before the guest powers its receiver.
    require(!source->latest(start));
    source->powerChanged(true, start);
    auto fix = source->latest(start + second);
    require(fix && !fix->approximate && fix->latitude == 35.5 && fix->longitude == 139.5);
    require(fix->utcNs == start && fix->altitude == 10.0 && fix->horizontalAccuracy == 6.0);
    // Held as any host fix is: its time stays, its accuracy grows after ten
    // seconds, and it goes after twenty minutes.
    fix = source->latest(start + 20 * second);
    require(fix && fix->utcNs == start && fix->horizontalAccuracy == 6.0 + 15.0);
    require(source->latest(start + 20 * 60 * second).has_value());
    require(!source->latest(start + 20 * 60 * second + 1));
    // A power-off forgets it, and a power-on reports it again, dated then.
    source->powerChanged(false, start + 30 * second);
    require(!source->latest(start + 31 * second));
    source->powerChanged(true, start + 40 * second);
    fix = source->latest(start + 41 * second);
    require(fix && fix->utcNs == start + 40 * second && fix->horizontalAccuracy == 6.0);
}

void takesTheProductFormsToo()
{
    auto source = make("fixed:35.5,139.5");
    const auto fix = source->latest(start);
    require(fix && fix->latitude == 35.5 && fix->utcNs == start);
    require(make("approximate:48.85,2.35")->latest(start)->approximate);
}

void refusesABadSilentForm()
{
    for (const char* bad : {
             "silent", "silent:", "silent:1", "silent:91,0", "silent:1,2,3,0",
             "silent:1,2,3,4,5", "silent:abc,1", "silent:1,nan", "silentfixed:1,2"}) {
        std::string error;
        require(uml::gnss::makeTestLocationSource(bad, error) == nullptr);
        require(!error.empty());
        // It names the form it was given.
        if (std::string(bad).starts_with("silent:"))
            require(error == "expected silent:LAT,LON[,ALT[,ACC]]");
    }
}

} // namespace

int main()
{
    static constexpr uml::testing::NamedTest tests[] = {
        {"silent-reports-once-at-power-on-and-is-held", silentReportsOnceAtPowerOnAndIsHeld},
        {"takes-the-product-forms-too", takesTheProductFormsToo},
        {"refuses-a-bad-silent-form", refusesABadSilentForm},
    };
    return uml::testing::runNamedTests(tests);
}
