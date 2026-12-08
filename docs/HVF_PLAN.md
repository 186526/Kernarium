# HVF mode implementation plan

[`MISSION.md`](MISSION.md) states what the HVF mode must be. This document
states the work that does not exist yet. Every item is one checkbox, names the
file it produces, and ends with the command that decides it is done. An item
that lands is deleted from this file; the result is stated in the owning
document instead.

A group is a reading unit, not a build order. The order below is the order a
reader needs the material. What must happen first is the dependency list:

- `A1` before every other item: it adds the option that guards the whole tree.
- `A2`, `A3`, `A4`, `A5` are one sequence; each needs the one before it.
- `C1` before `D1`, which calls the bindings.
- `B1`, `B2` before the first item whose `Verify:` names `hvf-vmm`, because a
  test cannot run before its preset exists. `B3` and `B4` land with the first
  test they cover, and `B5` lands with `C1`. `B1` configures once `I1` has
  named the `hvf-6.18` product and `I4` has accepted its artifact.
- `D1` before every `check-hvf` test of groups `E`, `F`, `G` and `J`.
- `I1` before `I2`, and `I2` before `I3` and `I4`.
- `I5` before `C1`'s build runs offline, and `I6` before `C3`'s checker
  admits `.rs`. Both are first changes to their files, so neither waits for
  any other item.
- `E1` before `E6`, and `E6` before every `check-hvf` boot of groups `F`,
  `G` and `J`. `G1` writes the tree `E6` places, so `G1` precedes `E6`.
- `E4` needs a host that answers `hv_gic_create`; `E4a` covers every other
  host, so one of the two lands for each supported device and `G2` follows
  whichever the host selects.
- `J1` and `F1` are the same file and land together. `J3` and `E2` are the
  same file and land together.

An item whose `Verify:` runs a test of group `E`, `F`, `G` or `J` is therefore
checkable only after that test exists; until then its verification is the
item that adds the test.

## A. Build integration and layer ownership

The Rust objects join the `uml_emulator` archive, so no new architecture layer
exists. `cmake/UmlArchitecture.cmake:10` keeps its eight layer names and
`scripts/audit-cmake-file-api.cmake:98-103` keeps its edge table. The one
declared target this mode adds is the archive builder, and it declares the
layer the archive belongs to.

- [ ] A1. `CMakeLists.txt` declares
      `option(UML_BUILD_HVF_VMM "Build the HVF virtual machine monitor" OFF)`
      beside the other `UML_BUILD_*` options, and `darwin/CMakeLists.txt` adds
      `add_subdirectory(vmm)` guarded by it, after
      `add_subdirectory(device/camera)` and before `add_subdirectory(runtime)`.
      The guard is required: the workspace needs an Apple host with the Apple
      Rust targets, and a macOS unit-test configure must keep working without
      them.
      Verify: a configure with the option `OFF` writes no `uml_hvf_vmm_rust`
      row into `<build>/uml-architecture-targets.tsv`, and a configure with
      the option `ON` writes one.

- [ ] A2. `darwin/vmm/CMakeLists.txt` defines `uml_hvf_vmm_rust` as a custom
      target that runs `darwin/vmm/build.sh`, publishes each object as a
      `BYPRODUCTS` entry, and calls
      `uml_declare_architecture_target(uml_hvf_vmm_rust emulator)`. The
      declaration is required because the directory is under `darwin/`
      (`cmake/UmlArchitecture.cmake:66-74`; an undeclared target there is a
      configure error), and `emulator` is the layer of the archive the objects
      join. Precedent: `darwin/cpu/arm64/aot/CMakeLists.txt:283` declares its
      custom target the same way. A custom target with `BYPRODUCTS` is
      required rather than `add_custom_command`: a command's `OUTPUT` in one
      directory is not a known rule in another, and the consumer is
      `darwin/emulator/CMakeLists.txt`.
      Verify: a configure with `UML_BUILD_HVF_VMM=ON` succeeds and writes a
      `uml_hvf_vmm_rust` row into `<build>/uml-architecture-targets.tsv`; the
      same configure fails with `Darwin target has no architecture
      declaration` when the declaration is removed.

- [ ] A3. `darwin/emulator/CMakeLists.txt` adds the object to
      `add_library(uml_emulator STATIC ...)`. No source-file property is
      needed: `$<TARGET_OBJECTS:uml_emulator_boundary>` already fixes the
      archive's linker language, and CMake treats an `.o` source as an
      external object, so the file joins the archive as a member instead of
      being compiled. A target whose only source is such an object fails at
      configure with `CMake can not determine linker language`, which is why
      the object is never put in an archive of its own.
      Verify: a configure and build of a fresh tree succeed, and
      `ar t .build/presets/<preset>/darwin/emulator/libuml_emulator.a` lists
      `hvf_vmm.o`.

- [ ] A4. `darwin/vmm/build.sh` builds the workspace and produces one
      relocatable object per platform. It runs
      `cargo build --release --target <triple>`, extracts `libhvf_vmm.a` into a
      temporary directory, and runs `ld -r -o <out>.o <members>`.
      The extraction is not a bare `ar x`: a Rust `staticlib` can carry two
      members with the same basename from different codegen units, and
      extracting them into one directory silently overwrites one. The script
      extracts each member under a unique name (`ar t` for the list, then
      `ar xN` or a per-member `ar p ... > <index>-<name>.o`), and it skips
      `__.SYMDEF`, which is an archive index and not an object. `ld -r` then
      needs the platform spelled out on a cross-build: `-arch arm64` plus
      `-platform_version <platform> <min> <sdk>`, because the object ends up
      in an xcframework slice and a missing platform tag makes the slice
      invalid. `-exported_symbols_list` limits the result to `_uml_hvf_vmm_*`
      so the archive does not carry Rust's internal symbols.
      Both steps are required: `ld -r` given an archive writes an empty object
      with no symbols, and a Rust `staticlib` passed to `add_library` as a
      source is embedded as one opaque member whose symbols the linker cannot
      resolve.
      Verify: `nm -g <out>.o | grep ' T _uml_hvf_vmm_'` prints each exported
      entry point, `nm -g <out>.o` prints no Rust-mangled symbol, and
      `ls -l <out>.o` is not a few hundred bytes.

- [ ] A5. `darwin/emulator/CMakeLists.txt` adds
      `add_dependencies(uml_emulator uml_hvf_vmm_rust)` inside
      `if(UML_BUILD_HVF_VMM)`, so the object exists before the archive links.
      Verify: `ar t .build/presets/<preset>/darwin/emulator/libuml_emulator.a`
      lists `hvf_vmm.o`, and `nm -g` on the archive shows each
      `_uml_hvf_vmm_` entry point defined.

