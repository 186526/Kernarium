# SPDX-License-Identifier: GPL-2.0-or-later

# The Rust checks of the HVF workspace in darwin/vmm. The runner skips on a
# host without cargo, the pinned toolchain, rustfmt or clippy, and on a tree
# whose workspace is absent.
uml_add_tooling_test(
    NAME vmm-cargo-workspace
    COMMAND ${PROJECT_SOURCE_DIR}/tests/tooling/vmm/test_cargo_workspace.sh
    LABELS vmm;rust
    TIMEOUT 1800)
set_tests_properties(vmm-cargo-workspace PROPERTIES
    SKIP_RETURN_CODE 77
    RESOURCE_LOCK vmm-cargo)
