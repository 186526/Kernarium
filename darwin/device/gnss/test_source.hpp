// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "fix.hpp"

#include <memory>
#include <string>
#include <string_view>

namespace uml::gnss {

/* The `--location` values of the test launcher (`uml-darwin-gnss-test`), which
 * no product launcher links: everything makeSyntheticSource names, and
 *   silent:LAT,LON[,ALT[,ACC]]  the `fixed:` fix, reported once at the
 *                               guest's power-on and then held as a host
 *                               that stands still holds it (fix.hpp)
 * A power-off forgets it, and the next power-on reports it again, dated then.
 * Returns null and sets `error` for any other value. */
[[nodiscard]] std::unique_ptr<FixSource> makeTestLocationSource(
    std::string_view specification,
    std::string& error);

} // namespace uml::gnss