- [ ] A6. `scripts/build-xcframework.sh` passes
      `-DUML_BUILD_HVF_VMM=ON` in `build_slice`, so a packaged slice carries
      the object, and builds the Rust workspace for `aarch64-apple-darwin`,
      `aarch64-apple-ios` and `aarch64-apple-ios-sim` before the archive
      is verified.
      Verify: `ctest --test-dir .build/presets/macos-unit -R
      '^xcframework-output-safety$' --output-on-failure` still passes, and a
      macOS slice build produces an archive carrying `hvf_vmm.o`.

- [ ] A7. `scripts/check-public-api.py` holds the HVF entry points to their
      declarations the way it holds `_uml_emulator_`. Five changes: replace
      `OWNED_PREFIX` (line 29) with a table keyed by header directory that
      also names `_uml_hvf_vmm_`; apply the table at `:133`, where
      `fields[-1].startswith(OWNED_PREFIX)` decides which `nm` lines enter
      `definitions`, so the collector keys on the full symbol and the prefix
      it belongs to rather than on one constant; apply it again at `:135`
      (which hard-codes `"_" + name` for every declared function); make
      `--headers` repeatable so one run reads both `darwin/api/include/uml`
      and `darwin/vmm/include`; and take the union of the declared functions.
      Without the `:133` and `:135` changes the two prefixes cannot coexist:
      a name is checked against one prefix for every header root, and a
      prefix missing from `:133` keeps its symbols out of `definitions`
      entirely, so every declared HVF function reports zero definitions.
      `scripts/build-xcframework.sh:75` then invokes the checker once with
      both `--headers` values, and
      `tests/tooling/cmake/test_check_public_api.py` gains two fixtures: one
      archive that defines both prefixes and passes, and one whose
      `_uml_hvf_vmm_` symbol is undeclared and must fail.
      Without this item the archive exports a C ABI that no check covers.
      Verify: `ctest --test-dir .build/presets/macos-unit -R
      '^xcframework-public-api-check$' --output-on-failure`.

## B. Hypervisor workflow and test registration

