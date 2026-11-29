// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * The internal switch between the two A64 JIT backends: DARWIN_UML_A64_JIT_BACKEND
 * names `v2` or `legacy`, the default and every other word is `legacy`, and an
 * executor takes its backend from the options it is made with.
 */
#include "jit_test_support.hpp"
#include "cpu/arm64/jit/jit_executor.hpp"
#include "cpu/engine.hpp"

#include <cstdlib>
#include <string_view>

using namespace uml::emulator::tests;

namespace {

using uml::cpu::JitBackend;
using uml::cpu::arm64::JitExecutor;
using uml::cpu::arm64::JitExecutorOptions;

constexpr const char *variable = "DARWIN_UML_A64_JIT_BACKEND";

void the_words_name_their_backend()
{
	require(uml::cpu::parse_jit_backend("v2") == JitBackend::v2);
	require(uml::cpu::parse_jit_backend("legacy") == JitBackend::legacy);
	for (const std::string_view other :
	     {"", "V2", "v2 ", " v2", "v", "v22", "2", "gadgets", "on", "1"})
		require(uml::cpu::parse_jit_backend(other) == JitBackend::legacy);
}

void the_environment_selects_a_configurations_backend()
{
	require(::unsetenv(variable) == 0);
	require(uml::cpu::jit_backend_from_environment() == JitBackend::legacy);
	require(uml::cpu::EngineConfiguration{}.jit_backend == JitBackend::legacy);
	require(::setenv(variable, "v2", 1) == 0);
	require(uml::cpu::jit_backend_from_environment() == JitBackend::v2);
	require(uml::cpu::EngineConfiguration{}.jit_backend == JitBackend::v2);
	require(::setenv(variable, "legacy", 1) == 0);
	require(uml::cpu::EngineConfiguration{}.jit_backend == JitBackend::legacy);
	require(::setenv(variable, "bogus", 1) == 0);
	require(uml::cpu::EngineConfiguration{}.jit_backend == JitBackend::legacy);
	require(::unsetenv(variable) == 0);
}

void an_executor_keeps_the_backend_of_its_options()
{
	require(::unsetenv(variable) == 0);
	{
		JitExecutor executor;
		require(executor.backend() == JitBackend::legacy);
	}
	{
		JitExecutor executor{JitExecutorOptions{.jit_backend = JitBackend::v2}};
		require(executor.backend() == JitBackend::v2);
	}
	{
		JitExecutor executor{
			JitExecutorOptions{.jit_backend = JitBackend::legacy}};
		require(executor.backend() == JitBackend::legacy);
	}
	/* A configuration made under the variable carries it into the executor. */
	require(::setenv(variable, "v2", 1) == 0);
	{
		JitExecutor executor{JitExecutorOptions{}};
		require(executor.backend() == JitBackend::v2);
	}
	require(::unsetenv(variable) == 0);
}

} // namespace

int main()
{
	require(jit_available() == 1);
	the_words_name_their_backend();
	the_environment_selects_a_configurations_backend();
	an_executor_keeps_the_backend_of_its_options();
	return 0;
}
