#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Check a built Andarium application that is about to be archived.

An archive of the Release configuration (Andarium/README.md#configurations) is
the build that is handed out. The build phase "Check embedded artifacts" runs
this script beside scripts/check-embedded-artifacts.py when the action is an
archive, and no other build is checked. The application must:

  - link to the developer's profile on X (Follow developer on X) only with a
    handle of the developer's own: the build writes the handle to Info.plist
    under AndariumFollowXHandle where the ignored local configuration names
    one. No key, or an empty one, is no link. A handle that is not a handle of
    X (1 to 15 letters, digits and underscores), and the placeholder that
    Config/Developer.local.xcconfig.example names, in any letter case, are
    refused: a copy of the example that nobody edited would otherwise ship a
    link to it;
  - offer Send feedback (the email sheet) only to a receiver of the maker's own:
    the build writes the address to Info.plist under AndariumFeedbackAddress
    where the ignored local configuration names one. No key, or an empty one, is
    no Send feedback. An address the mail cannot go to (the shape of
    SendFeedbackMail.isWellFormed), the reserved example domains that
    Config/Feedback.local.xcconfig.example names and the reserved top-level
    domains .example, .invalid, .localhost and .test, in any letter case, are
    refused: a copy of the example that nobody edited would otherwise send the
    mail to it;
  - read the version file of its updates (the update notice) only at the
    maker's own address: the build writes the host, the path and the link
    hosts to Info.plist under UpdateSourceHost, UpdateSourcePath and
    UpdateLinkHosts where the ignored local configuration names a host. No key,
    or an empty host, is no notice. An address the notice cannot read (a host
    or path that is not well formed), the reserved example domains that
    GuestHost/Config/Update.local.xcconfig.example names, in any letter case
    (also as a link host), an original identifier that is not the bundle's own
    (UpdateAppIdentifier) and a bundle that cannot ask the system for AltStore
    and SideStore (LSApplicationQueriesSchemes) are refused: a copy of the
    example that nobody edited would otherwise ship a read of it;
  - keep nothing of the machine that built it in the host code of its
    executable and of each embedded framework: no path under a home
    directory, on a mounted volume or in a temporary build directory, whatever
    the account or volume is called (only a printf conversion, a regular
    expression or a placeholder such as <user> is no name; the guest's own
    sections, which carry a kernel built elsewhere, are not host code), and no
    linker debug map in an embedded framework (the executable's is stripped when
    Xcode archives);
  - carry no test bundle and none of the frameworks and libraries that run
    one (XCTest, XCUIAutomation, Swift Testing, and the other test libraries of
    the SDK's developer directory), embedded or not: a load command of an
    executable or framework that names one is refused as well; and
  - link no test-support library (AndariumCoreTestSupport and its like): the
    code only tests and the probe tools use. Linkage is read from the load
    commands and the symbols and strings of the code; the paths of a debug
    map (a Derived Data directory called after a library) are no evidence.
  - carry no setting that only the Simulator's runtimes read, such as the
    silent audio output a test run asks for (KERNARIUM_AUDIO_OUTPUT): the name
    is in the code of no executable or embedded framework of an archive, which
    holds the device's slices alone.
  - carry Bluetooth LE for the guest, central role only, and nothing else of
    Bluetooth: the usage text iOS shows when the person turns it on
    (NSBluetoothAlwaysUsageDescription, a non-empty string in Info.plist), and a
    load command for CoreBluetooth, strong or weak, in the executable or in the
    dylib beside it (where a debug build keeps the code), which is what the
    application's ANDARIUM_BLUETOOTH condition compiles in. An archive without
    the text has an app that iOS ends at the first use of Bluetooth; one
    without the load command has none of the feature. No
    NSBluetoothPeripheralUsageDescription (the peripheral role), no
    UIBackgroundModes entry and no UIRequiredDeviceCapabilities entry that names
    Bluetooth: the feature has no background use and the application runs on
    a device without Bluetooth.

Every slice of a universal binary (either layout) is read with its own guest
sections. A binary this check does not read is refused by name: a static
archive, a 32-bit or byte-swapped Mach-O, and a universal binary with a slice
that is not a 64-bit Mach-O or with no arm64 slice.

An archive and an explicit install of Release both run the build phase (Xcode
gives both the action install), and both produce what is handed out, so both
are checked.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import os
import plistlib
import re
import struct
import sys
from pathlib import Path

# Bluetooth LE for the guest ships in every archive (ANDARIUM_BLUETOOTH,
# Andarium/Config/Andarium.xcconfig): the Info.plist key of its usage text, the
# key of the peripheral role it does not use, and the framework that is Core
# Bluetooth.
BLUETOOTH_USAGE_KEY = "NSBluetoothAlwaysUsageDescription"
BLUETOOTH_UNUSED_KEYS = ("NSBluetoothPeripheralUsageDescription",)
CORE_BLUETOOTH = "CoreBluetooth.framework"

# The Info.plist key the build writes the handle to
# (Andarium/Config/Andarium.xcconfig).
FOLLOW_X_KEY = "AndariumFollowXHandle"
# The shape of a handle of X, the same rules as FollowXProfile.isWellFormed.
FOLLOW_X_HANDLE = re.compile(r"[A-Za-z0-9_]{1,15}")
# What Config/Developer.local.xcconfig.example names, and the handle the tests
# and the screen captures state: no archive links to it.
FOLLOW_X_EXAMPLE = "example_handle"


# The Info.plist key the build writes the Send feedback receiver to
# (Andarium/Config/Andarium.xcconfig), and the shape SendFeedbackMail.isWellFormed
# accepts: a local part of 1 to 64 letters, digits and `. _ % + -` that starts and
# ends with a letter or digit and has no two dots in a row, then dot-separated
# labels of 1 to 63 letters, digits and hyphens (none starts or ends with a
# hyphen), the last of 2 or more letters; 254 bytes at most.
FEEDBACK_KEY = "AndariumFeedbackAddress"
FEEDBACK_ADDRESS = re.compile(
    r"[A-Za-z0-9](?:[A-Za-z0-9._%+-]{0,62}[A-Za-z0-9])?@"
    r"(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}")


# The Info.plist keys the build writes the update notice's address to
# (GuestHost/Config/Update.xcconfig, GuestHost/Core's UpdateConfiguration).
UPDATE_HOST_KEY = "UpdateSourceHost"
UPDATE_PATH_KEY = "UpdateSourcePath"
UPDATE_LINK_HOSTS_KEY = "UpdateLinkHosts"
UPDATE_IDENTIFIER_KEY = "UpdateAppIdentifier"
UPDATE_SCHEMES_KEY = "LSApplicationQueriesSchemes"
# The sideloading apps the notice asks the system about.
UPDATE_SCHEMES = ("altstore", "sidestore")
# What Update.local.xcconfig.example names: the domains RFC 2606 reserves.
UPDATE_EXAMPLE_DOMAINS = ("example.com", "example.org", "example.net")
# The top-level domains RFC 2606 and RFC 6761 reserve: no mailbox is at one, so
# a receiver there is a placeholder whatever its name.
PLACEHOLDER_TLDS = ("example", "invalid", "localhost", "test")


# What a path names about the machine that built the code: the account whose
# home directory held the checkout, the volume that held the checkout or the
# dependency prefixes, and the build's temporary directories. A bare
# "/Volumes/" or a format such as "/Volumes/%s" is no path of a build and does
# not match.
# The name of an account or a volume is any run of the characters a path
# component can hold (spaces, brackets, parentheses and non-ASCII bytes
# included), up to the limit of a component, that does not start with a blank.
# A literal name is a path wherever it begins: a disk called "[CI] Build SSD" is
# a build location. What is no name is what a tool carries as a pattern or a
# template, and only what is recognizable as one:
#   - a printf conversion: %s, %@, %1$s, %-8.3ld;
#   - a regular expression: a character class that is negated or has a
#     quantifier ([^/\s"']+, [a-z]+, [0-9]{1,3}), a group that holds an escape
#     class or a wildcard ((\w+), (.*)), an escape class or a wildcard with a
#     quantifier (\w+, .*);
#   - a placeholder: <user>, {volume}, $USER, ${HOME}, one of a few words in
#     any letter case, and the whole name.
# The application's own redaction (SessionRecord) carries /Users/[^/\s"']+.
_QUANTIFIER = rb"(?:[+*?]|\{[0-9]+(?:,[0-9]*)?\})"
_PLACEHOLDER = rb"(?:user|username|account|name|volume|disk|home|id|uuid|path|dir|directory|prefix)"
NOT_A_NAME = (
    rb"%(?:[0-9]+\$)?[0-9.*lhzjtqL-]*[A-Za-z@]"
    rb"|\[\^[^\]\x00]{1,64}\]"
    rb"|\[[^\]\x00]{1,64}\]" + _QUANTIFIER +
    rb"|\((?:\?:)?[^)\x00]{0,64}(?:\\[wWsSdD]|\.[*+]|\[\^)[^)\x00]{0,64}\)"
    rb"|\\[wWsSdD]" + _QUANTIFIER +
    rb"|\.[*+?]"
    rb"|(?i:<" + _PLACEHOLDER + rb">|\{" + _PLACEHOLDER + rb"\}|\$\{?" + _PLACEHOLDER + rb"\}?)(?=/)"
)
NAME = rb"(?!" + NOT_A_NAME + rb")[^\x00-\x1f\x7f/ ][^\x00-\x1f\x7f/]{0,254}"
HOST_PATHS = (
    ("a path under a home directory",
     re.compile(rb"/Users/" + NAME + rb"/[\x21-\x7e\x80-\xff]*")),
    ("a path on a mounted volume",
     re.compile(rb"/Volumes/" + NAME + rb"/[\x21-\x7e\x80-\xff]*")),
    ("a path in a temporary build directory",
     re.compile(rb"/(?:private/)?var/folders/[\x21-\x7e]+")),
)
# Sections that hold the guest, not the host: the Linux kernel image a runtime
# carries, and the boot files of a Linux runtime.
GUEST_SECTIONS = {("__TEXT", "__uml_elf"), ("__TEXT", "__uml_boot_base"), ("__TEXT", "__uml_boot_init")}

# What runs tests: a test bundle, and the frameworks and libraries that load it
# (XCTest, XCUIAutomation and the rest, Swift Testing), and a library of test
# support. They are in an application that `xcodebuild test` hosted.
TEST_SUPPORT = re.compile(
    r"^(?:.*\.xctest|XC[A-Za-z]*\.framework|libXC[A-Za-z]*\.dylib"
    r"|_?Testing(?:_[A-Za-z0-9]+)?\.framework|lib_?Testing[A-Za-z0-9_]*\.dylib"
    # The other frameworks of the SDK's developer directory, which holds no
    # library an application ships.
    r"|(?:AppIntentsTesting|Evaluations|StoreKitTest)\.framework"
    r"|[A-Za-z0-9_]*TestSupport[A-Za-z0-9_]*\.framework|lib[A-Za-z0-9_]*TestSupport[A-Za-z0-9_]*\.dylib)$")
# Where a platform keeps its developer libraries: no application loads one from
# there, whatever its name.
DEVELOPER_LIBRARIES = re.compile(r"/Developer/(?:Library/(?:Private)?Frameworks|usr/lib)/")
# The test-support library that only tests and the probe tool link
# (Andarium/AndariumCore/Package.swift), by its name as it appears in a linked
# binary: the module name, in Swift's mangled names and in plain text.
TEST_SUPPORT_LIBRARIES = (b"AndariumCoreTestSupport",)
# The names of the settings that the iOS Simulator's runtimes read and no device
# runtime does (Kernarium/README.md): the silent audio output.
SIMULATOR_ONLY_SETTINGS = (b"KERNARIUM_AUDIO_OUTPUT",)

MACHO_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
CPU_TYPE_ARM64 = 0x0100000C
# The most architectures of a universal binary this check reads.
MAX_ARCHITECTURES = 16
# What else begins like a Mach-O container and is not one this check reads, by
# the first four bytes of the file. A file that is one of these is refused by
# name: a name or path in a part of it that was never scanned would pass.
UNREAD_CONTAINERS = {
    bytes.fromhex("cefaedfe"): "a 32-bit Mach-O",
    bytes.fromhex("feedface"): "a 32-bit Mach-O of the other byte order",
    bytes.fromhex("feedfacf"): "a 64-bit Mach-O of the other byte order",
    bytes.fromhex("bebafeca"): "a universal binary of the other byte order",
    bytes.fromhex("bfbafeca"): "a 64-bit universal binary of the other byte order",
}
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
# The load commands that name a library the code needs: load, weak, re-export,
# upward and lazy.
LOAD_DYLIB_COMMANDS = {0xC, 0x80000018, 0x8000001F, 0x80000023, 0x20}
N_STAB = 0xE0
N_OSO = 0x66
# The header flag of an image linked in the two-level namespace, in which every
# import names the library that exports it, and the library ordinal an
# undefined symbol of such an image carries (the high byte of n_desc) for an
# import dyld looks up in every loaded image.
MH_TWOLEVEL = 0x80
N_TYPE = 0x0E
N_UNDF = 0x0
DYNAMIC_LOOKUP_ORDINAL = 0xFE
# The stabs whose strings name a function or a variable: the linker shares the
# string with the symbol of the same name, so it is evidence of what is linked
# and no part of a debug map's paths.
SYMBOL_STABS = frozenset({0x20, 0x24, 0x26, 0x28, 0x4E})


def emit(text: str, error: bool = False) -> None:
    print(text, file=sys.stderr if error else sys.stdout, flush=True)


def follow_x_problems(info: dict) -> list[str]:
    """What is wrong with the profile link the build names; nothing for no link."""
    if FOLLOW_X_KEY not in info:
        return []
    handle = info[FOLLOW_X_KEY]
    if handle == "":
        return []
    if not isinstance(handle, str) or not FOLLOW_X_HANDLE.fullmatch(handle):
        shown = repr(handle)[:40]
        return [
            f"Info.plist: {FOLLOW_X_KEY} is {shown}, not a handle of X "
            "(1 to 15 letters, digits and underscores)"
        ]
    if handle.lower() == FOLLOW_X_EXAMPLE:
        return [
            f"Info.plist: {FOLLOW_X_KEY} is the example handle of "
            "Developer.local.xcconfig.example; name the developer's own, or none"
        ]
    return []


def is_feedback_address(address: object) -> bool:
    return (isinstance(address, str) and len(address.encode("utf-8")) <= 254
            and FEEDBACK_ADDRESS.fullmatch(address) is not None and ".." not in address.split("@")[0])


def feedback_problems(info: dict) -> list[str]:
    """What is wrong with the receiver of Send feedback; nothing for no Send feedback."""
    if FEEDBACK_KEY not in info:
        return []
    address = info[FEEDBACK_KEY]
    if address == "":
        return []
    if not is_feedback_address(address):
        return [
            f"Info.plist: {FEEDBACK_KEY} is not an address the mail can go to "
            "(a local part, @, then dot-separated labels)"
        ]
    domain = address.rpartition("@")[2].lower()
    if is_example_domain(domain) or domain.rpartition(".")[2] in PLACEHOLDER_TLDS:
        return [
            f"Info.plist: {FEEDBACK_KEY} is a placeholder address, the example one of "
            "Feedback.local.xcconfig.example or one at a domain reserved for examples; "
            "name the maker's own receiver, or none"
        ]
    return []


def is_host_name(name: str) -> bool:
    """A host name as UpdateHostRule reads one: lowercase letters, digits, hyphens and dots."""
    if not 1 <= len(name) <= 253:
        return False
    return all(
        1 <= len(label) <= 63 and not label.startswith("-") and not label.endswith("-")
        and re.fullmatch(r"[0-9a-z-]+", label) is not None
        for label in name.split("."))


def is_example_domain(name: str) -> bool:
    name = name.lower()
    return any(name == domain or name.endswith("." + domain) for domain in UPDATE_EXAMPLE_DOMAINS)


def update_problems(info: dict) -> list[str]:
    """What is wrong with the update notice's address; nothing for no notice."""
    host = info.get(UPDATE_HOST_KEY)
    if host is None or host == "":
        return []
    problems = []
    if not isinstance(host, str) or "." not in host or not is_host_name(host):
        problems.append(
            f"Info.plist: {UPDATE_HOST_KEY} is {repr(host)[:40]}, not a host name the update notice reads "
            "(lowercase letters, digits and hyphens in dot-separated labels, no port)")
    elif is_example_domain(host):
        problems.append(
            f"Info.plist: {UPDATE_HOST_KEY} is the example address of "
            "Update.local.xcconfig.example; name the maker's own host, or none")
    path = info.get(UPDATE_PATH_KEY)
    if (not isinstance(path, str) or not path.startswith("/") or len(path) > 512
            or any(ord(c) <= 0x20 or ord(c) >= 0x7F or c in "?#" for c in path)):
        problems.append(
            f"Info.plist: {UPDATE_PATH_KEY} is {repr(path)[:40]}, not a path the update notice reads "
            "(it starts with / and holds no space, query or fragment)")
    hosts = info.get(UPDATE_LINK_HOSTS_KEY, "")
    if not isinstance(hosts, str):
        problems.append(f"Info.plist: {UPDATE_LINK_HOSTS_KEY} is {repr(hosts)[:40]}, not a list of host names")
    else:
        for entry in hosts.split():
            name = entry.lower().removeprefix("*.")
            if not is_host_name(name):
                problems.append(f"Info.plist: {UPDATE_LINK_HOSTS_KEY} names {entry[:40]!r}, no host name or *. pattern")
            elif is_example_domain(name):
                problems.append(
                    f"Info.plist: {UPDATE_LINK_HOSTS_KEY} names the example domain {entry[:40]!r} of "
                    "Update.local.xcconfig.example")
    identifier = info.get(UPDATE_IDENTIFIER_KEY)
    if not isinstance(identifier, str) or identifier != info.get("CFBundleIdentifier"):
        problems.append(
            f"Info.plist: {UPDATE_IDENTIFIER_KEY} is {repr(identifier)[:60]}, not the bundle's own identifier "
            "(the build copies PRODUCT_BUNDLE_IDENTIFIER)")
    schemes = info.get(UPDATE_SCHEMES_KEY)
    if not isinstance(schemes, list) or not all(scheme in schemes for scheme in UPDATE_SCHEMES):
        problems.append(
            f"Info.plist: {UPDATE_SCHEMES_KEY} must list {' and '.join(UPDATE_SCHEMES)}, "
            "or the notice never learns which sideloading app is installed")
    return problems


class UnsupportedContainer(Exception):
    """A binary this check cannot read as a whole, with what it is."""


def bluetooth_problems(info: dict) -> list[str]:
    """What an Info.plist lacks of Bluetooth LE's usage text, and the Bluetooth keys and modes it carries that the
    feature does not use."""
    problems = []
    text = info.get(BLUETOOTH_USAGE_KEY)
    if not isinstance(text, str) or not text.strip():
        problems.append(
            f"has no {BLUETOOTH_USAGE_KEY} text, which iOS needs when the person turns Bluetooth LE on "
            "(INFOPLIST_KEY_NSBluetoothAlwaysUsageDescription of the application target)")
    problems.extend(
        f"has {key}, but Bluetooth LE here is central only" for key in BLUETOOTH_UNUSED_KEYS if key in info)
    modes = info.get("UIBackgroundModes")
    problems.extend(
        f"UIBackgroundModes names {mode}, but Bluetooth LE here has no background use"
        for mode in (modes if isinstance(modes, list) else []) if isinstance(mode, str) and "bluetooth" in mode.lower())
    capabilities = info.get("UIRequiredDeviceCapabilities")
    # An array names the capabilities the device must have; a dictionary does so for each that is true.
    required = (
        capabilities if isinstance(capabilities, list)
        else [name for name, needed in capabilities.items() if needed is True] if isinstance(capabilities, dict)
        else [])
    problems.extend(
        f"UIRequiredDeviceCapabilities requires {name}, but the application runs on a device without Bluetooth"
        for name in required if isinstance(name, str) and "bluetooth" in name.lower())
    return problems


def mach_o_slices(data: bytes) -> tuple[int, list[int]] | None:
    """The offset of the slice that is checked as the code (the only one of a
    thin file, the first arm64 one of a universal file) and the offset of every
    slice, for a file that is a Mach-O; None for any other file. A universal
    file in either of its two layouts is read one architecture at a time. A
    container this check does not read, or a slice that is not a 64-bit
    little-endian Mach-O, is an UnsupportedContainer."""
    if len(data) < 8:
        return None
    head = data[:4]
    if struct.unpack_from("<I", data, 0)[0] == MACHO_64:
        return 0, [0]
    if struct.unpack_from(">I", data, 0)[0] not in (FAT_MAGIC, FAT_MAGIC_64):
        if data[:8] == b"!<arch>\n":
            raise UnsupportedContainer("a static library archive")
        if head in UNREAD_CONTAINERS:
            raise UnsupportedContainer(UNREAD_CONTAINERS[head])
        return None
    wide = struct.unpack_from(">I", data, 0)[0] == FAT_MAGIC_64
    count = struct.unpack_from(">I", data, 4)[0]
    if not 1 <= count <= MAX_ARCHITECTURES:
        raise UnsupportedContainer(f"a universal binary of {count} architectures")
    entry = 32 if wide else 20
    if 8 + entry * count > len(data):
        raise UnsupportedContainer("a universal binary whose architecture table is cut short")
    offsets = []
    code = None
    for index in range(count):
        if wide:
            cpu, _sub, offset, size, _align, _reserved = struct.unpack_from(">IIQQII", data, 8 + entry * index)
        else:
            cpu, _sub, offset, size, _align = struct.unpack_from(">IIIII", data, 8 + entry * index)
        if size < 32 or offset + size > len(data):
            raise UnsupportedContainer(f"a universal binary whose architecture {index} lies outside the file")
        if struct.unpack_from("<I", data, offset)[0] != MACHO_64:
            raise UnsupportedContainer(f"a universal binary whose architecture {index} is not a 64-bit Mach-O")
        offsets.append(offset)
        if code is None and cpu == CPU_TYPE_ARM64:
            code = offset
    if code is None:
        raise UnsupportedContainer("a universal binary with no arm64 architecture")
    return code, offsets


def guest_ranges(data: bytes, base: int) -> list[tuple[int, int]]:
    """File ranges of the sections that hold the guest."""
    found = []
    count = struct.unpack_from("<I", data, base + 16)[0]
    position = base + 32
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, position)
        if command == LC_SEGMENT_64:
            sections = struct.unpack_from("<I", data, position + 64)[0]
            entry = position + 72
            for _ in range(sections):
                name = data[entry:entry + 16].rstrip(b"\0").decode()
                segment = data[entry + 16:entry + 32].rstrip(b"\0").decode()
                length, offset = struct.unpack_from("<QI", data, entry + 40)
                if (segment, name) in GUEST_SECTIONS:
                    found.append((base + offset, base + offset + length))
                entry += 80
        position += size
    return found


def host_code(path: Path) -> tuple[bytes, int] | None:
    """The bytes of one Mach-O file with the guest's sections of every slice
    blanked, and the offset of the slice that is checked as the code; None for
    a file that is not a Mach-O. Raises UnsupportedContainer for a file this
    check cannot read as a whole."""
    data = path.read_bytes()
    found = mach_o_slices(data)
    if found is None:
        return None
    base, offsets = found
    buffer = bytearray(data)
    for offset in offsets:
        try:
            ranges = guest_ranges(data, offset)
        except (struct.error, UnicodeDecodeError) as error:
            raise UnsupportedContainer(f"a Mach-O whose load commands at {offset} cannot be read ({error})") from error
        for start, end in ranges:
            buffer[start:end] = bytes(end - start)
    return bytes(buffer), base


def symbol_table(data: bytes, base: int) -> tuple[int, int, int, int] | None:
    """The symbol table of a Mach-O: the offset and count of its struct
    nlist_64 entries, and the offset and size of its string table."""
    count = struct.unpack_from("<I", data, base + 16)[0]
    position = base + 32
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, position)
        if command == LC_SYMTAB:
            offset, symbols, strings, strings_size = struct.unpack_from("<IIII", data, position + 8)
            return base + offset, symbols, base + strings, strings_size
        position += size
    return None


