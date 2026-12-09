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
- `E1` before `E6`, `E6` before `E8`, and `E6` before every other `check-hvf`
  boot, in groups `E`, `F`, `G` and `J`. `G1` writes the tree `E6` places and
  `E2` provides the MMIO path its first console write takes, so both precede
  `E6`.
- `E4` needs a host that answers `hv_gic_create`; `E4a` covers every other
  host, so one of the two lands for each supported device and `G2` follows
  whichever the host selects.
- `J1` and `F1` are the same file and land together, and `F1` lands with `G4`:
  the front end keeps only the queue feature bits the server offers, so a bit
  the server does not advertise is one the guest never receives. `J3` and
  `E2` are the same file and land together, as do `E2a` and `J5` in
  `vtimer.rs`, `E4b` and `J4` in `gic.rs`, and `J6` with `E2` and `J3` in
  `exit.rs`. `E2a` follows `E2` and needs `D1`'s `hv_vcpu_get_sys_reg` and
  `hv_vcpu_get_vtimer_offset`; `E4b` follows `E4a`; `E7` follows `E1`; `J6`
  follows `J5` and `J4`.
- `K1` before `K4`, `K4` before `K3`, and `K1` before `K2`. `K4` produces the
  network prefix `K3`'s preset verifies at configure: `kernarium-ios-16`
  turns `UML_BUILD_NETWORK_PROVIDER` on, and
  `CMakeLists.txt:255-257` includes
  `dependencies/cmake/IosNetworkDependencies.cmake` for it, whose
  `:20-29` stops the configure when a prefix archive is missing and whose
  `:76` target `Kernarium/Runtime/CMakeLists.txt:177` makes the framework
  depend on. `K3` creates the `kernarium-ios-16` preset and `K4` gives it the
  prefix it points at, which is why the prefix lands first. `K2` is signing
  and does not block `K3`, so the two may land in either order. `K1` also
  comes before `A6`'s iOS slices, because the platform value it adds is what
  builds them. `K1` keeps the three existing platform values and their
  floors, so it changes no current product.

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
      `hv_vcpu_run`, `hv_vcpu_set_reg`, `hv_vcpu_get_reg`,
      `hv_vcpu_get_sys_reg`, `hv_vcpu_set_sys_reg`, `hv_vcpus_exit`,
      `hv_vcpu_set_pending_interrupt`, `hv_vcpu_set_vtimer_mask`,
      `hv_vcpu_get_vtimer_offset`, `hv_vm_get_max_vcpu_count`, the
      `hv_vcpu_exit_t` record and the `hv_return_t` code set.
      `hv_vcpu_run` answers only a status, so the exit reason and its
      syndrome and fault addresses are read from the `hv_vcpu_exit_t*` that
      `hv_vcpu_create` writes through its second argument (`hv.c:216`,
      `:322-356`). The record carries `reason`, `exception.syndrome`,
      `exception.virtual_address` and `exception.physical_address`; the
      library fills the first from `ESR_EL2`, the second from `FAR_EL2` and
      the third from `HPFAR_EL2` (`hv.c:882-885`). E2's dispatch reads all
      three: a stage-2 data abort carries the guest virtual address in
      `FAR_EL2` and the faulting IPA in `HPFAR_EL2`, so MMIO decoding uses
      `physical_address` and `virtual_address` is diagnostic only.
      `hv_vcpu_get_sys_reg` is what E2a reads `CNTV_CVAL_EL0` and
      `CNTV_CTL_EL0` with, and `hv_vcpu_get_vtimer_offset` is how it maps
      `mach_absolute_time` onto the guest counter.
      The iOS library carries every call the plan adds beyond the base
      set: `hv_vcpu_set_vtimer_mask` is `hv.c:604`,
      `hv_vcpu_set_pending_interrupt` is `hv.c:626`, and
      `hv_vcpu_get_vtimer_offset` is `hv.c:611`, which reads
      `controls.virtual_timer_offset`, the host's `CNTVOFF_EL2`. All three
      are exported next to the calls macOS also has, so none needs `dlsym`. Its
      `hv_interrupt_type_t` is the macOS enum: `HV_INTERRUPT_TYPE_IRQ` sets
      `HCR_EL2.VI` and `HV_INTERRUPT_TYPE_FIQ` sets `HCR_EL2.VF`, so a guest
      at EL1 sees the line as an IRQ or an FIQ and the GIC's own line model
      stays the only source of what is pending.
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
      The exit record `hv_vcpu_create` writes into carries
      `HV_EXIT_REASON_CANCELED`, `HV_EXIT_REASON_VTIMER_ACTIVATED`,
      `HV_EXIT_REASON_EXCEPTION` and `HV_EXIT_REASON_UNKNOWN`
      (`hv.c:325`, `:339`, `:882`, `:343`).
      Verify: `cargo test -p hvf-sys` covers the mapping without a hypervisor.

## E. Virtual machine core

- [ ] E1. `vmm/src/machine.rs` creates one VM, maps guest RAM with
      `hv_vm_map` at the host page size `hv_vm_map` requires, which
      `darwin/device/vhost_user/vhost_user_protocol.hpp:114` also records as
      `sharedMemoryMapAlignment`, creates one vCPU per configured count, and
      destroys both on drop.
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

