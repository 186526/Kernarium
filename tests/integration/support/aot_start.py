# SPDX-License-Identifier: GPL-2.0-or-later
"""What a run's console says about the ahead-of-time component, and whether a
run that asked for it got it.

The emulator writes one line to stderr at each start (docs/architecture.md,
"Ahead-of-time code"):

    Darwin AOT: entered release <ID> (blob <n> bytes, <n> libraries)
    Darwin AOT: not entered: <reason>

and every harness that can ask for the component reads it, so that a
measurement that asked for the component and ran without it fails instead of
measuring the engine. A line counts only whole, from its first character to its
line end (with or without the carriage return a device console adds): the
guest's own console is relayed into the same file, and a guest line that
contains these words, behind a kernel timestamp or another word, is not the
emulator's.

A run asks for the component by an explicit setting: "1" asks, "0" asks for
none, and anything else (nothing stated, or left to the application) asks for
nothing and is recorded only. A run that asked fails when ANY start of it did
not enter the blob, or when its console has no line at all.
"""

from __future__ import annotations
# Imported support must not leave source-adjacent bytecode caches.
__import__("sys").dont_write_bytecode = True

import re
from collections.abc import Mapping

LINE = re.compile(
    r"^Darwin AOT: (?:entered release (?P<release>\S+) "
    r"\(blob (?P<bytes>[0-9]+) bytes, (?P<libraries>[0-9]+) libraries\)"
    r"|not entered: (?P<reason>[^\r\n]+?))\r?$",
    re.MULTILINE)


def asked(value: str | None) -> bool | None:
    """Whether a setting asks for the component ("1"), for none ("0") or states
    nothing the run is judged by (anything else)."""
    return {"1": True, "0": False}.get(value or "")


def starts(text: str) -> list[Mapping[str, str | None]]:
    """The emulator's lines about the component in `text`, in order, one per
    start."""
    return [match.groupdict() for match in LINE.finditer(text)]


def describe(line: Mapping[str, str | None]) -> str:
    """A start's line without the "Darwin AOT: " that starts it."""
    if line["release"] is None:
        return f"not entered: {line['reason']}"
    return (f"entered release {line['release']} "
            f"(blob {line['bytes']} bytes, {line['libraries']} libraries)")


def record(asked_for: bool | None, text: str) -> dict[str, object]:
    """What a run asked and what its console says it got, for the run's result:
    whether the component was entered at every start, the first start that did
    not enter it and why, and the size and release of the last start that did."""
    found = starts(text)
    refused = next(((number, line) for number, line in enumerate(found, 1)
                    if line["release"] is None), None)
    entered = [line for line in found if line["release"] is not None]
    last = entered[-1] if entered else None
    return {
        "asked": asked_for,
        "entered": bool(found) and refused is None,
        "release": last["release"] if last else None,
        "blob_bytes": int(last["bytes"]) if last else None,
        "libraries": int(last["libraries"]) if last else None,
        "not_entered": refused[1]["reason"] if refused else None,
        "not_entered_start": refused[0] if refused else None,
        "starts": len(found),
    }


def problem(result: Mapping[str, object], setting: str) -> str | None:
    """The message of a run that asked for the component (by `setting`, the
    words that ask) and did not get it at every start; None for a run that did,
    and for one that asked for none or left it to the application."""
    if result["asked"] is not True or result["entered"]:
        return None
    if result["not_entered"] is not None:
        where = ("the guest" if result["starts"] == 1
                 else f"start {result['not_entered_start']} of {result['starts']}")
        return (f"{setting} asked for the translated libraries, and {where} ran "
                f"without them: {result['not_entered']}")
    return (f"{setting} asked for the translated libraries, and the console has no "
            "\"Darwin AOT:\" line: the installed build carries no ahead-of-time component "
            "or predates the line, so the run cannot show it entered the blob")