def debug_stabs(data: bytes, base: int) -> tuple[int, int]:
    """The debug stabs in a Mach-O's symbol table, and how many of them are
    N_OSO, each of which names an object file."""
    table = symbol_table(data, base)
    if table is None:
        return 0, 0
    offset, symbols, _strings, _size = table
    # struct nlist_64 is 16 bytes and n_type is its fifth.
    kinds = data[offset + 4:offset + 16 * symbols:16]
    return sum(1 for kind in kinds if kind & N_STAB), kinds.count(N_OSO)


def without_debug_map(data: bytes, base: int, keep: frozenset[int] = frozenset()) -> bytes:
    """The Mach-O with the strings of its debug stabs blanked: the names of the
    objects, sources and functions the linker recorded. A framework that
    carries them fails for that, and Xcode strips them from the application's
    own executable when it archives, so neither is a path the build host left
    in the code. `keep` names stab types whose strings stay (SYMBOL_STABS: the
    symbol the code carries shares its string)."""
    table = symbol_table(data, base)
    if table is None:
        return data
    offset, symbols, strings, size = table
    buffer = bytearray(data)
    for entry in range(symbols):
        string, kind = struct.unpack_from("<IB", data, offset + 16 * entry)
        if kind & N_STAB and kind not in keep and 0 < string < size:
            end = data.find(b"\0", strings + string, strings + size)
            if end > 0:
                buffer[strings + string:end] = bytes(end - strings - string)
    return bytes(buffer)