- [ ] E2a. `vmm/src/vtimer.rs` decides how long a WFI parks and what wakes it
      before E2's handler does. The handler reads `CNTV_CVAL_EL0` and
      `CNTV_CTL_EL0` through `hv_vcpu_get_sys_reg`. The guest counter is not
      a system register HVF exposes: `hv_sys_reg_t` stops at
      `CNTV_CVAL_EL0`, so the handler derives it as
      `mach_absolute_time()` minus `hv_vcpu_get_vtimer_offset` (`hv.c:611`),
      the host's view of `CNTVOFF_EL2`: the architecture defines
      `CNTVCT_EL0` as `CNTPCT_EL0 - CNTVOFF_EL2`, so the offset is
      subtracted. The deadline comparison stays in counter ticks and needs
      no frequency; only the park timeout is converted to nanoseconds,
      through the timebase of `mach_timebase_info`. `hvf-sys` wraps
      `mach_absolute_time`, `mach_timebase_info` and
      `pthread_cond_timedwait_relative_np` in safe functions beside E7's
      thread attributes, so `vmm` names none of the three directly.
      The park is one `pthread_cond_timedwait_relative_np` on a per-vCPU
      condition, not `mach_wait_until`: an absolute sleep cannot be cut
      short, and E2 requires the park to end when a device notification
      arrives or the run loop is asked to stop. The relative form matters
      because Darwin has no `pthread_condattr_setclock`, and the absolute
      `pthread_cond_timedwait` takes `CLOCK_REALTIME`, which would either
      return at once or sleep to a wall-clock instant a time change moves;
      the relative call is measured on the monotonic clock instead.
      The notification thread signals that condition after it records a
      pending line, and the stop path broadcasts it; the wait re-checks both
      conditions and the pending set on every wake, so a signal that arrives
      between the check and the wait costs one wake and no lost interrupt.
      The timeout argument is the remaining counter interval in
      nanoseconds; no absolute instant is involved.
      A deadline closer than the cost of one park-and-wake round trip spins
      on a bounded loop instead, and that cost is what the `check-hvf` run
      measures on the host that runs it rather than a constant the tree
      guesses; the spin repeats the counter read and re-enters the park only
      when the deadline is still ahead. A timer whose `CNTV_CTL_EL0.ENABLE` is
      clear has no deadline, so the wait uses one second and re-checks the
      registers when it returns; a guest that also leaves `IMASK` set is
      parked until a notification or a stop, which is what the WFI semantics
      ask for. The same comparison decides the WFE path E2 describes.
      Verify: `cargo test -p vmm` asserts that a deadline inside the measured
      cost takes the spin branch and one outside it takes the park branch,
      with `hv_vcpu_get_sys_reg`, `hv_vcpu_get_vtimer_offset`,
      `mach_absolute_time` and `mach_timebase_info` stubbed, that a signal
      on the condition ends a park whose deadline is a minute away, and that
      a clear `ENABLE` uses the one-second bound; the `check-hvf` test
      `vmm-wfi-threshold` arms a timer whose period the test sets below the
      measured cost and asserts the thread makes no park round trip, then
      arms one above it and asserts a park.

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
      acknowledge from `ICC_IAR1_EL1`. The distributor state is the global
      configuration registers, one enable bit and one pending bit per
      interrupt, one priority byte per interrupt, one configuration word per
      interrupt, and one `GICD_IROUTER` entry per SPI naming the vCPU that
      receives it. A reset `GICD_IROUTER` reads zero, which names affinity
      `0.0.0.0` and is a valid route to the vCPU whose `MPIDR` affinity is
      zero, not an unrouted line: the model therefore delivers an SPI to
      vCPU 0 until the guest writes another affinity, and drops it only
      when the written affinity matches no implemented vCPU; an entry with
      the `IRM` bit set delivers to the lowest-numbered implemented vCPU.
      `G2`'s device nodes route their SPIs to the vCPU the guest runs its
      queues on. The redistributor holds one pending bitmap and one
      priority byte per vCPU, and the device thread that asserts a line
      writes only the target vCPU's bitmap with an atomic fetch-or, while
      that vCPU's
      thread reads it and, when the guest acknowledges the line, moves that
      bit from pending to active; the two never take a shared lock and an IPI
      burst to one vCPU stays on one cache line.
      A notification the guest has not acknowledged is not lost when a second
      one arrives, because the pending bit is set, not counted.
      Whether HVF traps `ICC_*` on a 16.x device is unmeasured, and
      `ID_AA64PFR0_EL1.GIC` must report the system-register interface for
      Linux to probe the driver at all. A device measurement outside
      `check-hvf` settles both: `cargo test --no-run --target
      aarch64-apple-ios` over the workspace A6 already builds for that
      target produces a test binary, and deploying it to the device once
      records the exit class each `ICC_*` access produces; a boot that never
      reaches `irq-gic-v3`'s probe is the signal that the field reads zero.
      If the guest's `ID_AA64PFR0_EL1.GIC` reads zero, the mode emits G1's
      `arm,cortex-a15-gic` variant with a userspace `GICC` window, which
      needs no trapped register and no `PFR0` field; E4a's distributor and
      pending-queue code carries over unchanged. I3 enables both
      `CONFIG_ARM_GIC` and `CONFIG_ARM_GIC_V3` so one kernel boots on either
      tree, and the FDT's `/intc` compatible string picks the driver.
      Verify: `cargo test -p vmm` covers a distributor enable, an `SRE`
      write that enables the interface, an `IAR1` acknowledge of a queued
      interrupt, an `EOIR1` completion that lets the next one through, an
      `SGI1R` addressed to one vCPU, and an `IROUTER` write that makes a
      subsequent SPI assert only the named vCPU's bitmap while the reset
      value leaves it on vCPU 0. The iOS build of the same test records the
      `ICC_*` exit classes on the device, in the run described above.