The `check-hvf` name in
[`MISSION.md`](MISSION.md#the-hvf-runtime-is-written-in-rust) is the entry
point every item that needs a hypervisor is verified through. It is a workflow
of its own because no existing preset can express it: `check-unit` runs on any
macOS host, and these tests need a device that answers `hv_vm_create`.

- [ ] B1. `CMakePresets.json` gains a `macos-hvf` configure preset that
      inherits `macos-integration` and sets `UML_BUILD_HVF_VMM` on,
      `UML_BUILD_UNIT_TESTS` off and `UML_KERNEL_PRODUCT` to `hvf-6.18`; an
      `hvf-vmm` test preset that selects its tests by
      `filter.include.name` alone; and an `hvf-vmm-test-binaries` build
      preset. Inheriting `macos-integration` rather than `macos-unit` is what
      makes the preset configure at all: `macos-integration` sets
      `UML_BUILD_CLI` and `UML_BUILD_GPU` to true, and those two are what
      pull `kernel/` in (`CMakeLists.txt:259-261`) and satisfy
      `darwin/CMakeLists.txt:36-47`. The integration switch is required
      because the tests of groups `E` to `G` and `J` boot a kernel
      (`CMakePresets.json:23` sets it to false in `macos-unit`).
      `UML_KERNEL_PRODUCT` names the new family I1 adds, and the artifact it
      selects is the one I4 accepts, so `B1` configures after both land.
      Verify: `cmake --preset macos-hvf` configures with a staged
      `rootfs.erofs` and an accepted `hvf-6.18` artifact, and
      `ctest --preset hvf-vmm -N` lists the tests.

- [ ] B2. `CMakePresets.json` gains the `check-hvf` workflow preset whose
      steps are `macos-hvf`, `hvf-vmm-test-binaries`, and `hvf-vmm`.
      Verify: `cmake --list-presets=workflow | grep check-hvf` prints it, and
      `cmake --workflow --preset check-hvf` runs the three steps.

- [ ] B3. `tests/CMakeLists.txt` calls
      `uml_finalize_test_preset_binary_target(hvf-vmm hvf-vmm-test-binaries)`
      beside the `unit-gpu` call at line 114, inside
      `if(UML_BUILD_HVF_VMM AND UML_BUILD_INTEGRATION_TESTS)`, so the build
      preset names one aggregate instead of repeating the test list.
      Verify: the finalize call reports no error, and `ctest --preset hvf-vmm
      -N` runs from a tree that configured with the same switch.

- [ ] B4. Every test in groups `E` to `G` and in group `J` registers with
      `uml_add_integration_test` and then sets its skip code:
      `set_tests_properties(<name> PROPERTIES SKIP_RETURN_CODE 77)`. The
      helper has no `SKIP_RETURN_CODE` keyword
      (`cmake/UmlTesting.cmake:209-210`), and the suite sets it this way
      everywhere else (`tests/integration/CMakeLists.txt:1569`). The runner
      exits 77 only where `hv_vm_create` answers `HV_UNSUPPORTED` or
      `HV_DENIED`; every other non-zero code is a failure, because a bad
      argument or `HV_ERROR` on a host that has a hypervisor is a defect and
      a skip would hide it.
      Verify: `cmake --workflow --preset check-hvf` reports those tests
      skipped on a host without a hypervisor and passed on one with it.

- [ ] B5. `tests/tooling/vmm/ToolingTests.cmake` registers
      `vmm-cargo-workspace` through `uml_add_tooling_test`, and
      `tests/tooling/CMakeLists.txt` includes that module beside
      `cmake/ToolingTests.cmake`. `tests/tooling/vmm/test_cargo_workspace.sh`
      runs `cargo fmt --check`, `cargo clippy -- -D warnings` and
      `cargo test --locked`, and exits 77 when `cargo` or a component is
      absent. A tooling test is required rather than a unit test, because
      `cmake/UmlTesting.cmake:217-229` refuses a shell runner in the `unit`
      suite, and `check-unit` still runs it through its `tooling-unit` step.
      Verify: `ctest --test-dir .build/presets/macos-unit -R
      '^vmm-cargo-workspace$' --output-on-failure`.

## C. Rust workspace and its checks

The workspace keeps `unsafe` inside three crates, each a boundary rather than
a layer. `hvf-sys` owns the FFI declarations and the `hv_return_t`
conversion, and exposes a safe API over them: `Vm`, `Vcpu` and `VcpuExit`
are safe types whose constructors and methods wrap each `hv_*` call, and
each wrapping block carries a `// SAFETY:` line. `net-sys` owns the four
`darwin_uml_net_*` imports, each behind a safe Rust function. `vmm-ffi` owns
the exported `uml_hvf_vmm_*` entry points, each behind a safe Rust function
that calls `vmm`'s API. The dependency edges run one way, `vmm -> hvf-sys`,
`vmm -> net-sys` and `vmm-ffi -> vmm`: `vmm` calls the hypervisor bindings
and the network imports, and `vmm-ffi` exports the entry points `vmm`
provides, so one crate holding both directions would make `vmm` and that
crate depend on each other. `vmm` and `vmm-cli` declare
`#![forbid(unsafe_code)]` and hold no `unsafe` block at all. Guest RAM is
allocated with `GuestMemoryMmap::from_ranges`, a safe function that builds
each region through `MmapRegionBuilder::new`; `MmapRegion::from_range` is not
used, because it exists only under the `xen` feature. The two `unsafe`
constructors `MmapRegion::build_raw` and
`MmapRegion::with_raw_mmap_pointer` stay unused. `cargo clippy -- -D
clippy::undocumented_unsafe_blocks` requires a `// SAFETY:` line above every
remaining `unsafe` block.

The vhost-user message layer is first-party, because no published crate
provides it for a Darwin target:
[`vhost 0.18.1`](https://github.com/rust-vmm/vhost) does not compile there.
Its `src/backend.rs:18` and `src/vhost_user/frontend.rs:15` name
`vmm_sys_util::eventfd::EventFd` unconditionally, and
`vmm-sys-util 0.15.0` compiles `src/linux/` (which holds `eventfd`) only for
`target_os = "linux"` and `"android"`. `EventFd` appears in the
`VhostBackend` trait's methods, so no feature selection removes it. The
`VhostHeader` wire format is 12 bytes and is stated in
`darwin/device/vhost_user/vhost_user_protocol.hpp:57-61`, so the header and
payload encoding are small enough to own. Descriptor passing uses
`vmm_sys_util::sock_ctrl_msg::ScmSocket`, which has a Darwin branch
(`src/unix/sock_ctrl_msg.rs:31-33`, `:57-65`).

- [ ] C1. `darwin/vmm/Cargo.toml` is a workspace with members `hvf-sys`,
      `net-sys`, `vmm-ffi`, `vmm`, and `vmm-cli`. `darwin/vmm/Cargo.lock` is
      committed. `vmm` depends on `hvf-sys` and `net-sys`, and `vmm-ffi`
      depends on `vmm`; `vmm` never depends on `vmm-ffi`, because Cargo
      rejects a cycle. `Cargo.lock` records the three edges.
      Verify: `cargo metadata --manifest-path darwin/vmm/Cargo.toml --locked`
      exits 0.

- [ ] C1a. `hvf-sys` exposes safe `Vm`, `Vcpu` and `VcpuExit` types whose
      methods wrap every `hv_*` call, `net-sys` exposes a safe wrapper over
      each `darwin_uml_net_*` import, and `vmm-ffi` exposes a safe wrapper
      over each exported `uml_hvf_vmm_*` entry point. `vmm` and `vmm-cli`
      declare `#![forbid(unsafe_code)]`. No `unsafe` block appears outside
      `darwin/vmm/hvf-sys/src`, `darwin/vmm/net-sys/src` and
      `darwin/vmm/vmm-ffi/src`. Those three crates are also the only ones
      that name `Hypervisor.framework`, `libHypervisor` or a
      `darwin_uml_net_*` symbol.
      Verify: `cargo clippy --manifest-path darwin/vmm/Cargo.toml
      --workspace -- -D warnings -D clippy::undocumented_unsafe_blocks`, then
      `grep -rnE 'unsafe[[:space:]]*\{|unsafe fn|unsafe impl|unsafe\('
      darwin/vmm/vmm/src darwin/vmm/vmm-cli/src` prints nothing. The pattern
      matches `unsafe` as a keyword; the crate's own `#![forbid(unsafe_code)]`
      line contains the word and is not a use.

- [ ] C2. `darwin/vmm/rust-toolchain.toml` pins the toolchain and the
      `clippy` and `rustfmt` components.
      Verify: `cargo fmt --check --manifest-path darwin/vmm/Cargo.toml`.

- [ ] C3. `tests/tooling/cmake/check_license_headers.py:41` adds `.rs` and
      `.toml` to `SOURCE_SUFFIXES` (I6 does the same change; the two land
      together), and every Rust source and `Cargo.toml` outside
      `darwin/vmm/vendor/` carries `// SPDX-License-Identifier:
      GPL-2.0-or-later` or `# SPDX-License-Identifier: GPL-2.0-or-later`. The
      checker already accepts `//` and `#` as comment markers (`:111`).
      Verify: `ctest --test-dir .build/presets/macos-unit -R
      '^repository-license-headers$' --output-on-failure`.

- [ ] C4. `darwin/vmm/include/uml_hvf_vmm.h` declares
      `uml_hvf_vmm_create`, `uml_hvf_vmm_run`, `uml_hvf_vmm_stop` and
      `uml_hvf_vmm_destroy`; `vmm-ffi` defines them as `#[unsafe(no_mangle)]
      pub extern "C"` functions that call the safe `vmm` entry points, and
      `vmm-cli` links `vmm` and calls those. Exporting the C ABI from
      `vmm-ffi` rather than from `vmm` is what keeps the latter under
      `#![forbid(unsafe_code)]`, because Rust 2024 requires `unsafe` on the
      `no_mangle` attribute and on every dereference of a raw pointer a C
      caller passes in. The header is the ABI A7 checks.
      Verify: `nm -g .build/presets/<preset>/darwin/emulator/libuml_emulator.a`
      defines each of the four, and
      `grep -c uml_hvf_vmm_ darwin/vmm/include/uml_hvf_vmm.h` counts the same
      names.

## D. Hypervisor bindings

- [ ] D1. `darwin/vmm/hvf-sys/src/lib.rs` declares `hv_vm_create`,
      `hv_vm_destroy`, `hv_vm_map`, `hv_vm_unmap`, `hv_vcpu_create`,
      `hv_vcpu_run`, `hv_vcpu_set_reg`, `hv_vcpu_get_reg`, `hv_vcpus_exit`,
      `hv_vm_get_max_vcpu_count` and the `hv_return_t` code set.
      Verify: `cargo build -p hvf-sys` on a host where the target carries the
      symbols, and `cargo test -p hvf-sys` for the declarations alone.

- [ ] D2. `darwin/vmm/hvf-sys/build.rs` links `Hypervisor.framework` on macOS
      and the decompiled `utmapp/Hypervisor` library on an iOS device, selected
      by `CARGO_CFG_TARGET_OS` and `CARGO_CFG_TARGET_ABI`. The simulator slice
      is a third case: `aarch64-apple-ios-sim` reports `TARGET_OS = "ios"`
      with `TARGET_ABI = "sim"`, it runs on the Mac's own hypervisor rather
      than the device's, and the decompiled library is built for the device
      platform, so linking it into the simulator slice is a platform mismatch.
      The simulator slice therefore compiles `hvf-sys` with a stub backend
      whose every call returns `HV_UNSUPPORTED`, and the file that selects the
      backend is a `cfg` block, not a runtime test.
      `hv_gic_*` are not in the decompiled iOS library and are macOS 15.0 API,
      so `hvf-sys` resolves them with `dlsym(RTLD_DEFAULT, ...)` instead of
      declaring them `extern "C"`: a plain declaration compiles but makes the
      symbol a link-time requirement, which fails on an iOS target that lacks
      it and makes `dyld` abort on a macOS host older than 15.0 before any
      probe runs. Each resolution is cached in a `OnceLock`, and a host that
      answers null takes the E4a path.
      The library is a Git repository, not a release archive, so it takes a
      `dependencies/manifest.tsv` row with `products` set to `hvf-vmm` and a
      full commit identity; I5 adds that row and lists `hvf-vmm` in
      `dependencies/prepare.sh`'s `--product` help text (`:42`), since
      `selected_product` (`:632-639`) reads the manifest's `products` column
      and the row needs a product name to be prepared at all.
      Verify: `cargo build -p hvf-sys --target aarch64-apple-ios` links on an
      Apple host, `cargo build -p hvf-sys --target aarch64-apple-ios-sim`
      links without the decompiled library, and
      `dependencies/prepare.sh --product hvf-vmm --root external/sources
      --validate-manifest-only` accepts the row.

- [ ] D3. `hvf-sys` maps `HV_UNSUPPORTED` (`0xfae9400f`) and `HV_DENIED`
      (`0xfae94007`) to distinct error values, and every other non-zero
      `hv_return_t` keeps its raw code and the call name in its message.
      Verify: `cargo test -p hvf-sys` covers the mapping without a hypervisor.

## E. Virtual machine core

- [ ] E1. `vmm/src/machine.rs` creates one VM, maps guest RAM with
      `hv_vm_map` at the 16 KiB host-page granularity
      `darwin/device/vhost_user/vhost_user_protocol.hpp:114` states, creates
      one vCPU per configured count, and destroys both on drop.
      Verify: the `check-hvf` test `vmm-machine-create`.

- [ ] E2. `vmm/src/exit.rs` handles the exit reasons the guest produces:
      `EC_AA64_HVC` for PSCI, `EC_DATAABORT` for MMIO, `EC_WFX` for WFE/WFI,
      and `EC_SYSTEMREGISTERTRAP` for the trapped system registers. Each
      handler returns the register and memory it needs in a value the run loop
      owns. `EC_WFX` is not a no-op: a WFI the VMM acknowledges without
      parking the vCPU leaves the host core spinning, so the handler parks
      the vCPU until an interrupt is pending, a mapped timer expires, or the
      run loop is asked to stop, and `hv_vcpu_run` is not called again before
      one of those. A WFE with no other vCPU in the same cluster is treated as
      WFI.
      Verify: `cargo test -p vmm` covers each reason through a simulated
      exit, and the `check-hvf` test `vmm-idle-wfi` measures host CPU time
      across an idle second against a bound the test states.

- [ ] E3. `vmm/src/psci.rs` answers `PSCI_VERSION`, `PSCI_FEATURES`,
      `CPU_ON`, `CPU_OFF`, `SYSTEM_OFF`, `SYSTEM_RESET` and
      `MIGRATE_INFO_TYPE`, so a standard arm64 kernel brings up its secondary
      CPUs, parks one, and powers off. `PSCI_FEATURES` answers
      `PSCI_RET_NOT_SUPPORTED` (`-1`) for an unknown function id and
      `PSCI_RET_SUCCESS` (`0`) for each one above, because the kernel probes
      it during bring-up; answering zero for an unknown id would tell the
      kernel every optional call exists. `CPU_ON` and `CPU_OFF` answer both
      the SMC32 and SMC64 function numbers; the kernel calls SMC64 on arm64.
      Verify: `cargo test -p vmm` covers each function and command, including
      both SMC32 and SMC64 numbering of `CPU_ON`.

- [ ] E4. `vmm/src/gic.rs` uses the in-kernel GICv3 where the host has one:
      `hv_gic_config_create`, `hv_gic_config_set_distributor_base`,
      `hv_gic_config_set_redistributor_base` and `hv_gic_create` between
      `hv_vm_create` and the first `hv_vcpu_create`, and `hv_gic_set_spi` for
      the interrupt a used-ring notification names. Apple documents these as
      macOS 15.0 and the decompiled iOS library does not carry them, so
      `hvf-sys` resolves each through `dlsym` as D2 states; a host that
      answers null for any of them takes E4a instead. The mode asks
      `hv_gic_create` at startup rather than testing an SDK version.
      Verify: the `check-hvf` test `vmm-gic-injection` on a host whose
      `hv_gic_create` answers success.

- [ ] E4a. `vmm/src/gic.rs` carries a userspace GICv3 for a host without
      `hv_gic_create`, which is every iPadOS 16.x device the HVF mode targets.
      The distributor and redistributor windows are MMIO and arrive as
      `EC_DATAABORT`; the CPU interface registers arrive as
      `EC_SYSTEMREGISTERTRAP`. The trapped set is the one Linux's
      `drivers/irqchip/irq-gic-v3.c` and `arch/arm64/include/asm/sysreg.h`
      name: `ICC_SRE_EL1` (the first register the driver writes, and the one
      whose `SRE` bit gates the rest), `ICC_IAR1_EL1`, `ICC_EOIR1_EL1`,
      `ICC_DIR_EL1`, `ICC_PMR_EL1`, `ICC_CTLR_EL1`, `ICC_BPR1_EL1`,
      `ICC_AP1R0_EL1`, `ICC_RPR_EL1`, `ICC_IGRPEN1_EL1` and `ICC_SGI1R_EL1`.
      A line is asserted with `hv_vcpu_set_pending_interrupt`. The device
      tree G1 writes says `arm,gic-v3` on this path, because the CPU
      interface is what the guest kernel programs and a GICv3 kernel reads an
      acknowledge from `ICC_IAR1_EL1`. The distributor state is one bitmap per SPI plus
      one priority byte, and the redistributor holds one pending queue per
      vCPU, so a notification the guest has not acknowledged is not lost when
      a second one arrives.
      Whether HVF traps `ICC_*` on a 16.x device is unmeasured, and
      `ID_AA64PFR0_EL1.GIC` must report the system-register interface for
      Linux to probe the driver at all. The first `check-hvf` boot on a 16.x
      device records the exit class each `ICC_*` access produces, and a boot
      that never reaches `irq-gic-v3`'s probe is the signal that the field
      reads zero. If the guest's `ID_AA64PFR0_EL1.GIC` reads zero, the mode
      emits G1's `arm,cortex-a15-gic` variant with a userspace `GICC` window,
      which needs no trapped register and no `PFR0` field; E4a's distributor
      and pending-queue code carries over unchanged. I3 enables both
      `CONFIG_ARM_GIC` and `CONFIG_ARM_GIC_V3` so one kernel boots on either
      tree, and the FDT's `/intc` compatible string picks the driver.
      Verify: `cargo test -p vmm` covers a distributor enable, an `SRE`
      write that enables the interface, an `IAR1` acknowledge of a queued
      interrupt, an `EOIR1` completion that lets the next one through, and an
      `SGI1R` addressed to one vCPU. The `check-hvf` run on the device is what
      confirms the exit arrives.

- [ ] E5. `vmm-cli` parses the guest RAM size, vCPU count, kernel path, FDT
      path and the device socket paths, and exits non-zero with a named
      message when a required argument is absent.
      Verify: `cargo test -p vmm-cli`.

- [ ] E6. `vmm/src/loader.rs` places the kernel and the tree, and sets the
      first vCPU's registers. The artifact is an `ET_DYN` aarch64 ELF
      (`kernel/common/artifacts/kernel_artifact.py:66-76` fixes that format),
      so the loader walks `PT_LOAD` and copies each segment to its physical
      address instead of assuming a flat `Image`. The program headers are not
      offsets from zero even under `CONFIG_RELOCATABLE`: the kernel links at
      a high virtual base, so the loader takes `min_paddr`, the lowest
      `p_paddr` among the `PT_LOAD` segments, and treats
      `p_paddr - min_paddr` as the segment's offset within the image. It
      chooses a guest physical base that is 2 MiB aligned, as
      `Documentation/arch/arm64/booting.rst` requires, and copies each
      segment to `base + (p_paddr - min_paddr)`. The destination region
      covers `p_memsz`, so `.bss` is mapped, and the loader zeroes from
      `p_filesz` to `p_memsz` rather than trusting the file image to carry
      it. `e_entry` names an address in the same link-time space, so the
      first `PC` is `base + (e_entry - min_paddr)`. `/chosen` carries
      `linux,initrd-start`/`-end` when an initramfs is present.
      The tree itself is placed after the last segment, on an 8-byte
      boundary, so it neither overlaps `.bss` nor lands inside the kernel's
      own reservation.
      This item consumes G1's tree: `fdt.rs` writes it and `loader.rs` places
      it.
      The first vCPU is then initialised per
      `Documentation/arch/arm64/booting.rst`: `PC` at the image entry and
      `X0` at the FDT's guest physical address; the boot protocol's `X1`–`X3`
      are zero, and `PSTATE` is `EL1h` with `DAIF` masked. Every other vCPU
      stays powered off until `PSCI_CPU_ON` (E3) starts it, and the address
      that call returns is the one the guest names.
      Verify: `cargo test -p vmm` loads a synthetic `ET_DYN` fixture whose
      `p_paddr` values start high, asserts each segment lands at the base
      plus its offset from `min_paddr`, asserts the `.bss` tail reads zero,
      asserts the base is 2 MiB aligned and the tree 8-byte aligned, and
      asserts the register values the boot protocol names; the
      `check-hvf` test `vmm-boot-protocol` boots the accepted artifact to the
      first console write.

## F. vhost-user front end and the listening transport

- [ ] F1. `vmm/src/vhost_user/frontend.rs` implements the requests a
      front-end sends, with the numbers
      `darwin/device/vhost_user/vhost_user_protocol.hpp:17-40` gives them:
      `getFeatures` (1), `setFeatures` (2), `setOwner` (3), `resetOwner` (4),
      `setMemTable` (5), `setVringNum` (8), `setVringAddr` (9),
      `setVringBase` (10), `getVringBase` (11), `setVringKick` (12),
      `setVringCall` (13), `getProtocolFeatures` (15),
      `setProtocolFeatures` (16), `getQueueNum` (17), `setVringEnable` (18),
      `getConfig` (24), `setConfig` (25) and `vringKick` (35). C's preamble
      states why this layer is first-party rather than
      `vhost::vhost_user::Frontend`: the crate does not compile on a Darwin
      target. The header is the 12-byte `VhostHeader`
      (`vhost_user_protocol.hpp:57-61`) and the payload structs beside it, and
      descriptor passing is `vmm_sys_util::sock_ctrl_msg`. Every request has a
      server-side case in
      `darwin/device/vhost_user/vhost_user_server.cpp:2571-2938`.
      Verify: `cargo test -p vmm` drives the front end against an in-process
      socketpair for every number in that list.

- [ ] F2. `vmm/src/vhost_user/mod.rs` connects a Unix socket per device and
      passes the connected descriptor to the device server. It owns the
      connect and the reconnect; the device side owns only the accepted
      connection.
      Verify: `check-hvf` test `vmm-vhost-user-connect` against a listening
      fixture.

- [ ] F3. The front end publishes guest RAM through `SET_MEM_TABLE` with the
      16 KiB alignment `protocol::sharedMemoryMapAlignment` states, so
      `VhostUserServer::translate`
      (`darwin/device/vhost_user/vhost_user_server.hpp:307`) resolves every
      guest address without the guest page tables.
      Verify: the `check-hvf` test asserts a translated address equals the
      guest address plus the mapping base.

- [ ] F4. `darwin/device/vhost_user/` gains a listening transport that accepts
      a connection and calls `VhostUserServer::runConnected`
      (`vhost_user_server.hpp:56`). The directory holds no `::accept` and no
      `listen(` today, so this is new code, not a change.
      Verify: a unit test in `tests/unit/vhost_user/CMakeLists.txt` connects a
      socketpair peer and observes the server serve one request.

## G. Device tree and virtio-mmio transport

- [ ] G1. `vmm/src/fdt.rs` generates the tree with `vm-fdt`: `/memory`, one
      `/cpus/cpu@N` per vCPU, `/intc`, `/psci`, `/chosen`, and one node per
      device. The `/intc` node follows the GIC the host selected: an
      `arm,gic-v3` node with distributor and redistributor ranges when E4 or
      E4a's GICv3 serves the guest, and an `arm,cortex-a15-gic` node with
      `GICC`/`GICD` ranges in the E4a GICv2 fallback. The node set matches
      what the kernel binds.
      Verify: `cargo test -p vmm` parses the generated tree back and asserts
      the node and property set for both interrupt-controller variants.

- [ ] G2. Each device node states a `virtio,mmio` region with its interrupt
      number and its queue size, and the GIC injection of E4, E4a or J4 uses
      the same number.
      Verify: the `check-hvf` test `vmm-fdt-matches-gic`.

- [ ] G3. The MMIO handler in E2 decodes the virtio-mmio register window
      against the tree G1 writes, so a guest store reaches the right device.
      Verify: `cargo test -p vmm` walks a register store to a device.

## H. Block and network devices

Neither device is on the vhost-user seam. A standard arm64 kernel binds
virtio-blk and virtio-net, so both are front ends inside the VMM.

- [ ] H1. `vmm/src/block.rs` serves one read-only raw image and one writable
      raw image over virtio-blk, with the flush and read-only feature bits the
      kernel asks for, and no GPT or partition parsing: the guest reads its
      own partition table.
      Verify: `cargo test -p vmm` completes a read and a write request through
      a used ring the test fills.

- [ ] H2. `vmm/src/net.rs` serves virtio-net and calls the four C entry points
      `darwin/device/network/device.cpp:19-56` exports
      (`darwin_uml_net_open`, `darwin_uml_net_irq_fd`, `darwin_uml_net_read`,
      `darwin_uml_net_write`) through `net-sys`'s safe wrappers, so the packet
      path stays in the existing provider and the VMM adds no second network
      stack. The wrappers are where the `unsafe` lives, so `vmm` keeps
      `#![forbid(unsafe_code)]`, and `vmm -> net-sys` is the only edge into
      the device layer, which is what keeps `vmm` out of a cycle with
      `vmm-ffi`.
      Verify: `cargo test -p vmm` with stubbed entry points observes a
      transmit reaching `darwin_uml_net_write` and a receive interrupt
      injected when `darwin_uml_net_read` has bytes.

- [ ] H3. The launcher starts one listening socket per device, passes each
      path to the VMM, and stops the VMM before it closes a socket. The
      device processes outlive neither the guest nor the VMM.
      Verify: a tooling test starts the launcher against a fake VMM, sends a
      stop, and asserts the sockets are closed after the VMM exits.

## I. Kernel artifact

A standard `arch/arm64` kernel is not a slice of an existing family:
`kernel/common/artifacts/kernel_artifact.py:106` admits only `mainline-6.18`
and `android-6.18`, `:129` requires `elf_role == "darwin-uml"`, and `:119`
builds the directory name from family, slice, page size and release. It also
imports the Darwin bridge (`:313-323` through
`kernel/common/abi/bridge_imports.py:174-192`), which a standard kernel does
not. This group adds a family rather than a slice.

The family carries no kernel patch. `kernel/common/patches/series.tsv` holds
144 patches: 93 with an `arch/um/` hunk, and the rest are the Darwin devices
and host-tool adaptations the UML product carries (`ALSA-virtio`,
`drm-virtio`, `media` virtio video, `virt_wifi`, `virtio_console`, UBD,
mconsole, the shared-memory aperture, and
`kbuild-make-host-ELF-tools-portable-to-Darwin.patch`), plus generic kernel
fixes it needs and a standard image does not (`ext4`, `mm/vmalloc`,
`io_uring`). A standard `arch/arm64` kernel needs none of them, so
`kernel/hvf-6.18/` holds one series directory whose `series.tsv` carries only
its `tree` row. `scripts/patch_series.py:191-238` admits that shape: a series
with no patch rows has an empty name list, and `:221-224` compares that list
against the directory's own `.patch` files, of which there are none.

Two build conditions make the zero-patch claim true rather than nominal.

- The build host is Linux. `kernel/common/patches/series.tsv` carries
  `kbuild-make-host-ELF-tools-portable-to-Darwin.patch`, which rewrites
  `scripts/Makefile.vmlinux`, `scripts/link-vmlinux.sh`,
  `scripts/mod/file2alias.c` and `tools/lib/bpf` so that Kbuild's host tools
  compile on macOS. A Linux host cross-compiling with `ARCH=arm64` never runs
  those adaptations.
- The configuration keeps `CONFIG_RELOCATABLE=y`. `arch/arm64/Makefile:15-21`
  then links the image as a shared object, which is what makes the artifact a
  `ET_DYN` aarch64 image — the format `PAYLOAD_SPECS` requires.

- [ ] I1. `kernel/hvf-6.18/` holds `README.md`, `metadata.env`,
      `config/hvf.fragment`, `patches/series/series.tsv`, and `artifacts/`.
      `metadata.env` names `UML_KERNEL_SERIES` as one entry,
      `kernel/hvf-6.18/patches/series:codex/linux-6.18-hvf`, with that same
      path in `UML_KERNEL_OWNED_SERIES`; `kernel_series.py:85-106` requires one
      non-empty series entry and requires the owned series to be the trailing
      one, and a single entry satisfies both. The file restates the full
      upstream identity (`UML_KERNEL_UPSTREAM_REPOSITORY`, `_BRANCH`,
      `_COMMIT`, `_TREE`, `_BASE_REF`, `_RELEASE_VERSION`) rather than
      inheriting it: `_inherited_identity` (`:109-125`) only reads a parent
      line for a non-owned layer, and this line has none.
      `UML_KERNEL_FINAL_TREE` equals `UML_KERNEL_UPSTREAM_TREE`, because no
      patch moves the tree.
      `series.tsv` holds the tree row and no patch row; `read_series`
      accepts that (`scripts/patch_series.py:191-238`), and
      `recorded-tree` (`:534-538`) then prints the upstream tree.

      Five files admit the family:
      `kernel-artifact-manifest.schema.json` (`:25` family enum, `:30`
      `elf_role`, and the three `oneOf` branches at `:35-54`),
      `tests/tooling/kernel/test_kernel_artifact_contract.py:21-25`
      (`SUPPORTED_IDENTITIES`), `kernel/common/artifacts/kernel_artifact.py`,
      `kernel/CMakeLists.txt`, and
      `kernel/common/artifacts/KernelArtifact.cmake`.

      In `kernel_artifact.py`, `validate_manifest` admits `hvf-6.18` with the
      `arm64` slice and a `hvf-arm64` ELF role. `verify_config` (`:212-237`)
      today takes `(path, kernel_slice)` and checks one eleven-entry table
      that names `CONFIG_UML=y`; it gains a family argument and two tables,
      one per family, chosen by it. Both call sites pass the slice today,
      `:530` from an artifact manifest and `:663` from a source build, so both
      also pass the family. The `hvf-6.18` table keeps `CONFIG_64BIT`,
      `CONFIG_ARM64`, `CONFIG_MODULES`, `CONFIG_PAGE_SHIFT`,
      `CONFIG_PAGE_SIZE_4KB`, `CONFIG_BPF`, `CONFIG_BPF_SYSCALL`,
      `CONFIG_CGROUP_BPF` and `CONFIG_DEBUG_INFO_BTF`; it adds
      `CONFIG_ARM64_4K_PAGES=y` and drops `CONFIG_UML` and
      `CONFIG_UML_X86_64_USERSPACE_ONLY`, which do not exist in a standard
      kernel. The UML table keeps every entry, including
      `CONFIG_UML_X86_64_USERSPACE_ONLY`, unchanged. The no-modules rejection
      at `:235-237` applies to both tables. `verify_elf` (`:313`) gains a
      family argument as well, because it is the function that calls
      `verify_imports` (`:317-322`); for the new family it skips that call,
      because the kernel imports no bridge symbol. Its two call sites are
      `_verify_bundle` (`:510-535`) and `publish_artifact`, and both already
      hold the family.

      `kernel/CMakeLists.txt` admits the product: `:5-8` gains `hvf-6.18` in
      the `CACHE STRING` and in `set_property(... PROPERTY STRINGS ...)`, and
      a third branch imports the accepted artifact through
      `UML_HVF_618_KERNEL_ARTIFACT_DIR` with `FAMILY hvf-6.18` and
      `SLICE arm64`, beside the two existing branches at `:14-43`. Its
      `:44-46` error message names the new value too.

      `verify_elf_geometry` gains a family argument and, for `hvf-6.18`,
      accepts one load segment that is both writable and executable. The
      standard image cannot satisfy `:301` without a kernel change:
      `arch/arm64/kernel/vmlinux.lds.S:215` places `.rodata.text`
      (`TRAMP_TEXT`, `IDMAP_TEXT`, `KEXEC_TEXT`) with `AX` flags after
      `RO_DATA`, so the linker merges `.rodata`, `.got` and that code into one
      segment, and `:298-302` reports it. The merge needs both sides: the
      image's `.rodata` carries `SHF_WRITE`, and `.rodata.text` carries
      `SHF_EXECINSTR`. The checks that stay are the ones a standard image
      satisfies: at least two load segments, one executable, one writable,
      4 KiB alignment, congruent offsets, and a non-executable GNU stack.
      Verify: `ctest --test-dir .build/presets/macos-tooling -R
      '^kernel-artifact-contract$' --output-on-failure`.

- [ ] I2. `kernel/hvf-6.18/build/build-kernel.sh` builds with `ARCH=arm64`,
      `CROSS_COMPILE` from `kernel/hvf-6.18/config/cross.env`, and no
      `SUBARCH`/`UML_HOST_OS`; it composes
      `kernel/hvf-6.18/config/hvf.fragment` instead of
      `kernel/common/config/darwin-uml.fragment`, and writes its output
      outside the source tree. `kernel/mainline-6.18/build/build-kernel.sh:263`
      hard-codes `ARCH=um SUBARCH=arm64 UML_HOST_OS=Darwin`, so this is a
      second entry point. It refuses to run when `uname -s` is not `Linux`,
      because the archived host-tool patch is what a Darwin host would need.
      Its `vmlinux` passes `kernel/common/artifacts/verify-kernel-artifact.py`
      for the new family.
      Verify: the script's `--help`, and a compose whose output names no
      `CONFIG_UML` symbol.

- [ ] I3. `hvf.fragment` enables `CONFIG_VIRTIO_MMIO`, `CONFIG_VIRTIO_BLK`,
      `CONFIG_VIRTIO_NET`, `CONFIG_VIRTIO_CONSOLE`, `CONFIG_ARM_PSCI_FW`,
      `CONFIG_ARM_GIC`, `CONFIG_ARM_GIC_V3`, `CONFIG_ARM64_4K_PAGES` and
      `CONFIG_DEBUG_INFO_BTF`, and disables `CONFIG_EFI` and
      `CONFIG_MODULES`. Both interrupt controllers are built because E4a
      falls back to GICv2 when `ID_AA64PFR0_EL1.GIC` reads zero, and one
      kernel then boots on either device tree. `CONFIG_DEBUG_INFO_BTF` is
      what
      `verify_runtime_image` (`:354-375`) reads `.BTF` for, and it makes the
      kernel build depend on `pahole`, which
      `dependencies/build-kernel-host-tools.sh` already publishes. No file
      under `kernel/` names `virtio_mmio` today, so the fragment is where the
      transport first appears. Beside it,
      `config/hvf-required-builtins.txt` and
      `config/hvf-forbidden-options.txt` hold the two symbol lists
      `verify-config-policy.py` requires (`--config`, `--required`,
      `--forbidden`, all three mandatory).
      Verify: `python3 kernel/common/artifacts/verify-config-policy.py
      --config <composed> --required kernel/hvf-6.18/config/hvf-required-builtins.txt
      --forbidden kernel/hvf-6.18/config/hvf-forbidden-options.txt`.

- [ ] I4. `kernel/hvf-6.18/artifacts/accepted-4k.env` records the family,
      `arm64` slice, release and tree, in the shape
      `kernel/mainline-6.18/artifacts/accepted-4k.env` uses. The file appears
      only with an accepted build. Embedding this kernel in an app archive is
      a separate change: `scripts/check-embedded-artifacts.py:160-191` and the
      framework packaging name one framework per existing kernel, and this
      plan consumes the artifact through `kernel/CMakeLists.txt` for the VMM
      binary only.
      Verify: `ctest --test-dir .build/presets/macos-tooling -R
      '^kernel-artifact-contract$' --output-on-failure`, then a configure
      with `-DUML_KERNEL_PRODUCT=hvf-6.18` resolves
      `UML_HVF_618_KERNEL_ARTIFACT_DIR`.

- [ ] I5. The VMM's dependencies enter the tree two ways, one per source kind.

      **Crates.** `dependencies/vmm/archives.tsv` lists one `name`/`url`/`sha256`
      row per `.crate` that `darwin/vmm/Cargo.lock` resolves, the way
      `dependencies/kernel-host-tools/archives.tsv` and
      `dependencies/llvm/archives.tsv` do. `dependencies/prepare.sh
      --archive-manifest` already validates and caches exactly that shape
      (`:147-210`). The SHA-256 of a `.crate` is the `checksum` field
      `Cargo.lock` records for it, so the manifest and the lock verify each
      other.
      `dependencies/build-vmm-vendor.sh` unpacks each cached `.crate` into
      `darwin/vmm/vendor/<name>-<version>/` and writes the
      `.cargo-checksum.json` cargo requires, whose `package` field is that
      same SHA-256. `darwin/vmm/.cargo/config.toml` replaces the `crates-io`
      registry with `vendor/`.

      **The iOS hypervisor library.** D2 already states the
      `dependencies/manifest.tsv` row for `utmapp/Hypervisor` and the
      `--product hvf-vmm` value; this item adds both, and adds the crates'
      archive list to this directory. D2 links that checkout.

      `dependencies/README.md` gains the crates' description and the library's
      row. Verify: `dependencies/build-vmm-vendor.sh --verify` against a
      populated cache, then `cargo metadata --manifest-path
      darwin/vmm/Cargo.toml --locked --offline` exits 0 with `CARGO_HOME`
      empty, and `dependencies/prepare.sh --product hvf-vmm --root
      external/sources --validate-manifest-only` accepts the library row.

- [ ] I6. `tests/tooling/cmake/check_license_headers.py` gains a
      `CARRIED_DIRECTORIES` tuple beside `EXCLUDED_ROOT_DIRECTORIES`
      (`:35`), matched against the file's relative path in `walked_files`,
      and names `darwin/vmm/vendor/` with the reason that the directory is
      cargo's faithful copy of the crates it names. `.rs` and `.toml` join
      `SOURCE_SUFFIXES` (`:41`) in the same change, so every first-party Rust
      source carries an SPDX header and the carried copies do not need one.
      The existing root-level exemption cannot serve: `:171-173` applies
      `EXCLUDED_ROOT_DIRECTORIES` only when the walked directory is the
      source root.
      Verify: `ctest --test-dir .build/presets/macos-unit -R
      '^repository-license-headers$' --output-on-failure`.

## J. Run-loop cost

The device layer already has the fast path these items use. Each item
removes one round trip or one redundant hypervisor call from the path between
a guest request and the device that serves it, and none of them changes a
protocol.

- [ ] J1. `vmm/src/vhost_user/frontend.rs` passes a notification descriptor
      it created for each queue in `SET_VRING_KICK` and `SET_VRING_CALL`
      instead of the no-descriptor form. The descriptor is a `socketpair`
      pair, not `eventfd`: Darwin has no `eventfd(2)`, and a socketpair is
      what `VhostUserServer` can read and write the same way.
      `VhostUserServer::configureKick`
      (`darwin/device/vhost_user/vhost_user_server.cpp:864-889`) stores that
      descriptor, `:3034` puts it in the poll set, and `:891-920` drains it
      by looping `read` until `EAGAIN`, so a burst on a socketpair coalesces
      into one `processQueue` instead of one per datagram. Without the
      descriptor the server sets `queue.polling` and `mainPollTimeout`
      (`:1107-1115`) returns 1 ms, so the VMM pays a round trip per kick and
      the device wakes a thousand times a second while idle.
      `SET_VRING_CALL` is the same choice for the used-ring notification: a
      descriptor at `:2844-2869` makes `signalQueue` (`:1006-1055`) write
      eight bytes, and the no-descriptor form sets `callPolling` and returns
      without notifying. The counterpart read on the VMM side stays
      non-blocking and drains in the same loop shape, so a write that a full
      socket buffer defers does not stall the run loop.
      Verify: the `check-hvf` test `vmm-vhost-user-kick` asserts the server's
      queue reports `polling == false` and `callPolling == false` after a
      handshake, and that one guest kick reaches `processQueue` without the
      poll timeout expiring.

- [ ] J2. `vmm/src/machine.rs` maps guest RAM in one `hv_vm_map` call per
      contiguous range rather than one per page. The alignment is the
      `sharedMemoryMapAlignment` of 16 KiB
      (`darwin/device/vhost_user/vhost_user_protocol.hpp:114`), so a 2 GiB
      guest is 131072 mappings if each call covers one page and a handful if
      each covers a range. The mapping a `SET_MEM_TABLE` region describes is
      the same range, so one call per region keeps the two identical.
      Verify: the `check-hvf` test `vmm-machine-create` counts the `hv_vm_map`
      calls and asserts one per published region.

- [ ] J3. `vmm/src/exit.rs` reads only the registers an exit class needs.
      `hv_vcpu_run` returns once per exit, and a data abort needs `ESR_EL2`
      and `FAR_EL2` while an `HVC` needs `X0` to `X3`, so a loop that fetches
      the whole register file per exit spends most of its hypervisor calls on
      values it discards. The write-back is the same: only a register the
      handler changed is stored.
      Verify: `cargo test -p vmm` asserts the read and write set of each exit
      class, and the `check-hvf` run does not regress the boot time the run
      log records.

- [ ] J4. `vmm/src/gic.rs` asserts a pending line once per run, not once per
      notification. A used-ring notification that arrives while the vCPU is
      not running is recorded in the redistributor's pending set, and the
      single `hv_vcpu_set_pending_interrupt` before the next `hv_vcpu_run`
      covers every queue that notified in the interval. The userspace GIC of
      E4a asserts the line with `hv_vcpu_set_pending_interrupt`; the
      in-kernel GIC of E4 asserts it with `hv_gic_set_spi`, and both paths
      queue a notification that arrives while the vCPU is stopped.
      Verify: `cargo test -p vmm` asserts two notifications queued between two
      runs produce one assertion and two `IAR1` acknowledgements.

- [ ] J5. `vmm/src/vtimer.rs` turns a virtual-timer expiry into one GIC line
      without a wasted hypervisor call. Because E4a's GIC is in userspace, the
      run loop sets the timer mask so an expiry arrives as
      `HV_EXIT_REASON_VTIMER_ACTIVATED` and asserts the line itself; it clears
      the mask only once `CNTV_CTL_EL0` no longer has both `ENABLE` and
      `ISTATUS` set, so a timer that is still asserting does not cost a clear
      and a set per run. QEMU's `hvf_sync_vtimer`
      (`target/arm/hvf/hvf.c:2323-2349`) is the same sequence, and
      `hv_vcpu_set_vtimer_mask` exists in the decompiled library
      (`hv.c:604`).
      Verify: `cargo test -p vmm` asserts a masked timer produces one exit
      and one line assertion, and that a second run with the timer still
      asserting adds no `hv_vcpu_set_vtimer_mask` call.

## Blocked on conditions outside the tree

Three prerequisites cannot be satisfied by any change here. Each one gates the
items named beside it.

- `com.apple.private.hypervisor` is a private entitlement. Neither
  `Andarium/Config/Andarium.entitlements` nor
  `Kernarium/Kernarium/Kernarium.entitlements` carries it, and a device
  without it answers `HV_DENIED`. It gates every `check-hvf` run and A6's iOS
  slices; D1 and D3 still compile and test without it.
- `cmake/toolchains/Apple.cmake` refuses every deployment target but 26.0 on
  iOS and 27.0 on macOS, and `IPHONEOS_DEPLOYMENT_TARGET` is that value. A
  build that runs on iPadOS 16.3.1 needs a floor this repository does not
  configure. It gates the iOS slices of A6.
- The Rust Apple targets are not installed on a Linux host, and the Apple SDK
  is absent there, so the Apple-host items and every `check-hvf` test run only
  on Apple silicon.
