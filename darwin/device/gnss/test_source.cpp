// SPDX-License-Identifier: GPL-2.0-or-later

#include "test_source.hpp"

#include "synthetic_source.hpp"

#include <optional>
#include <utility>

namespace uml::gnss {
namespace {

class SilentSource final : public FixSource {
public:
    explicit SilentSource(std::unique_ptr<FixSource> reported)
        : reported_(std::move(reported))
    {
    }

    std::optional<Fix> latest(std::int64_t nowUtcNs) override
    {
        return fix_ ? heldFix(*fix_, ageOf(fix_->utcNs, nowUtcNs)) :
                      std::nullopt;
    }

    void powerChanged(bool powered, std::int64_t nowUtcNs) override
    {
        // The one report is dated at the power-on.
        fix_ = powered ? reported_->latest(nowUtcNs) : std::nullopt;
    }

private:
    std::unique_ptr<FixSource> reported_;
    std::optional<Fix> fix_;
};

constexpr std::string_view silentPrefix = "silent:";
constexpr std::string_view fixedPrefix = "fixed:";

} // namespace

std::unique_ptr<FixSource> makeTestLocationSource(
    std::string_view specification,
    std::string& error)
{
    if (!specification.starts_with(silentPrefix))
        return makeSyntheticSource(specification, error);
    std::string fixed(fixedPrefix);
    fixed += specification.substr(silentPrefix.size());
    auto reported = makeSyntheticSource(fixed, error);
    if (reported == nullptr) {
        // The error names the form that was parsed.
        if (const auto at = error.find(fixedPrefix); at != std::string::npos)
            error.replace(at, fixedPrefix.size(), silentPrefix);
        return nullptr;
    }
    return std::make_unique<SilentSource>(std::move(reported));
}

} // namespace uml::gnss