- [ ] E4b. `vmm/src/gic.rs` keeps `ICC_CTLR_EL1.EOImode` (bit 1) clear: the
      model ignores a write that sets it and always reads back zero. The
      guest boots at EL1, so `is_hyp_mode_available()` is false and
      `gic_init_bases` disables `supports_deactivate_key`
      (`irq-gic-v3.c:2068`); the CPU-interface initialisation that follows
      writes `ICC_CTLR_EL1_EOImode_drop_dir`, whose value is zero
      (`:1242`), and `gic_irq_domain_map` keeps the `gic_eoi_irq`
      completion, which writes `ICC_EOIR1_EL1` alone (`:1599-1603`). One
      write there drops the priority and deactivates the line, so
      `ICC_DIR_EL1` stays in E4a's trap set as a handler that answers
      success and changes nothing, and the interrupt path never issues it.
      Verify: `cargo test -p vmm` asserts a write of `EOImode` reads back
      clear, and that a completion made of one `EOIR1` write lets the next
      queued interrupt through without an `ICC_DIR_EL1` access.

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
      `image_size` is the image's own span, `max(p_paddr + p_memsz) -
      min_paddr`, rounded up to 2 MiB. The `Image` header field of that name
      measures the same span for a flat image, and this is its equivalent for
      an ELF payload.
      The tree itself is placed at
      `max(end of the last segment, base + image_size)`, then rounded up to
      an 8-byte boundary, so it neither overlaps `.bss` nor lands inside the
      kernel's own reservation. `booting.rst` adds two constraints the
      placement respects: the tree is smaller than 2 MiB and never inside a
      2 MiB region that needs attributes other than the cacheable mapping the
      kernel gives it, which is why it is placed outside the kernel's own
      image region rather than in the first free gap after it; and at least
      `image_size` bytes from the image start stay free for the kernel, so
      the next reservation begins past that point.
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
      asserts the base is 2 MiB aligned and the tree 8-byte aligned, asserts
      the tree lies outside every 2 MiB region the image covers and that
      `image_size` bytes past the image start stay free, and
      asserts the register values the boot protocol names; the
      `check-hvf` test `vmm-boot-protocol` boots the accepted artifact to the
      first console write.
      The loader's arithmetic is only equivalent to a virtual-address walk
      while `p_paddr` equals `p_vaddr`. `kernel_artifact.py` reads
      `p_offset` and `p_vaddr` at `:289`, `p_filesz`, `p_memsz` and `p_align`
      at `:290-292`, and checks alignment congruence between the two at
      `:305`; `p_paddr` sits at the program header's offset `+24` and is
      never read. The family argument `verify_elf_geometry` gains in I1 makes
      it read `p_paddr` too, and reject an `hvf-6.18` segment whose two
      addresses disagree; every other family keeps the check it has today.
      The same item's `check-tooling` run covers that rejection on a fixture
      whose `p_paddr` differs from `p_vaddr`, and the accepted artifact
      passes it.

- [ ] E7. `vmm/src/machine.rs` creates each vCPU thread with
      `pthread_attr_set_qos_class_np(&attributes, QOS_CLASS_USER_INTERACTIVE,
      0)` and the name `uml-vcpu-<n>-carrier`, the prefix
      `darwin/runtime/vcpu_carrier_name.hpp:15` and
      `Kernarium/Runtime/KernariumVcpuQos.hpp:19` both key on.
      `darwin/runtime/stall_watch.cpp:849-851` is the existing call site of
      that attribute. Its declarations and the safe wrappers over
      `pthread_attr_set_qos_class_np` and `pthread_setname_np` live in
      `hvf-sys`, beside the other C entry points, so `vmm` calls a safe
      function. The interactive class raises the thread's scheduling
      priority, which in practice keeps it on the performance cores while a
      Pencil or a display is driving an interrupt, and that is what the run
      loop's tail latency is measured against. The class is not a core pin:
      the kernel may still schedule the thread elsewhere. The thread sets
      no scheduling policy and no priority; the class is the only scheduling
      input the mode uses.
      Verify: `cargo test -p vmm` asserts the attributes a helper builds carry
      both the name and the class; the `check-hvf` test `vmm-vcpu-qos` reads
      `pthread_get_qos_class_np` back on a running vCPU thread and asserts
      `QOS_CLASS_USER_INTERACTIVE`.

- [ ] E8. `vmm/src/machine.rs` allocates guest RAM once and zeroes only what
      the loader must. `hv_vm_map` establishes the stage-2 mapping over one
      host allocation, and the loader zeroes the range a segment's file image
      does not cover (E6) and nothing else, so boot never writes a zero across
      the whole region and the pages the kernel never touches stay
      unwritten. The guest's own size is the ceiling the budget starts from,
      and `vmm-footprint` measures the real charge rather than assuming it;
      that is why MISSION sizes a hypervisor guest by its resident budget.
      The allocation is one VM object for the whole
      region, because XNU never treats an object it created for a single
      wired chunk as reusable: `darwin/memory/shared_backing.cpp:346-359`
      creates that one object with a `vm_remap` alias and releases the alias
      once the object exists, and this mode does the same. The alias is a
      temporary: it is released before the mapping is handed on, so no
      pointer derived from it reaches `vm-memory` and the region is still
      built by `MmapRegionBuilder::new` over the anonymous mapping, as C
      requires. `hvf-sys` exposes the create-then-release step as one safe
      function, because `vm_remap` and `vm_deallocate` take mach ports and
      raw addresses.
      `virtio-balloon` and `madvise` are not part of this mode: giving a page
      back needs the guest to name it first, and the guest names pages
      through a balloon queue. The route a later change extends is recorded
      here rather than implemented: a balloon queue, and
      `madvise(MADV_FREE_REUSABLE)` over the 16 KiB host pages a reported
      range covers.
      Verify: `cargo test -p vmm` asserts the loader's zeroing set is the
      `.bss` range and no wider; the `check-hvf` test `vmm-footprint` boots
      to the first console write, records the process footprint against the
      guest size, and asserts it stays within that size plus a fixed overhead
      the test states, so the budget's ceiling is a measured number rather
      than an estimate. J2's `vmm-machine-create` covers the mapping count.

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
      `GET_FEATURES` answers `transportFeatures | device_->features()`
      (`vhost_user_server.cpp:134-136`, `:2526`). Bit 30 of that answer is
      `protocol::vhostFeatureProtocol` (`vhost_user_protocol.hpp:48`; upstream
      names it `VHOST_USER_F_PROTOCOL_FEATURES`), a vhost-user protocol bit
      rather than a virtio one, so the front end clears it and offers the
      guest every remaining bit: `virtioFeatureVersion1` (bit 32) today, and
      the two queue bits G4 adds.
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

- [ ] G4. The device server negotiates two queue features: `EVENT_IDX` cuts
      the notifications a queue sends, and `INDIRECT_DESC` cuts the ring
      entries a request occupies.
      `darwin/device/vhost_user/vhost_user_protocol.hpp` gains
      `virtioFeatureEventIdx = 1ULL << 29U` and
      `virtioFeatureIndirectDesc = 1ULL << 28U`. Both are virtio device
      features, so each device's `features()`
      (`vhost_user_device.hpp:90`) returns them, and `GET_FEATURES`
      (`vhost_user_server.cpp:2526`) picks them up through
      `device_->features()`; `transportFeatures` (`:134-136`) keeps naming
      only the vhost-user protocol bit and `VIRTIO_F_VERSION_1`. The
      `GET_PROTOCOL_FEATURES` reply (`:2596-2600`) reads
      `offeredProtocolFeatures`, so the two tables stay separate.
      `VIRTIO_F_EVENT_IDX` keeps the ring header at the 4 bytes of
      `splitRingHeaderSize` (`vhost_user_protocol.hpp:142`) and appends one
      `u16` past each ring array: `used_event` after the available ring's
      `ring[]`, and `avail_event` after the used ring's `ring[]`, which is
      the direction the specification gives them (driver reads `avail_event`,
      device reads `used_event`). `notifyQueue` (`:1411-1434`) reads
      `used_event` from that tail and signals only when the used index it
      just published passes the event by `vring_need_event`'s half-range
      comparison; the available ring's flag word at offset 0 keeps its
      `availableSuppressInterrupt` meaning and is no longer the whole
      decision. `suppressKicks` (`:2450-2472`) writes `avail_event` in the
      used ring's tail: the last available index while kicks are suppressed,
      and the current available index to re-enable them, leaving the used
      ring's own flag word alone. Both ring translations grow by that one
      `u16`.
      `VIRTIO_F_INDIRECT_DESC` replaces the throw at `:981-982` with a read of
      the descriptor table the indirect descriptor names, bounded by the
      table's own length field and translated like any other descriptor.
      Verify: `cargo test -p vmm` and the tests under `tests/unit/vhost_user/`
      assert that a negotiated `EVENT_IDX` queue sends no notification whose
      `used_event` it has not passed, that a suppressed queue records the
      index in `avail_event` and a ring kick test reads it back, and that a
      descriptor table behind an indirect descriptor is walked to the same
      buffers a direct chain names.

## H. Block and network devices

Neither device is on the vhost-user seam. A standard arm64 kernel binds
virtio-blk and virtio-net, so both are front ends inside the VMM.

- [ ] H1. `vmm/src/block.rs` serves one read-only raw image and one writable
      raw image over virtio-blk, with the flush and read-only feature bits the
      kernel asks for, and no GPT or partition parsing: the guest reads its
      own partition table.
      A request's I/O and its `fsync` run on a worker thread the queue owns,
      and the vCPU thread returns from the exit that queued the request
      without waiting for either, because a flush that blocks the run loop
      stops every other device for its duration. Buffers move through
      `vm-memory`'s `VolatileSlice`, `ReadVolatile` and `WriteVolatile`, which
      is what keeps a block request from copying through an intermediate
      vector; `vmm` still holds no `unsafe`, because those traits carry the
      unchecked access inside `vm-memory`.
      The images are opened through the VMM's own file wrapper, which issues
      `fcntl(fd, F_NOCACHE, 1)` on open:
      `darwin/memory/guest_ram_image.cpp:395-396` does the same for its image
      when `bypass_cache` is set, but it calls `fcntl` directly and records
      nothing, so the Rust side needs its own seam rather than one to copy.
      `fcntl` takes a raw descriptor, so `hvf-sys` owns the call, beside
      E2a's timebase wrappers and E7's thread attributes, and `vmm`'s file
      wrapper asks it to set the flag.
      The option exists because the host VFS
      otherwise holds a second copy of the blocks the guest page cache holds;
      on a device whose whole memory budget is the application's, that copy
      is what Jetsam counts against the process.
      `F_NOCACHE` is a vnode flag, so `fcntl(fd, F_GETFL)` does not read it
      back; the wrapper records every `fcntl` it issues so the test can
      assert the call.
      Verify: `cargo test -p vmm` completes a read and a write request through
      a used ring the test fills, asserts both through `ReadVolatile` and
      `WriteVolatile` accessors, and asserts the recorded call set on each
      descriptor begins with `F_NOCACHE` with value 1; the `check-hvf` test
      `vmm-block-async` asserts the vCPU thread leaves the exit before the
      worker's `fsync` returns.

- [ ] H2. `vmm/src/net.rs` serves virtio-net and calls the four C entry points
      `darwin/device/network/device.cpp:19-56` exports
      (`darwin_uml_net_open`, `darwin_uml_net_irq_fd`, `darwin_uml_net_read`,
      `darwin_uml_net_write`) through `net-sys`'s safe wrappers, so the packet
      path stays in the existing provider and the VMM adds no second network
      stack. The wrappers are where the `unsafe` lives, so `vmm` keeps
      `#![forbid(unsafe_code)]`, and `vmm -> net-sys` is the only edge into
      the device layer, which is what keeps `vmm` out of a cycle with
      `vmm-ffi`.
      One readiness of `darwin_uml_net_irq_fd` drains the provider: the loop
      calls `darwin_uml_net_read` until it answers zero, fills every
      available descriptor the guest posted, and injects one interrupt for
      the whole batch. `SlirpProvider::read`
      (`darwin/device/network/slirp/frame_queue.cpp:249-276`) answers zero
      for an empty ring and `-EMSGSIZE` for a frame longer than the buffer,
      and never `-EAGAIN`; a `-EMSGSIZE` ends the drain with the error
      reported rather than retried, because the next read would return the
      same frame. The kernel side already has this shape in
      `darwin_net_poll`
      (`kernel/common/patches/um-receive-Darwin-user-network-frames-with-NAPI.patch`),
      which stops on `length <= 0`, so the host copies a loop the kernel
      already runs.
      The transmit side recycles completions in a batch as well, in the
      shape `VhostUserServer` already uses: each completion appends its
      used-ring entry the way `completeRequest` does
      (`vhost_user_server.cpp:1397-1409`), and one notification per batch
      follows the `notifyQueue`-once-per-`processQueue` pattern
      (`:2446-2453`), so a batch of transmits costs one guest notification
      rather than one each. `net.rs` repeats that shape on its own exit
      path; it does not run inside the C++ server.
      Verify: `cargo test -p vmm` with stubbed entry points observes a
      transmit reaching `darwin_uml_net_write`, observes a receive interrupt
      injected once for several packets drained in one readiness, and
      observes the used ring published once for a batch of transmits.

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
      --config <composed>
      --required kernel/hvf-6.18/config/hvf-required-builtins.txt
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

      **Crates.** `dependencies/vmm/archives.tsv` lists one
      `name`/`url`/`sha256`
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
      row.
      Verify: `dependencies/build-vmm-vendor.sh --verify` against a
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
      without notifying. Both descriptors are `O_NONBLOCK` on the VMM side,
      and a write that answers `EAGAIN` is dropped rather than retried: the
      reader drains the socket to `EAGAIN` and rescans the ring, so a
      coalesced kick is already honoured once the ring has the request.
      The VMM watches every call descriptor, `darwin_uml_net_irq_fd` and
      the stop pipe in one `kqueue`, and one OS thread blocks in
      `kevent` on it. `hvf-sys` owns the `kqueue`, `kevent` and
      `close` declarations behind safe wrappers, as it does for E2a's
      timebase calls and E7's thread attributes, so `vmm` spells none of
      the raw descriptors and none of the `kevent` struct; the thread is a
      `std::thread`, not a kernel thread. That thread is the only place a
      device notification becomes visible: it drains each ready
      descriptor, sets the target vCPU's pending bit with an atomic
      fetch-or, and then wakes that vCPU according to J6's state, calling
      `hv_vcpus_exit` while the target is `InGuest` and signalling its
      E2a condition while it is `Parked`. A kick descriptor is not in this
      set: the VMM writes kicks and reads calls, so a kick is watched by
      the server, not by the VMM. One thread serves every queue, so no
      queue gets a blocking thread of its own, and that thread never calls
      `hv_vcpu_set_pending_interrupt`: the interrupt is injected by the
      owning vCPU thread before its next `hv_vcpu_run` (J4), which is the
      thread the call must run on. Without this thread a vCPU that is
      inside `hv_vcpu_run` and every other one that is parked would leave
      nobody reading the `kqueue`, and a call would wait for the park's
      own timeout instead.
      The virtual-timer deadline is not in this set: while a vCPU runs, HVF
      raises `HV_EXIT_REASON_VTIMER_ACTIVATED` at the deadline, and while
      it is parked, E2a's condition variable carries the same deadline, so
      a second copy in the `kqueue` would only add a wakeup.
      Verify: the `check-hvf` test `vmm-vhost-user-kick` asserts the server's
      queue reports `polling == false` and `callPolling == false` after a
      handshake, that one guest kick reaches `processQueue` without the
      poll timeout expiring, and that a second kick written while the first
      is still unread produces exactly one `processQueue`; the
      `vmm-vhost-user-call` test writes one call while the target vCPU is
      `Parked` and asserts one `kevent` return, one pending-bit write and
      one condition signal, then writes one while it is `InGuest` and
      asserts one `hv_vcpus_exit` and no second `kevent` return for a call
      already drained.