def build_host_traces(path: Path, debug_map: bool) -> list[str]:
    """What one Mach-O file keeps of the machine that built it. `debug_map`
    says whether its debug stabs count: they do for a framework, whose binary
    ships as linked. The strings of the stabs are never searched for a path: a
    framework with a debug map fails on the map, and the application's own
    executable loses it when Xcode archives."""
    code = host_code(path)
    if code is None:
        return []
    data, base = code
    found = []
    stabs, objects = debug_stabs(data, base) if debug_map else (0, 0)
    if stabs:
        found.append(
            f"carries the linker's debug map ({stabs} stabs, {objects} N_OSO "
            "object paths); strip -S it after dsymutil")
    data = without_debug_map(data, base)
    for label, pattern in HOST_PATHS:
        paths = sorted({match.decode() for match in pattern.findall(data)})
        if paths:
            found.append(
                f"names {label} ({len(paths)}): "
                f"{paths[0][:80]}{' ...' if len(paths) > 1 else ''}")
    return found


def loaded_libraries(data: bytes, base: int) -> list[str]:
    """The install names of the libraries the load commands of a Mach-O name."""
    names = []
    count = struct.unpack_from("<I", data, base + 16)[0]
    position = base + 32
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, position)
        if size < 8:
            break
        if command in LOAD_DYLIB_COMMANDS:
            offset = struct.unpack_from("<I", data, position + 8)[0]
            end = data.find(b"\0", position + offset, position + size)
            raw = data[position + offset:end if end > 0 else position + size]
            names.append(raw.decode("utf-8", "replace"))
        position += size
    return names


