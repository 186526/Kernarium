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

# The launcher's device sockets: one per device, each path handed to the VMM,
# and both the VMM and the listeners gone before the launcher exits. The test
# plays the VMM, so it needs the launcher built and a host that can run it.
if(TARGET uml-hvf-launcher)
    uml_add_tooling_test(
        NAME vmm-hvf-launcher-sockets
        COMMAND ${Python3_EXECUTABLE} -B
            ${PROJECT_SOURCE_DIR}/tests/tooling/vmm/test_hvf_launcher_sockets.py
            $<TARGET_FILE:uml-hvf-launcher>
        LABELS vmm;hvf
        TIMEOUT 120)
    set_tests_properties(vmm-hvf-launcher-sockets PROPERTIES
        SKIP_RETURN_CODE 77)
endif()