- [ ] J2. `vmm/src/machine.rs` maps guest RAM in one `hv_vm_map` call per
      contiguous range rather than one per page. The alignment is the host
      page size `hv_vm_map` requires, which `sharedMemoryMapAlignment`
      (`darwin/device/vhost_user/vhost_user_protocol.hpp:114`) also records
      as 16 KiB, so a 2 GiB guest is 131072 mappings if each call
      covers one page and a handful if each covers a range. The mapping a
      `SET_MEM_TABLE` region describes is the same range, so one call per
      region keeps the two identical.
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

- [ ] J6. `vmm/src/exit.rs` keeps one state per vCPU — `InGuest`, `Exited` or
      `Parked` — and calls `hv_vcpus_exit` on a target only while that
      target is `InGuest`. A vCPU that is `Parked` in E2a's or E2's wait, or
      one that has already returned from `hv_vcpu_run`, is woken by the
      pending set instead: the line is recorded, and the next `hv_vcpu_run`
      observes it. A `hv_vcpus_exit` against a vCPU that is not running is a
      Mach round trip that changes nothing, and at an interrupt rate a
      display and a Pencil produce it is the largest single cost the run
      loop can remove.
      `hv_vcpu_set_pending_interrupt` asserts `HCR_EL2.VI` or `.VF` for one
      run: the library merges the line in before `hv_vcpu_run` (`hv.c:305-307`)
      and clears both it and the pending record after the guest takes the
      exception (`:360-362`). Nothing in that path is a level the vCPU keeps,
      so the line's own state lives in `vmm/src/gic.rs`: the pending bit
      records a device's asserted level until that device lowers it, `IAR1`
      moves the line from pending to active, and `EOIR1` retires it, which is
      the single-write completion E4b describes. A line a device drops before
      the guest acknowledges it clears its pending bit, and the next
      `hv_vcpu_run` injects nothing for it; without that, the guest takes a
      second interrupt for a line no device is asserting. J4's
      single-assert-per-run rule and this item share the queue: the assert is
      what J4 counts, and the drop is what this item pairs with it.
      Verify: `cargo test -p vmm` asserts a notification addressed to a
      `Parked` vCPU produces no `hv_vcpus_exit` and that the following
      `hv_vcpu_run` observes the pending line, that an `EOIR1` write retires
      the line in the GIC model so the next `hv_vcpu_run` injects no
      interrupt for it, and that a line the device drops before the guest
      acknowledges it leaves no pending bit behind.

