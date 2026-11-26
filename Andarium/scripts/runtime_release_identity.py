# SPDX-License-Identifier: GPL-2.0-or-later
"""The identity of a release as a launch states it to the emulator.

An ahead-of-time blob names the release it was made from by its ID, the SHA-256
of the release's manifest and the SHA-256 of its system partition, and runs
only with that release (docs/architecture.md, "Ahead-of-time code"). The
launcher reads the same three values from the files of the release it boots
(darwin/device/block/android_release_identity.cpp); this is that reading, for
the tools that compare a staged system with an artifact before a launch does.

The manifest's digest is that of its own bytes, except for an unsigned proof
that Andarium/scripts/stage-system-image.py staged: staging completes the
manifest, so the file is no longer the one the artifact was made from, and the
manifest records that one's digest (`proof_staging.original_manifest_sha256`).
No other manifest can state a digest but its own: the statement is read only
from a manifest that says it is an unsigned proof, under a proof's ID.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import hashlib
import json
import re
from pathlib import Path

# The keys of the identity, as tools/aot/release_artifact.py names them.
RELEASE_KEYS = ("release_id", "release_manifest_sha256", "system_partition_sha256")
RELEASE_ID_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
SHA256_RE = re.compile(r"[0-9a-f]{64}")
UNSIGNED_PROOF = "unsigned-proof"
PROOF_ID_PREFIX = "unsigned-proof-"
# The most the launcher reads of a manifest.
MAX_MANIFEST = 4 * 1024 * 1024


class IdentityError(Exception):
    pass


def _no_duplicates(pairs: list) -> dict:
    result: dict = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f"repeats the key {key}")
        result[key] = value
    return result


def _load(path: Path, data: bytes | None = None) -> dict:
    try:
        text = path.read_bytes() if data is None else data
        value = json.loads(text.decode("utf-8"), object_pairs_hook=_no_duplicates)
    except (OSError, ValueError) as error:
        raise IdentityError(f"{path}: {error}") from error
    if not isinstance(value, dict):
        raise IdentityError(f"{path}: not a JSON object")
    return value


def read_identity(release: Path) -> dict:
    """The identity of the release rooted at `release`: its ID, the digest its
    manifest is named by and the digest its layout gives the system partition."""
    manifest_path = release / "release-manifest.json"
    layout_path = release / "guest/partition-layout.json"
    if manifest_path.is_symlink() or not manifest_path.is_file() or \
            not 0 < manifest_path.stat().st_size <= MAX_MANIFEST:
        raise IdentityError(f"{manifest_path}: not a regular file of 1 byte to 4 MiB")
    manifest_bytes = manifest_path.read_bytes()
    manifest = _load(manifest_path, manifest_bytes)
    release_id = manifest.get("release_id")
    if not isinstance(release_id, str) or not RELEASE_ID_RE.fullmatch(release_id):
        raise IdentityError(f"{manifest_path}: no valid release_id")
    layout = _load(layout_path)
    system = layout.get("system_disk")
    partitions = [entry for entry in (system.get("partitions", []) if isinstance(system, dict) else [])
                  if isinstance(entry, dict) and entry.get("name") == "system"]
    if len(partitions) != 1 or not SHA256_RE.fullmatch(str(partitions[0].get("sha256"))):
        raise IdentityError(f"{layout_path}: no system partition digest")
    manifest_sha256 = hashlib.sha256(manifest_bytes).hexdigest()
    if manifest.get("acceptance") == UNSIGNED_PROOF and release_id.startswith(PROOF_ID_PREFIX):
        staging = manifest.get("proof_staging")
        stated = staging.get("original_manifest_sha256") if isinstance(staging, dict) else None
        if isinstance(stated, str):
            if not SHA256_RE.fullmatch(stated):
                raise IdentityError(f"{manifest_path}: proof_staging.original_manifest_sha256 is no digest")
            manifest_sha256 = stated
    return {
        "release_id": release_id,
        "release_manifest_sha256": manifest_sha256,
        "system_partition_sha256": partitions[0]["sha256"],
    }


def differing(identity: dict, other: dict) -> list[str]:
    """The keys of `RELEASE_KEYS` that the two identities do not share."""
    return [key for key in RELEASE_KEYS if identity[key] != other[key]]