def flat_namespace_binds(path: Path) -> list[str]:
    """How one Mach-O file binds imports by search: the file is linked in the
    flat namespace (no MH_TWOLEVEL), or it has undefined symbols that dyld
    looks up in every loaded image (library ordinal 0xFE), the first of which
    is named. Either makes dyld search the export table of every loaded image
    for each import when the file loads, which costs a start of the
    application hundreds of milliseconds for a few thousand of them; an
    embedded framework built before the imports were bound to their libraries
    does it."""
    code = host_code(path)
    if code is None:
        return []
    data, base = code
    if not struct.unpack_from("<I", data, base + 24)[0] & MH_TWOLEVEL:
        return ["is linked in the flat namespace (no MH_TWOLEVEL), so dyld searches every loaded image for each import"]
    table = symbol_table(data, base)
    if table is None:
        return []
    offset, symbols, strings, size = table
    count = 0
    first = None
    for entry in range(symbols):
        string, kind, _section, description = struct.unpack_from("<IBBH", data, offset + 16 * entry)
        if kind & N_STAB or kind & N_TYPE != N_UNDF or description >> 8 != DYNAMIC_LOOKUP_ORDINAL:
            continue
        count += 1
        if first is None:
            end = data.find(b"\0", strings + string, strings + size) if 0 <= string < size else -1
            first = data[strings + string:end].decode("utf-8", "replace") if end > 0 else f"<string {string}>"
    if not count:
        return []
    return [f"binds {count} imports by dynamic lookup, first: {first}, so dyld searches every loaded image for each"]