## K. The 16.0 product

`MISSION.md` states the HVF mode for an iPad whose iPadOS is older than 16.4.
The oldest release the mode targets is 16.0, because a deployment target is
the lowest release a binary loads on and the mode has to load on every 16.x
release. The hypervisor is present through 16.3.1 either way. Every Apple
product builds at one floor per platform (`cmake/toolchains/Apple.cmake:8-22`),
so the mode needs a platform value of its own rather than a lower floor for
every iOS product.

- [ ] K1. `cmake/toolchains/Apple.cmake` gains a fourth platform value,
      `ios-16`, with the `iphoneos` SDK and the deployment floor `16.0`. The
      three existing values keep their floors: `macos` 27.0, `ios` 26.0 and
      `ios-simulator` 26.0. The table at `:11-22` is one of two that name the
      platform: the root `CMakeLists.txt:38-44` repeats it as the cache
      property's string list and a `MATCHES` guard that refuses anything else,
      so that guard gains `ios-16` too. Four sites compare the value exactly
      and would take the wrong branch without an error:
      `CMakeLists.txt:103` decides `UML_IOS_DEBUGGER_JIT`, which is the device
      product's only route to executable memory
      (`darwin/cpu/jit_memory/CMakeLists.txt:13`);
      `darwin/memory/CMakeLists.txt:41` decides `UML_WIRE_ANONYMOUS_GUEST_RAM`
      by `$<STREQUAL:...,ios>`;
      `dependencies/cmake/IosNetworkDependencies.cmake:5`
      picks the device prefix from `ios` and the Simulator prefix otherwise;
      and `cmake/UmlAotArchives.cmake:70` treats only `ios` as an archive
      product. The first three take `ios-16` in the `ios` branch;
      `UmlAotArchives` keeps it out, because the 16.0 product archives no AOT
      component. The GPU dependency tables
      (`dependencies/cmake/AppleGpuDependencies.cmake:11-25`,
      `dependencies/cmake/VerifyAppleGpuPrefix.cmake:15-34`) keep their three
      values: both are read only under `UML_BUILD_GPU`
      (`CMakeLists.txt:251-253`), which this product turns off, so an
      `ios-16` entry there would be a branch nothing takes.
      `tests/tooling/cmake/test_apple_deployment_floor.py:23`
      repeats the toolchain table as `FLOORS`, and that table gains the fourth
      entry so the two agree.
      `CMakePresets.json` gains `ios-16-device`, which inherits `macos-unit`
      the way `ios-device` does and sets `UML_APPLE_PLATFORM` to `ios-16`.
      Verify: `ctest --test-dir .build/presets/macos-tooling -R
      '^apple-deployment-floor$' --output-on-failure`, and a configure of
      `ios-16-device` completes and caches `CMAKE_OSX_DEPLOYMENT_TARGET=16.0`
      (that configure is what exercises the root guard, which the floor test's
      own fixture never reads).

