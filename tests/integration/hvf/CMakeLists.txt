# SPDX-License-Identifier: GPL-2.0-or-later

# The check-hvf tests. Each one is a #[test] function in an integration-test
# target of the Rust workspace under darwin/vmm, run through run_vmm_test.py,
# which skips only on a host whose hypervisor cannot answer hv_vm_create and
# fails on every other non-zero status or failed run. The runner runs the test
# binary with --nocapture and reads the code a body prints before leaving, so a
# body that finds the host cannot create a VM reports hv_vm_create's answer and
# exits with status 0 ahead of the harness verdict. A name the runner does not
# know fails, so a name added here without a test cannot pass.
foreach(_check IN ITEMS
    vmm-machine-create
    vmm-vcpu-qos
    vmm-footprint
    vmm-idle-wfi
    vmm-wfi-threshold
    vmm-gic-injection
    vmm-fdt-matches-gic
    vmm-boot-protocol
    vmm-vhost-user-connect
    vmm-vhost-user-kick
    vmm-vhost-user-call
    vmm-mem-table-translate
    vmm-block-async
    vmm-run-loop)
    uml_add_integration_test(
        NAME ${_check}
        COMMAND ${Python3_EXECUTABLE} -B
            ${CMAKE_CURRENT_SOURCE_DIR}/run_vmm_test.py
            --name ${_check}
        LABELS hvf;vmm
        TIMEOUT 1800)
    # The runner skips only where hv_vm_create answers HV_UNSUPPORTED or
    # HV_DENIED. One cargo invocation runs at a time: a second one would wait
    # on the target directory's lock. The shared build-tree scratch directory
    # keeps cargo from leaving an untracked target/ tree in darwin/vmm.
    set_tests_properties(${_check} PROPERTIES
        SKIP_RETURN_CODE 77
        RESOURCE_LOCK vmm-cargo)
    set_property(TEST ${_check} APPEND PROPERTY ENVIRONMENT
        CARGO_TARGET_DIR=${CMAKE_BINARY_DIR}/test-scratch/vmm-cargo-target)
endforeach()