def is_test_library(install_name: str) -> bool:
    """Whether a library is one that only tests load: by a component of its
    install name, or by the developer directory it is loaded from."""
    return bool(DEVELOPER_LIBRARIES.search(install_name)) or any(
        TEST_SUPPORT.match(part) for part in install_name.split("/"))


def test_support_links(path: Path) -> list[str]:
    """How one Mach-O file links test support: a load command that names a test
    library, and a test-support library whose code is in the file. The strings
    of a debug map's paths are no evidence, only the load commands and what
    the code and its symbols carry."""
    code = host_code(path)
    if code is None:
        return []
    data, base = code
    found = [f"loads {name}, which only tests load" for name in loaded_libraries(data, base) if is_test_library(name)]
    data = without_debug_map(data, base, keep=SYMBOL_STABS)
    found.extend(f"links {name.decode()}, which only tests link" for name in TEST_SUPPORT_LIBRARIES if name in data)
    return found


def loads_core_bluetooth(path: Path) -> bool | None:
    """Whether one Mach-O file has a load command for CoreBluetooth (strong or weak); None for a file that is no
    Mach-O."""
    code = host_code(path)
    if code is None:
        return None
    data, base = code
    return any(CORE_BLUETOOTH in name.split("/") for name in loaded_libraries(data, base))