- [ ] K2. The HVF device build carries `com.apple.private.hypervisor` in its
      signature. `Kernarium/Kernarium/Kernarium-HVF.entitlements` holds the
      two keys `Kernarium.entitlements` already carries plus that one; the
      existing file keeps its two keys, so no current product asks for a
      private grant.
      The key cannot come from a provisioning profile. Apple authorises an
      entitlement on iOS by listing it in the profile it signs, and no signed
      profile lists a private key, so an `xcodebuild` archive that claims the
      key stops at profile validation instead of producing a signed product.
      The HVF product therefore signs outside Xcode's profile flow:
      `xcodebuild archive` runs with `CODE_SIGNING_ALLOWED=NO` and an empty
      `CODE_SIGN_IDENTITY`, and the expanded application is signed afterwards
      with an ad-hoc signature that names the entitlements file
      (`codesign -s - --entitlements` on the build host, or the packaging
      tool that installs on a jailbroken device). A device debug build takes
      the same two steps with the same plist. A jailbroken device is the only
      place such a signature is accepted, and it is the same device the iOS
      slices of A6 and K need.
      `Kernarium/Kernarium.xcodeproj/project.pbxproj` replaces the literal
      `CODE_SIGN_ENTITLEMENTS` at `:589` and `:637` with
      `$(KERNARIUM_ENTITLEMENTS)`. Those two settings belong to the
      application target's configurations (`8AF5E8F3`, `8AF5E8F4`); the
      project's own two take `GuestHost/Config/Signing.xcconfig` as their base
      configuration (`:458`, `:526`), and a target inherits what that file
      sets. So the file gains
      `KERNARIUM_ENTITLEMENTS = Kernarium/Kernarium.entitlements` beside
      `DEVELOPMENT_TEAM`, and the ignored `Signing.local.xcconfig` overrides
      it as it overrides the team. The tracked default names the existing
      file, so every current product signs exactly what it signs today. The
      HVF product's plist appears only in the `codesign` command that runs
      after the archive, because the archive's own signing step is off.
      The archive invocation also passes `IPHONEOS_DEPLOYMENT_TARGET=16.0`:
      the project file sets 26.0 in ten places and `Signing.xcconfig` does
      not set the value, so that override is the only thing that lowers this
      product's floor.
      `GuestHost/README.md`'s signing section states both: the variable a
      product points at its own entitlements file, and that the HVF product
      is signed after the archive or build step rather than by it.
      Verify: `codesign -d --entitlements - <app>` on the signed application
      prints the key, the same command on a default archive prints no such
      key, and `hv_vm_create` on the device stops answering `HV_DENIED`.

