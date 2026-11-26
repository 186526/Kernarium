// SPDX-License-Identifier: GPL-2.0-or-later

/* What a release says it is, as a launch states it to the emulator: the
 * manifest's ID (the top-level one, whatever the nested objects hold), the
 * SHA-256 of the manifest's bytes and the layout's digest of the system
 * partition. Every value here is synthetic. */

#include "android_boot.hpp"
#include "android_release_identity.hpp"
#include "require.hpp"
#include "scratch_directory.hpp"

#include <CommonCrypto/CommonDigest.h>

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <optional>
#include <string>
#include <string_view>

namespace {

namespace android = uml::android;
namespace fs = std::filesystem;
using uml::testing::require;

constexpr std::string_view manifestText =
	"{\"release_id\": \"r-test.1\", \"producer\": {\"release_id\": "
	"\"decoy\", \"n\": [1, 2.5e3, null]}, \"ok\": true}\n";
/* sha256sum of manifestText. */
constexpr std::string_view manifestDigest =
	"36e2bad6e3d7b5ee6890f1c539fb31f9db3ae5c1ea6be3e600a93f7ddfde9f1f";

void write(const fs::path &path, std::string_view text)
{
	std::ofstream file(path, std::ios::binary | std::ios::trunc);
	file.write(text.data(), static_cast<std::streamsize>(text.size()));
}

void testTopLevelString()
{
	const auto member = [](std::string_view text, std::string_view key) {
		return android::topLevelString(text, key);
	};
	require(member(manifestText, "release_id") == "r-test.1",
		"the top-level member was not the one read");
	require(member("{\"a\": {\"k\": \"inner\"}, \"k\": \"outer\"}", "k") ==
			"outer",
		"a nested member was read for the top-level one");
	require(member("{\"a\": [{\"k\": \"inner\"}]}", "k") == std::nullopt,
		"a member of an array was read");
	require(member("{\"k\": 7}", "k") == std::nullopt,
		"a number was read as a string");
	require(member("{\"k\": \"a\\\"b\"}", "k") == std::nullopt,
		"a string with an escape was read");
	require(member("{\"k\": \"a\", \"k\": \"a\"}", "k") == std::nullopt,
		"a repeated member was read");
	require(member("{\"k\": \"a\"} x", "k") == std::nullopt,
		"text after the document was read past");
	require(member("{\"k\": \"a\"", "k") == std::nullopt,
		"a document that ends early was read");
	require(member("{\"k\": \"a\", \"b\": [1, {\"c\": true}", "k") ==
			std::nullopt,
		"an unclosed nested value was read past");
	require(member("[\"k\"]", "k") == std::nullopt,
		"an array was read as an object");
	require(member("{}", "k") == std::nullopt, "an empty object had a member");
	require(member("{\"a\": \"x\\\\\", \"k\": \"b\"}", "k") == "b",
		"an escaped backslash ended a string early");
	require(member("{\"k\" : \"v\" , \"z\" : false }", "k") == "v",
		"spaces around the members were not skipped");
}

std::string sha256Hex(std::string_view text)
{
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256(text.data(), static_cast<CC_LONG>(text.size()), digest);
	static constexpr char digits[] = "0123456789abcdef";
	std::string hex;
	for (const unsigned char byte : digest) {
		hex.push_back(digits[byte >> 4U]);
		hex.push_back(digits[byte & 15U]);
	}
	return hex;
}

void testTopLevelObject()
{
	const auto object = [](std::string_view text, std::string_view key) {
		return android::topLevelObject(text, key);
	};
	require(object("{\"a\": 1, \"o\": {\"k\": \"v\", \"n\": [1, {}]}, \"z\": 2}",
		       "o") == std::string_view{"{\"k\": \"v\", \"n\": [1, {}]}"},
		"the object member was not read whole");
	require(object("{\"o\": {}}", "o") == std::string_view{"{}"},
		"an empty object member was not read");
	require(object("{\"a\": {\"o\": {\"k\": 1}}}", "o") == std::nullopt,
		"a nested object was read for the top-level member");
	require(object("{\"o\": \"text\"}", "o") == std::nullopt,
		"a string was read as an object");
	require(object("{\"o\": [{}]}", "o") == std::nullopt,
		"an array was read as an object");
	require(object("{\"o\": {}, \"o\": {}}", "o") == std::nullopt,
		"a repeated object member was read");
	require(object("{\"o\": {}} x", "o") == std::nullopt,
		"text after the document was read past");
	require(object("{\"o\": {\"k\": 1}", "o") == std::nullopt,
		"a document that ends early was read");
	require(object("{\"o\" : { \"k\" : 1 } , \"z\" : false }", "o") ==
			std::string_view{"{ \"k\" : 1 }"},
		"spaces around the members were not skipped");
	require(object("{}", "o") == std::nullopt, "an empty object had a member");
}

/* An unsigned proof that staging completed names the manifest it was staged
 * from, which is the file an artifact is made from; no other manifest can
 * state one. */
void testStagedProofIdentity(const fs::path &directory, const android::Layout &layout)
{
	const std::string original = sha256Hex("the proof as built");
	const auto staged = [&](std::string_view acceptance, std::string_view id,
				std::string_view staging) {
		return std::string{"{\"acceptance\": \""} + std::string{acceptance} +
			"\", \"release_id\": \"" + std::string{id} +
			"\", \"proof_staging\": " + std::string{staging} + "}\n";
	};
	const auto identity = [&](const std::string &manifest) {
		write(directory / "release-manifest.json", manifest);
		return android::readReleaseIdentity(directory, layout);
	};
	const std::string stating =
		"{\"derived\": [], \"original_manifest_sha256\": \"" + original +
		"\"}";

	/* A staged proof is the manifest it was staged from. */
	const auto proof = staged("unsigned-proof", "unsigned-proof-x1", stating);
	auto result = identity(proof);
	require(result.has_value(), "a staged proof gave no identity");
	require(result->id == "unsigned-proof-x1", "the proof's ID was not read");
	require(result->manifestSha256 == original,
		"a staged proof was not named by the manifest it was staged from");
	require(result->manifestSha256 != sha256Hex(proof),
		"a staged proof was named by its own bytes");

	/* A proof as built, with no staging, is its own bytes. */
	const std::string built =
		"{\"acceptance\": \"unsigned-proof\", \"release_id\": "
		"\"unsigned-proof-x1\"}\n";
	result = identity(built);
	require(result && result->manifestSha256 == sha256Hex(built),
		"a proof as built was not named by its own bytes");

	/* Nothing but a proof under a proof's ID can state another manifest. */
	for (const auto &manifest : {
		     staged("accepted", "unsigned-proof-x1", stating),
		     staged("unsigned-proof", "r-test.1", stating),
		     staged("unsigned-proof", "unsigned-proof", stating),
		     staged("candidate", "r-test.2", stating)}) {
		result = identity(manifest);
		require(result && result->manifestSha256 == sha256Hex(manifest),
			"a manifest that is not a proof's stated another manifest");
	}

	/* A statement that is not a digest is no identity, and one that is not
	 * there is not read. */
	for (const std::string_view bad : {
		     "{\"original_manifest_sha256\": \"" "ABCDEF" "\"}",
		     "{\"original_manifest_sha256\": \"\"}",
		     "{\"original_manifest_sha256\": 7}"}) {
		const auto manifest = staged("unsigned-proof", "unsigned-proof-x1", bad);
		const auto got = identity(manifest);
		/* A number or string that is no digest: a string is refused, a
		 * number states nothing and the bytes name the proof. */
		if (bad.find(": 7") != std::string_view::npos)
			require(got && got->manifestSha256 == sha256Hex(manifest),
				"a number was read as a digest");
		else
			require(!got, "a statement that is no digest gave an identity");
	}
	const auto upper = staged("unsigned-proof", "unsigned-proof-x1",
		"{\"original_manifest_sha256\": \"" +
			std::string(64, 'A') + "\"}");
	require(!identity(upper), "an upper case digest was read");
	const auto not_object = staged(
		"unsigned-proof", "unsigned-proof-x1", "\"" + original + "\"");
	result = identity(not_object);
	require(result && result->manifestSha256 == sha256Hex(not_object),
		"a statement that is not an object was read");
}

void testIdentity(const fs::path &directory, const fs::path &fixtureRoot)
{
	const auto layout = android::readLayout(
		fixtureRoot / "release" / android::releaseLayout);
	const auto &system = layout.systemPartition("system");

	write(directory / "release-manifest.json", manifestText);
	const auto identity = android::readReleaseIdentity(directory, layout);
	require(identity.has_value(), "the identity of a release was not read");
	require(identity->id == "r-test.1", "the release's ID was not read");
	require(identity->manifestSha256 == manifestDigest,
		"the manifest's digest was not the SHA-256 of its bytes");
	require(identity->systemSha256 == system.sha256,
		"the system partition's digest was not the layout's");

	testStagedProofIdentity(directory, layout);
	write(directory / "release-manifest.json", manifestText);

	/* A manifest with no valid ID states no identity. */
	for (const std::string_view bad : {
		     "{\"release_id\": \"UPPER\"}",
		     "{\"release_id\": \"\"}",
		     "{\"release_id\": \"-lead\"}",
		     "{\"release_id\": \"a b\"}",
		     "{\"id\": \"r-test.1\"}",
		     "{\"release_id\": 7}",
		     "not json"}) {
		write(directory / "release-manifest.json", bad);
		require(!android::readReleaseIdentity(directory, layout),
			"a manifest with no valid ID gave an identity");
	}
	fs::remove(directory / "release-manifest.json");
	require(!android::readReleaseIdentity(directory, layout),
		"a release with no manifest gave an identity");
	fs::create_directory(directory / "release-manifest.json");
	require(!android::readReleaseIdentity(directory, layout),
		"a directory gave an identity");
	fs::remove(directory / "release-manifest.json");
	write(directory / "release-manifest.json", "");
	require(!android::readReleaseIdentity(directory, layout),
		"an empty manifest gave an identity");
}

} // namespace

int main(int argc, char *argv[])
{
	if (argc != 2) {
		std::fprintf(stderr, "usage: %s FIXTURE_DIRECTORY\n", argv[0]);
		return 2;
	}
	const uml::testing::ScratchSubdirectory scratch{
		"uml-android-release-identity.XXXXXX"};
	testTopLevelString();
	testTopLevelObject();
	testIdentity(scratch.path(), fs::path{argv[1]});
	return 0;
}