def bluetooth_missing(app: Path) -> list[str]:
    """The application's code carries the radio: its executable, or the dylib beside it where a debug build keeps
    the code, loads CoreBluetooth. A bundle without an executable, one that is no Mach-O and one this check cannot
    read are reported by the other checks."""
    own = executables_of(app)
    if not own:
        return []
    try:
        readings = [loads_core_bluetooth(binary) for binary in [*own, *sorted(app.glob("*.dylib"))]]
    except (OSError, struct.error, UnsupportedContainer):
        return []
    if readings[0] is None or any(readings):
        return []
    return [
        f"{own[0].relative_to(app)}: loads no {CORE_BLUETOOTH}, so this build has none of Bluetooth LE "
        "(the ANDARIUM_BLUETOOTH condition of Andarium/Config/Andarium.xcconfig is not defined for it)"]


def names_in_host_code(path: Path, names: tuple[bytes, ...]) -> list[bytes] | None:
    """Which of `names` the host code of one Mach-O file carries (the guest's
    sections of every slice, and a debug map's paths, are not host code); None
    for a file that is no Mach-O. scripts/check-host-name.py asks this of the
    packaged frameworks."""
    code = host_code(path)
    if code is None:
        return None
    data, base = code
    data = without_debug_map(data, base, keep=SYMBOL_STABS)
    return [name for name in names if name in data]