- [ ] K3. `Kernarium/Runtime/CMakeLists.txt:3-7` stops requiring the GPU stack
      for a product whose platform has none. The requirement moves behind
      `UML_KERNARIUM_RUNTIME_GPU`, defaulting ON, and the `UML::GpuDevice`
      link at `:129` with the `Metal` and `MetalKit` frameworks at `:137-138`
      follow it. The 16.0 runtime turns the switch OFF: KosmicKrisp needs
      Metal 4, which iPadOS 16 does not have, and `MISSION.md` states that
      this device runs a virtio-gpu whose 3-D context the host cannot create.
      `Kernarium/scripts/package-ios-frameworks.sh` packages the switch's
      slices, and `Kernarium/scripts/embed-device-framework.sh` still embeds
      KosmicKrisp only for a product that links it.
      The packaging script names the GPU stack in places a product without
      one cannot run: `:196` builds `GPU_FRAMEWORKS` from `GL_FRAMEWORKS`
      and `KosmicKrisp`; `:202` verifies the device GPU prefix; `:221`
      requires every name in that list below it; `:367` creates the
      KosmicKrisp XCFramework; `:398` strips its debug map; `:473` and `:530`
      count it and Mesa into the `ios-arm64` slice and its
      software-renderer check. So the GPU list becomes a per-product input,
      and `--runtimes` (`:81`) gains `ios-16`, which packages
      `KRuntime_16_6_18_4K` alone and leaves those five steps out. That name
      is a second constant beside `:149`: `:161` and `:175` derive the device
      and Simulator framework paths from `RUNTIME_4K`, and `:332` creates the
      XCFramework under it, so the 16.0 tree sets `RUNTIME_4K` and
      `RUNTIME_TREE` (`:156`) to its own values.
      Xcode embeds `MesaEGL` and `MesaGallium` from the unconditional
      `Embed Frameworks` phase (`Kernarium/Kernarium.xcodeproj/
      project.pbxproj:44-49`, build files at `:10-11`), and a package without
      them fails that phase. The two move to
      `embed-device-framework.sh --optional` beside KosmicKrisp: that option
      already embeds a framework the output holds, embeds nothing for one it
      does not, and fails when an embedded runtime links the missing one
      (`:29-38`, `:93-105`).
      The runtime's name is an input, not a constant:
      `Kernarium/Runtime/CMakeLists.txt:32-44` builds it from the artifact
      family and the page variant, and gains a `KERNARIUM_RUNTIME_PRODUCT`
      segment (empty for the 26.0 products, `16` for this one), so the 16.0
      framework is `KRuntime_16_6_18_4K`. That name is what keeps the two
      apart: `GuestHost/Sources/KernariumRuntimeLoader.mm:421-438` requires
      exactly one embedded framework to match the running product's prefix,
      and two `KRuntime_*_4K` frameworks in one application would make it
      find two and load neither. The name is also written into four checkers
      that read a packaged application, so each gains the product:
      `scripts/check-embedded-artifacts.py:175` is the `arm64` entry of
      `KERNELS`, and `:1163-1168` locates the framework it verifies against
      the accepted bundle; `tests/integration/support/kernarium.py:49` is
      `LINUX_RUNTIME_FRAMEWORKS`, which `:207` requires in an automation
      application; `tests/tooling/kernarium/
      test_package_framework_signatures.py:43` and
      `Andarium/scripts/acknowledgements.py:406` name the Android
      runtime's own framework, which this product does not change.
      `CMakePresets.json` gains `kernarium-ios-16`, which inherits
      `ios-16-device` and sets `UML_BUILD_KERNEL_RUNNER`,
      `UML_BUILD_NETWORK_PROVIDER` and `UML_BUILD_KERNARIUM_RUNTIME`,
      `UML_BUILD_AUDIO` ON and `UML_BUILD_GPU` OFF. The first two are not
      inherited: `ios-16-device` descends from `macos-unit`, which clears
      them, and `Kernarium/Runtime/CMakeLists.txt:4-5` requires both. The
      audio one is not either: `CMakeLists.txt:85-86` defaults it to
      `UML_BUILD_GPU`, so clearing the GPU would clear it too. A matching
      `kernarium-ios-16` build preset is added beside
      `kernarium-ios-device` (`CMakePresets.json:319-321`), because
      `cmake --build --preset` needs one. `UML_BUILD_HVF_VMM` stays off in
      this preset: K3 proves the runtime framework builds with no GPU stack,
      and the VMM's own switch is A1's, A6's and B1's, configured on macOS. The
      framework's devices come from the C++ device layer, which this preset
      builds, so the 16.0 runtime's device set does not depend on the VMM
      switch.
      The runtime source compiles without the GPU: the option reaches
      `Kernarium/Runtime/KernariumRuntime.mm` as `KERNARIUM_RUNTIME_GPU`, the
      way the guest flavour already reaches it, and at 0 these go:
      the four `gpu/` includes at `:60-63`; the GPU globals `activeGpu`
      (`:232`), `gpuGate` (`:255`) and `ActiveGpuRegistration` (`:1113`,
      constructed at `:2953`); the `gpu_` boot member (`:2323`), its
      constructor parameter (`:1745`), its `startNextConnection` call
      (`:1798`), its `takeConnectionName` (`:2053`) and the call site that
      passes the service (`:2913`); and the `InProcessGpuService` at `:2866`
      with `ActiveGpuRegistration gpuRegistration` at `:2953`.
      The `uml::gpu::` block in `runtimeReadStatistics` leaves
      `gpuMemory` unset, which `kernarium::statistics::reading`
      (`Kernarium/Runtime/KernariumStatistics.hpp:53-60`) already accepts as
      `nullopt`. Five references survive the includes and need a branch of
      their own: `uml::gpu::protocol::maximumEdidDimension` (`:2526-2527`,
      outside the Android guard, whose value 4095 moves to an input-validation
      constant of the runtime), `uml::gpu::protocol::virtioGpuDeviceId`
      (`:2054`, with the whole GPU argument), `uml::gpu::NativeDisplay`
      (`:2609`, inside the Android high-refresh branch, which cannot run
      without a GPU and reports 60 Hz), `uml::gpu::GraphicsMemory` (`:3343`,
      declared in `darwin/device/gpu/in_process_service.hpp:68`) and
      `uml::gpu::ProcessIdentity` (`:3388`, declared in
      `darwin/device/gpu/context_memory_ledger.hpp:35`), the last two with
      their whole functions, which return -ENODEV at 0.
      Two names in the `uml::gpu` namespace are not part of the GPU device
      and stay: `virtioDeviceArgument`
      (`darwin/device/vhost_user/in_process_vhost_user_service.hpp:103`) and
      `InProcessVhostUserService`, both built unconditionally by
      `darwin/CMakeLists.txt:17`. The first is called for the GPU at `:2052`
      and for the other devices at `:2061`-`:2178`; that whole header stays,
      so the guard covers the GPU call alone. The second declares audio,
      video and the video encoder at `:1949-1951`, the battery at `:1953` and
      the camera at `:1961`, so those declarations stay and only the GPU
      service's own construction goes.
      `KernariumGpuHold.hpp` stays, because its `Gate` template names no GPU
      type until a call site instantiates it and its other includes are
      `KernariumRestartLoop.hpp`,
      `darwin/device/vhost_user/request_gate.hpp` and
      `darwin/device/camera/background_video.hpp`, all built unconditionally.
      `darwin/CMakeLists.txt` already adds `device/gpu` only under
      `UML_BUILD_GPU` (`:26-28`), so no GPU target is named. The entry
      points keep their places in the table
      (`Kernarium/Runtime/KernariumRuntime.h:1518`, `:1561`), because the
      loader checks every field, and answer what they already answer with no
      guest GPU: `set_gpu_hold` and `hold_gpu_when_idle` return -1,
      `guest_display_active` returns -1, `read_graphics_memory` and
      `read_gpu_waiters` return -ENODEV. `set_frame_sink` keeps the answers
      its branches give today: a null sink returns 0, and a width or rate of
      zero returns -EINVAL (`Kernarium/Runtime/KernariumRuntime.mm:3476-3481`,
      stated in `Kernarium/Runtime/KernariumRuntime.h:627`). The width and
      rate check returns before `uml::gpu::setFrameTap`; the null branch
      keeps its answer but drops its `setFrameTap(nullptr, nullptr)` call
      (`:3475`), because the symbol lives in `uml_gpu_display`
      (`darwin/device/gpu/CMakeLists.txt:99`) and a product without the GPU
      stack does not link it. Nothing is installed either way, so the answer
      every caller sees is unchanged. The live branch returns 0 today
      (`:3482-3487`) and returns -ENODEV once the stack is gone, because no
      frame source exists to tap.
      The boot emits no `virtioDeviceArgument` for the GPU, so the guest sees
      no virtio-gpu node; the other devices' arguments come from
      `darwin/device/vhost_user/in_process_vhost_user_service.hpp`, whose
      target `darwin/CMakeLists.txt:17` builds unconditionally, so they stay.
      The pointer path needs no branch: with no `activeGpu` it leaves the
      display size zero, and `runtimeSendPointer` then drops an in-range
      position, which is the contract
      `Kernarium/Runtime/KernariumRuntime.h:1075` already states for a guest
      with no display.
      Verify: `cmake --preset kernarium-ios-16 && cmake --build --preset
      kernarium-ios-16`, and `otool -L` on the built framework names neither
      `KosmicKrisp` nor `MesaEGL`.

