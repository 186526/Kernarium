// SPDX-License-Identifier: GPL-2.0-or-later

#include "KernariumAudioOutput.hpp"
#include "require.hpp"

#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace {

using kernarium::audiooutput::OutputRequest;
using kernarium::audiooutput::parseOutput;
using uml::testing::require;

/* A launch that says nothing gets the host's output, and so does one that
 * states it: a test whose subject is the real output route says "host". */
void test_a_launch_that_asks_for_nothing_gets_the_host_output()
{
    require(parseOutput(nullptr) == OutputRequest::host,
        "an unset variable is the host's output");
    require(parseOutput("") == OutputRequest::host,
        "an empty variable is the host's output");
    require(parseOutput("host") == OutputRequest::host,
        "host states the host's output");
}

/* Only "null" asks for the silent output. */
void test_null_asks_for_the_null_output()
{
    require(parseOutput("null") == OutputRequest::null,
        "null is the null output");
}

/* Anything else is the driver's mistake. It is reported and acts as no
 * request, so a misspelt value never silences a run by guesswork. */
void test_anything_else_is_a_mistake()
{
    for (const char* value : {"Null", "NULL", "none", "silent", "mute", "off",
             "0", "1", "true", " null", "null ", "nul", "host ", "Host"})
        require(parseOutput(value) == OutputRequest::invalid, value);
}

/* The name a driver sets is part of the contract, and the packaging script and
 * the archive check look for it. */
void test_the_name_is_the_documented_one()
{
    require(std::strcmp(kernarium::audiooutput::outputVariable,
                "KERNARIUM_AUDIO_OUTPUT") == 0,
        "the variable's name");
}

} // namespace

int main()
{
    test_a_launch_that_asks_for_nothing_gets_the_host_output();
    test_null_asks_for_the_null_output();
    test_anything_else_is_a_mistake();
    test_the_name_is_the_documented_one();
    std::puts("audio output tests passed");
    return EXIT_SUCCESS;
}
