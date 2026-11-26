# SPDX-License-Identifier: GPL-2.0-or-later
"""The identity of a release as a launch states it to the emulator.

An ahead-of-time blob names the release it was made from by its ID, the SHA-256
of the release's manifest and the SHA-256 of its system partition, and runs
only with that release (docs/architecture.md, "Ahead-of-time code"). The
launcher reads the same three values from the files of the release it boots
(darwin/device/block/android_release_identity.cpp); this is that reading, for
the tools that compare a staged system with an artifact before a launch does.

The manifest's digest is that of its own bytes. An unsigned proof that
Andarium/scripts/stage-system-image.py staged is also named by the digest of
the manifest it was staged from, which the manifest records
(`proof_staging.original_manifest_sha256`) when the proof commits to its disk:
staging completes the manifest, so the staged file is not the one an artifact
of the proof as built was made from. The proof then has two acceptable digests
(the artifact of the staged directory binds the first, the artifact of the
proof as built the second). No other manifest can state one: the statement is
read only from a manifest that says it is an unsigned proof, under a proof's
ID.

The manifest is read by the same algorithm as the launcher's: a scanner that
walks the document without decoding it, so a document, key or string that the
launcher does not read the same way (an escape in a wanted key or value, a
repeated wanted key whatever its values, nesting deeper than 64) gives the
same answer here. tests/support/android/release_identity_cases.txt is the
table of manifests both readers are tested against.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import json
import re
from pathlib import Path

# The keys of the identity, as tools/aot/release_artifact.py names them.
RELEASE_KEYS = ("release_id", "release_manifest_sha256", "system_partition_sha256")
# The key of a staged proof's other manifest digest, None for every other release.
AS_BUILT_KEY = "as_built_manifest_sha256"
RELEASE_ID_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
UNSIGNED_PROOF = "unsigned-proof"
PROOF_ID_PREFIX = "unsigned-proof-"
# The most the launcher reads of a manifest, and the deepest it follows.
MAX_MANIFEST = 4 * 1024 * 1024
MAX_DEPTH = 64
_SPACE = " \n\r\t"


class IdentityError(Exception):
    pass


class _Scanner:
    """The launcher's scanner (Scanner in android_release_identity.cpp), line
    for line: the members of the top-level object are read one by one and the
    ones that are not wanted skipped by their brackets and quotes alone. The
    text is the document's bytes, one character each."""

    def __init__(self, text: str) -> None:
        self.text = text
        self.position = 0

    def member(self, key: str) -> str | None:
        """The top-level string member `key`, raw; None when there is none, it
        is not a string with no escape, it repeats (whatever either value is) or
        the document is malformed."""
        self._skip_space()
        if not self._take("{"):
            return None
        found = None
        seen = False
        unusable = False
        self._skip_space()
        if self._take("}"):
            return self._finish(found, unusable)
        while True:
            self._skip_space()
            name = self._string()
            if name is None:
                return None
            self._skip_space()
            if not self._take(":"):
                return None
            self._skip_space()
            if name == key:
                unusable = unusable or seen
                seen = True
            if self.position < len(self.text) and self.text[self.position] == '"':
                value = self._string()
                if value is None:
                    return None
                if name == key:
                    if "\\" in value:
                        unusable = True
                    found = value
            elif not self._skip_value(0):
                return None
            self._skip_space()
            if self._take(","):
                continue
            if not self._take("}"):
                return None
            return self._finish(found, unusable)

    def object(self, key: str) -> str | None:
        """The raw text of the top-level member `key` when it is an object,
        braces included; None when there is none, it is not an object, it
        repeats or the document is malformed."""
        self._skip_space()
        if not self._take("{"):
            return None
        found = None
        repeated = False
        self._skip_space()
        if self._take("}"):
            return self._finish_object(found, repeated)
        while True:
            self._skip_space()
            name = self._string()
            if name is None:
                return None
            self._skip_space()
            if not self._take(":"):
                return None
            self._skip_space()
            begin = self.position
            if not self._skip_value(0):
                return None
            if name == key:
                if found is not None or self.text[begin] != "{":
                    repeated = True
                else:
                    found = self.text[begin:self.position]
            self._skip_space()
            if self._take(","):
                continue
            if not self._take("}"):
                return None
            return self._finish_object(found, repeated)

    def _finish(self, found, unusable):
        self._skip_space()
        if self.position != len(self.text) or unusable:
            return None
        return found

    def _finish_object(self, found, repeated):
        self._skip_space()
        if self.position != len(self.text) or repeated:
            return None
        return found

    def _skip_space(self) -> None:
        while self.position < len(self.text) and self.text[self.position] in _SPACE:
            self.position += 1

    def _take(self, character: str) -> bool:
        if self.position < len(self.text) and self.text[self.position] == character:
            self.position += 1
            return True
        return False

    def _string(self) -> str | None:
        """A string's raw text, quotes excluded; the escapes stay as written."""
        if not self._take('"'):
            return None
        begin = self.position
        while self.position < len(self.text):
            character = self.text[self.position]
            if character == '"':
                value = self.text[begin:self.position]
                self.position += 1
                return value
            if ord(character) < 0x20:
                return None
            self.position += 2 if character == "\\" else 1
        return None

    def _skip_value(self, depth: int) -> bool:
        if depth > MAX_DEPTH or self.position >= len(self.text):
            return False
        first = self.text[self.position]
        if first == '"':
            return self._string() is not None
        if first in "{[":
            close = "}" if first == "{" else "]"
            self.position += 1
            self._skip_space()
            if self._take(close):
                return True
            while True:
                self._skip_space()
                if first == "{":
                    if self._string() is None:
                        return False
                    self._skip_space()
                    if not self._take(":"):
                        return False
                    self._skip_space()
                if not self._skip_value(depth + 1):
                    return False
                self._skip_space()
                if self._take(","):
                    continue
                return self._take(close)
        # A number, true, false or null: it runs to the next delimiter.
        begin = self.position
        while self.position < len(self.text) and self.text[self.position] not in ",}]" + _SPACE:
            self.position += 1
        return self.position != begin


