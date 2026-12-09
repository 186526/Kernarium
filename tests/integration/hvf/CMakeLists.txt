# SPDX-License-Identifier: GPL-2.0-or-later

# The check-hvf tests. Each one is a #[test] function in an integration-test
# target of the Rust workspace under darwin/vmm, run through run_vmm_test.py,
# which skips on a host whose hypervisor cannot answer hv_vm_create and fails
# on every other non-zero status. A name the runner does not know fails, so a
# name added here without a test cannot pass.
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
    vmm-block-async)
    uml_add_integration_test(
        NAME ${_check}
        COMMAND ${Python3_EXECUTABLE} -B
            ${CMAKE_CURRENT_SOURCE_DIR}/run_vmm_test.py
            --name ${_check}
        LABELS hvf;vmm
        TIMEOUT 1800)
    # The runner skips only where hv_vm_create answers HV_UNSUPPORTED or
    # HV_DENIED. One cargo invocation runs at a time: a second one would wait
    # on the workspace's build-directory lock.
    set_tests_properties(${_check} PROPERTIES
        SKIP_RETURN_CODE 77
        RESOURCE_LOCK vmm-cargo)
endforeach()