def simulator_only_settings(path: Path) -> list[str]:
    """The settings of the Simulator's runtimes whose names the code of one
    Mach-O file carries."""
    return [
        f"carries {name.decode()}, which only a Simulator runtime reads"
        for name in names_in_host_code(path, SIMULATOR_ONLY_SETTINGS) or []]


def executables_of(bundle: Path) -> list[Path]:
    """The executable of one bundle, if its Info.plist names one."""
    try:
        with (bundle / "Info.plist").open("rb") as handle:
            name = plistlib.load(handle).get("CFBundleExecutable")
    except (OSError, plistlib.InvalidFileException, ValueError):
        return []
    return [bundle / name] if isinstance(name, str) and (bundle / name).is_file() else []


def executables(app: Path) -> list[Path]:
    """The executables of the application and of its embedded frameworks."""
    return [
        binary
        for bundle in [app, *sorted((app / "Frameworks").glob("*.framework"))]
        for binary in executables_of(bundle)
    ]


def test_support(app: Path) -> list[str]:
    """The test bundles, test frameworks and test-support libraries anywhere in
    the application."""
    found = []
    for directory, directories, files in os.walk(app):
        for name in list(directories):
            if TEST_SUPPORT.match(name):
                found.append(str((Path(directory) / name).relative_to(app)))
                directories.remove(name)
        found.extend(
            str((Path(directory) / name).relative_to(app))
            for name in files if TEST_SUPPORT.match(name))
    return sorted(found)