def _no_duplicates(pairs: list) -> dict:
    result: dict = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"repeats the key {key}")
        result[key] = value
    return result


def _load(path: Path) -> dict:
    try:
        value = json.loads(path.read_bytes().decode("utf-8"), object_pairs_hook=_no_duplicates)
    except (OSError, ValueError) as error:
        raise IdentityError(f"{path}: {error}") from error
    if not isinstance(value, dict):
        raise IdentityError(f"{path}: not a JSON object")
    return value


def _system_digest(layout_path: Path) -> str:
    layout = _load(layout_path)
    system = layout.get("system_disk")
    partitions = system.get("partitions") if isinstance(system, dict) else None
    if not isinstance(partitions, list):
        raise IdentityError(f"{layout_path}: no system partition digest")
    named = [entry for entry in partitions if isinstance(entry, dict) and entry.get("name") == "system"]
    digest = named[0].get("sha256") if len(named) == 1 else None
    if not isinstance(digest, str) or not SHA256_RE.fullmatch(digest):
        raise IdentityError(f"{layout_path}: no system partition digest")
    return digest


def read_identity(release: Path) -> dict:
    """The identity of the release rooted at `release`: its ID, the digest of
    its manifest's own bytes, the digest its layout gives the system partition
    and, for a staged proof that states one, the digest of the manifest it was
    staged from (None for every other release)."""
    manifest_path = release / "release-manifest.json"
    layout_path = release / "guest/partition-layout.json"
    if manifest_path.is_symlink() or not manifest_path.is_file() or \
            not 0 < manifest_path.stat().st_size <= MAX_MANIFEST:
        raise IdentityError(f"{manifest_path}: not a regular file of 1 byte to 4 MiB")
    manifest_bytes = manifest_path.read_bytes()
    text = manifest_bytes.decode("latin-1")
    release_id = _Scanner(text).member("release_id")
    if release_id is None or not RELEASE_ID_RE.fullmatch(release_id):
        raise IdentityError(f"{manifest_path}: no valid release_id")
    as_built = None
    if _Scanner(text).member("acceptance") == UNSIGNED_PROOF and release_id.startswith(PROOF_ID_PREFIX):
        staging = _Scanner(text).object("proof_staging")
        stated = _Scanner(staging).member("original_manifest_sha256") if staging is not None else None
        if stated is not None:
            if not SHA256_RE.fullmatch(stated):
                raise IdentityError(f"{manifest_path}: proof_staging.original_manifest_sha256 is no digest")
            as_built = stated
    return {
        "release_id": release_id,
        "release_manifest_sha256": hashlib.sha256(manifest_bytes).hexdigest(),
        "system_partition_sha256": _system_digest(layout_path),
        AS_BUILT_KEY: as_built,
    }


def manifest_digests(identity: dict) -> tuple[str, ...]:
    """The manifest digests a blob may name to be made from the release."""
    digests = (identity["release_manifest_sha256"],)
    as_built = identity.get(AS_BUILT_KEY)
    return digests if as_built is None else digests + (as_built,)


def differing(booted: dict, blob: dict) -> list[str]:
    """The keys of `RELEASE_KEYS` that a blob's identity does not share with
    the booted release's: the blob's manifest digest is one the release has
    when it is either of the digests `manifest_digests` names."""
    return [
        key for key in RELEASE_KEYS
        if (blob[key] not in manifest_digests(booted) if key == "release_manifest_sha256"
            else booted[key] != blob[key])
    ]
