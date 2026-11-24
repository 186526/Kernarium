#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The bug report form asks how Andarium was installed in the sheet's own words.

Send feedback's installation picker (`SendFeedbackInstallMethod`) and the issue
form's `install` dropdown name the same tools in the same order, so a report
from either place compares as text. The form says a little more than the
picker: a suffix on two tools that says which source to name, and "Other" with
where to say which. The check reads both files as text and compares the rest:
a row only the form has fails. The fixtures change one thing each.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(".")

PICKER = "Andarium/Andarium/Shared/Feedback/Logic/SendFeedbackInstallMethod.swift"
FORM = ".github/ISSUE_TEMPLATE/bug-report.yml"

# What the form adds to a tool's name: the only difference allowed.
SUFFIXES = (" (the source or the IPA)", " (say which in the next box)")


def picker_names(source: str) -> list[str]:
    """The tools in the order the picker lists them (the enum's cases), by name."""
    declared: list[str] = []
    for line in source.splitlines():
        match = re.fullmatch(r"\s*case ([a-zA-Z]+(?:, [a-zA-Z]+)*)", line)
        if match:
            declared += match.group(1).split(", ")
    names = dict(re.findall(r'^\s*case \.([a-zA-Z]+): "([^"]+)"', source, re.MULTILINE))
    missing = [case for case in declared if case not in names]
    if not declared or missing:
        raise ValueError(f"the picker's cases without a name: {missing or 'no cases found'}")
    return [names[case] for case in declared]


def form_options(form: str) -> list[str]:
    """The options of the `install` dropdown, as written."""
    lines = form.splitlines()
    for index, line in enumerate(lines):
        if line.strip() == "id: install" and index > 0 and lines[index - 1].strip() == "- type: dropdown":
            break
    else:
        raise ValueError("the form has no dropdown with the id install")
    options: list[str] = []
    in_options = False
    for line in lines[index + 1 :]:
        stripped = line.strip()
        if stripped == "options:":
            in_options = True
        elif in_options and stripped.startswith("- "):
            options.append(stripped[2:])
        elif in_options and stripped:
            break
        elif stripped.startswith("- type:"):
            break
    if not options:
        raise ValueError("the install dropdown has no options")
    return options


def problems(source: str, form: str) -> list[str]:
    """What keeps the form's rows from being the picker's, empty when they agree."""
    found: list[str] = []
    expected = picker_names(source)
    shared: list[str] = []
    extra: list[str] = []
    for option in form_options(form):
        name = option
        for suffix in SUFFIXES:
            name = name.removesuffix(suffix)
        (shared if name in expected else extra).append(name)
    if extra:
        found.append(f"rows the picker does not have: {extra}")
    left_out = [name for name in expected if name not in shared]
    if left_out:
        found.append(f"tools the form does not list: {left_out}")
    if not extra and not left_out and shared != expected:
        found.append(f"the form's order {shared} is not the picker's {expected}")
    return found


class InstallMethodForm(unittest.TestCase):
    def setUp(self) -> None:
        self.source = (ROOT / PICKER).read_text()
        self.form = (ROOT / FORM).read_text()

    def test_the_picker_lists_its_tools_in_the_documented_order(self) -> None:
        names = picker_names(self.source)
        self.assertEqual(names[0], "AltStore")
        self.assertEqual(names[-1], "Other", "Other is the picker's last row")
        self.assertEqual(len(names), len(set(names)))

    def test_the_form_asks_for_the_pickers_tools_in_the_pickers_order(self) -> None:
        self.assertEqual(problems(self.source, self.form), [])

    def test_trollstore_is_in_neither_list(self) -> None:
        # It cannot install on iOS 26, the application's minimum.
        self.assertNotIn("TrollStore", picker_names(self.source))
        self.assertNotIn("TrollStore", form_options(self.form))

    def test_a_row_only_the_form_has_is_found(self) -> None:
        form = self.form.replace(
            "        - Other (say which in the next box)\n",
            "        - TestFlight or App Store (an earlier build)\n        - Other (say which in the next box)\n",
        )
        self.assertNotEqual(form, self.form)
        self.assertEqual(
            problems(self.source, form), ["rows the picker does not have: ['TestFlight or App Store (an earlier build)']"]
        )

    def test_a_tool_the_form_lacks_is_found(self) -> None:
        form = self.form.replace("        - Sideloadly\n", "")
        self.assertNotEqual(form, self.form)
        self.assertEqual(problems(self.source, form), ["tools the form does not list: ['Sideloadly']"])

    def test_a_tool_of_the_form_the_picker_lacks_is_found(self) -> None:
        form = self.form.replace("        - Feather\n", "        - Feather\n        - Cydia Impactor\n")
        self.assertEqual(problems(self.source, form), ["rows the picker does not have: ['Cydia Impactor']"])

    def test_a_different_order_is_found(self) -> None:
        form = self.form.replace("        - Feather\n        - Plume Impactor\n", "        - Plume Impactor\n        - Feather\n")
        self.assertNotEqual(form, self.form)
        (found,) = problems(self.source, form)
        self.assertIn("is not the picker's", found)

    def test_a_tool_the_picker_gains_is_found(self) -> None:
        source = self.source.replace('        case .other: "Other"\n', '        case .other: "Other"\n        case .more: "More"\n')
        source = source.replace("    case other\n", "    case other, more\n")
        self.assertNotEqual(source, self.source)
        self.assertEqual(problems(source, self.form), ["tools the form does not list: ['More']"])

    def test_a_form_without_the_dropdown_or_a_picker_without_cases_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            problems(self.source, self.form.replace("id: install\n", "id: installed\n"))
        with self.assertRaises(ValueError):
            problems("enum Nothing {}\n", self.form)


def main() -> int:
    global ROOT
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[3])
    args, rest = parser.parse_known_args()
    ROOT = args.root
    return 0 if unittest.main(argv=[sys.argv[0], *rest], exit=False).result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