def main() -> int:
    # A path of the build host may be in any script.
    for stream in (sys.stdout, sys.stderr):
        stream.reconfigure(errors="backslashreplace")
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path, help="the built application bundle")
    options = parser.parse_args()
    app = options.app

    try:
        with (app / "Info.plist").open("rb") as handle:
            info = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError):
        emit(f"{app}: has no readable Info.plist", error=True)
        return 1

    problems = [
        f"{app.name}: {problem}"
        for problem in follow_x_problems(info) + feedback_problems(info) + update_problems(info) + bluetooth_problems(info)]
    for binary in executables(app):
        name = binary.relative_to(app)
        try:
            # The application's own executable is stripped when Xcode archives it.
            problems.extend(
                f"{name}: {trace}" for trace in build_host_traces(binary, debug_map=binary.parent != app))
            problems.extend(f"{name}: {link}" for link in test_support_links(binary))
            problems.extend(f"{name}: {setting}" for setting in simulator_only_settings(binary))
            problems.extend(f"{name}: {bind}" for bind in flat_namespace_binds(binary))
        except UnsupportedContainer as error:
            problems.append(f"{name}: is {error}, which this check does not read")
        except (OSError, struct.error) as error:
            problems.append(f"{name}: cannot be read ({getattr(error, 'strerror', None) or error})")
    problems.extend(bluetooth_missing(app))
    # A debug build keeps the application's code in a dylib beside the executable, which loads what the code uses.
    for binary in sorted(app.glob("*.dylib")):
        try:
            problems.extend(f"{binary.name}: {bind}" for bind in flat_namespace_binds(binary))
        except (OSError, struct.error, UnsupportedContainer) as error:
            problems.append(f"{binary.name}: cannot be read ({getattr(error, 'strerror', None) or error})")
    problems.extend(
        f"{path}: a test bundle or test framework; archive the application without its tests"
        for path in test_support(app))
    for problem in problems:
        emit(problem, error=True)
    if problems:
        return 1
    emit(f"{app.name}: ready to archive")
    return 0


if __name__ == "__main__":
    sys.exit(main())