- [ ] K4. The 16.0 product reads its own network prefix.
      `dependencies/platforms/ios-16-device-network-arm64.tsv` is the
      `ios-device-network-arm64.tsv` receipt with `deployment_target 16.0`.
      Three literals hold the 26.0 floor:
      `dependencies/build-ios-network.sh:15` sets `DEPLOYMENT_TARGET=26.0`
      and uses it for the target triple at `:91` and `:99` and the build at
      `:212`; `dependencies/cmake/VerifyIosNetworkPrefix.cmake:55` passes
      `MINOS 26.0` to `uml_verify_apple_binary` for each of the five
      archives; and `dependencies/cmake/VerifyIosNetworkPrefix.cmake:14-22`
      picks the receipt and Mach-O platform per platform. Each becomes an
      input of the platform: `--platform ios-16` selects
      `ios-16-device-network-arm64.tsv`, builds with
      `arm64-apple-ios16.0`, and verifies at `MINOS 16.0`.
      `kernarium-ios-16` points
      `UML_IOS_NETWORK_DEPENDENCY_PREFIX` at the new prefix, as
      `kernarium-ios-device` points at the 26.0 one.
      Verify: `dependencies/build-ios-network.sh --platform ios-16
      --verify-only` accepts the prefix, and the `kernarium-ios-16`
      configure that reads it completes.

- [ ] K5. The sources the 16.0 product compiles hold no API newer than 16.0.
      `GuestHost/Core/Package.swift:13` moves to `.iOS("16.0")`;
      `Andarium/AndariumCore/Package.swift:13` stays at `.iOS("26.0")`,
      because Andarium remains a 26.0 product. Four kinds of call need a
      partner on the older floor. `@Observable`
      (`GuestHost/Core/Sources/GuestHostCore/Update/UpdateNotice.swift:19`,
      iOS 17) becomes `ObservableObject` with `@Published`. The two-argument
      `onChange(of:)` (`GuestHost/Sources/UpdateNoticeViews.swift:74`,
      `Kernarium/Kernarium/EmulatorSettingsView.swift:99`, `:222`,
      `Kernarium/Kernarium/ContentView.swift:161`, `:169`, iOS 17) takes the
      one-argument form that exists from 14.0. `.glassEffect`
      (`Kernarium/Kernarium/SpacePauseOverlay.swift:39`,
      `Kernarium/Kernarium/ContentView.swift:282`, `:283`, `:487`, `:605`,
      iOS 26) moves behind `@available(iOS 26.0, *)`, with a `Material`
      background for the older floor; `glassEffectID` at `:283` moves with
      it, and so does `GlassEffectContainer(spacing:)`
      (`Kernarium/Kernarium/ContentView.swift:181`), which is the container
      those effects need. `NavigationStack` stays as it is, because it exists
      from 16.0
      (`Kernarium/Kernarium/EmulatorSettingsView.swift:72`,
      `GuestHost/Sources/UpdateNoticeViews.swift:157`). `presentationSizing`
      in `GuestHost/Sources/UpdateNoticeViews.swift:165` also needs a branch,
      because it is iOS 18.0: it sits behind `@available(iOS 18.0, *)`, and
      below 18.0 the sheet takes the default sizing. The floor of that
      availability check is the release that introduced the call, not the
      product's floor.
      Andarium's `@Entry`, `symbolEffect`, `defaultScrollAnchor`,
      `presentationDetents` and `topBarTrailing` call sites stay because that
      application is not part of this product.
      Verify: `xcodebuild build -project Kernarium/Kernarium.xcodeproj
      -scheme Kernarium -destination 'generic/platform=iOS'
      IPHONEOS_DEPLOYMENT_TARGET=16.0` succeeds, and the same command at
      26.0 still compiles the `@available` branches.

## Blocked on conditions outside the tree

These prerequisites cannot be satisfied by any change here. Each one gates the
items named beside it.

- A jailbroken iPad on iPadOS 16.0 through 16.3.1 is the only place the iOS
  slices of A6 and K are exercised. That device carries the kernel-side
  hypervisor trap and the hand-decompiled framework, so it is the only place
  the 16.0 product's `hv_vm_create`, its `utmapp/Hypervisor` bindings and the
  XNU 22 behaviour behind them are observed. `check-hvf` itself is not
  blocked: its presets are macOS presets, and any Apple silicon Mac answers
  `hv_vm_create` with the public `com.apple.security.hypervisor` entitlement,
  so every test of groups `E` to `G` and `J` runs there. D1 and D3 compile
  and test without a device. E4a names one measurement that is not a
  `check-hvf` test: the iOS build of the same test, run once on the device,
  records whether an `ICC_*` access traps and what class it produces,
  because no Mac reports the 16.x behaviour. That run is the device
  prerequisite this item states, and it is not part of the workflow preset.
- The Apple SDK ships only with Xcode, whose installer requires macOS, so a
  Linux host links no Mach-O binary and runs no `check-hvf` test. The Rust
  Apple targets are a separate matter: `rustup target add` fetches each
  target's prebuilt `std` on any host, and `cargo build --target
  aarch64-apple-ios` produces an `.rlib` there, so a Linux host compiles the
  crates and runs `cargo fmt --check` and `cargo clippy` over them.
