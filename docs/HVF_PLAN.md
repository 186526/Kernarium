# HVF mode implementation plan

[`MISSION.md`](MISSION.md) states what the HVF mode must be. This document
states the work that does not exist yet. Every item is one checkbox, names the
file it produces, and ends with the command that decides it is done. An item
that lands is deleted from this file; the result is stated in the owning
document instead.

A group is a reading unit, not a build order. The order below is the order a
reader needs the material. The dependency list is short because almost
everything else has landed:

- `I4` before anything that runs `check-hvf` or configures `macos-hvf`. The
  preset selects the `hvf-6.18` product, and
  `kernel/common/artifacts/KernelArtifact.cmake:5-8` stops the configure with
  `Artifact metadata is missing` until
  `kernel/hvf-6.18/artifacts/accepted-4k.env` exists.
- The other items are independent. Each names the file it changes and its own
  `Verify:` command, and none of them waits for another to land first.

The `check-hvf` registrations exist, and so do the `EventQueue` unit test that
waits on two descriptors (`hvf-sys/src/event.rs:452`) and H3's launcher test
(`tests/tooling/vmm/test_hvf_launcher_sockets.py:77`). Every name in
`tests/integration/hvf/CMakeLists.txt` and `run_vmm_test.py`'s `CHECKS`
resolves to a test function in `darwin/vmm/vmm/tests/`. Three items still owe
the tests their `Verify:` lines describe. H1 places no `RequestType::Read` or
`RequestType::Write` behind a window; the only request any test puts there is
`RequestType::Flush`. H2 lacks one link: no test carries a `wire_devices`-built
net window through a `TX_QUEUE` notify. The window-and-provider half is
covered, by `a_transmit_notify_writes_the_provider_and_publishes_a_used_entry`
(`virtio_mmio.rs:2332`) and
`a_transmit_notify_through_the_handler_reaches_the_provider`
(`exit.rs:1583`), but both assemble their `Devices` from a local helper rather
than from `Machine::wire_devices`. J1 names a `vmm-vhost-user-call` assertion
of one `kevent` return and one pending-bit write, which the test does not make.

## A. Build integration and layer ownership

The build side has landed: `option(UML_BUILD_HVF_VMM ...)` is at
`CMakeLists.txt:104`, the guard is at `darwin/CMakeLists.txt:33`, and
`scripts/build-xcframework.sh:164` builds the slice with the switch on.
`scripts/check-public-api.py` holds both exported prefixes to their headers
through a directory-keyed table and a repeatable `--headers`, and
`scripts/build-xcframework.sh:77-78` passes both roots.
[`architecture.md`](architecture.md#dependency-direction) states the boundary
and the join into the emulator archive.

## B. Hypervisor workflow and test registration

The `check-hvf` name in
[`MISSION.md`](MISSION.md#the-hvf-runtime-is-written-in-rust) is the entry
point every item that needs a hypervisor is verified through, and it exists:
`CMakePresets.json:69-77` holds the `macos-hvf` configure preset, `:308-309`
the `hvf-vmm-test-binaries` build preset, `:496-511` the `hvf-vmm` test preset
and `:637-643` the workflow that runs the three in order. The workflow is its
own preset because no existing one can express it: `check-unit` runs on any
macOS host, and these tests need a device that answers `hv_vm_create`.
[`testing.md`](testing.md#hypervisor-workflow) states when to run it and what a
skip means.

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
`hvf_sys::mem::GuestRam` (`machine.rs:26`, allocated at `:234`): one
16 KiB-aligned anonymous allocation per machine, which the `mem` module gives
one VM object on macOS, where `hv_vm_map` requires it. The `mmap`, `vm_remap`
and `munmap` calls behind it are the `unsafe` that stays inside the bindings,
and the allocation is a whole number of `HOST_PAGE_SIZE` (16 KiB) pages, the
host page of both arm64 products. `cargo clippy -- -D
clippy::undocumented_unsafe_blocks` requires a `// SAFETY:` line above every
remaining `unsafe` block.

`darwin/vmm/Cargo.toml` holds the five members `hvf-sys`, `net-sys`, `vmm`,
`vmm-ffi` and `vmm-cli`, and `Cargo.lock` is committed.
`tests/tooling/vmm/ToolingTests.cmake` registers `vmm-cargo-workspace`, which
runs `cargo fmt --check`, `cargo clippy -- -D warnings` and
`cargo test --locked` and skips with 77 where `cargo` or a component is
absent.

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

## D. Hypervisor bindings

The bindings have landed. `darwin/vmm/hvf-sys/src/lib.rs` declares the calls
this group listed, `build.rs:24-33` selects the macOS, iOS device or simulator
backend from `CARGO_CFG_TARGET_OS` and `CARGO_CFG_TARGET_ABI`, and `hv.rs`
resolves each `hv_gic_*` call through `dlsym` into a `OnceLock`.
`hvf-sys/src/hv.rs` maps `HV_UNSUPPORTED` and `HV_DENIED` to distinct error
values in two arms of the one `match` in `Error::from_return_code`
(`:111-117`).

## E. Virtual machine core

The guest RAM, exit, PSCI, vTimer, GIC, loader and tree modules exist and are
tested, and the run loop has landed: `Machine::run`
(`darwin/vmm/vmm/src/machine.rs:304-416`) places the image and the tree, starts
one carrier per vCPU through `hvf_sys::thread::spawn_vcpu`, runs each vCPU's
exits until the guest ends, and joins every carrier before it returns. The
stop path is `StopSignal::request` (`:118-134`), which wakes every parked vCPU
and ends every running one, and the per-run injection is the userspace
model's claim in `run_carrier` (`run.rs:225-361`). The in-kernel GICv3 is
installed by `kernel_gic` (`run.rs:51-68`), which asks `hv_gic_create` between
`hv_vm_create` and the first `hv_vcpu_create` and falls back to the userspace
model on a host that answers `Unsupported`. `vmm-run-loop` is registered in
`tests/integration/hvf/CMakeLists.txt` and `run_vmm_test.py`'s `CHECKS`.

- [ ] E4. `vmm/src/gic.rs` uses the in-kernel GICv3 where the host has one:
      `hv_gic_config_create`, `hv_gic_config_set_distributor_base`,
      `hv_gic_config_set_redistributor_base` and `hv_gic_create` between
      `hv_vm_create` and the first `hv_vcpu_create`, and `hv_gic_set_spi` for
      the interrupt a used-ring notification names. Apple documents these as
      macOS 15.0 and the decompiled iOS library does not carry them, so
      `hvf-sys` resolves each through `dlsym` as group D states; a host that
      answers null for any of them takes the userspace GIC instead. The mode
      asks `hv_gic_create` at startup rather than testing an SDK version.
      The call site and its fallback to the userspace model landed with
      `Machine::create`; a host that carries the calls is what this item's
      evidence still needs.
      The item also landed the run loop: `Machine::run` runs each vCPU's exits
      to the end the guest asked for, and `darwin/vmm/vmm/tests/run_loop.rs`
      registers as the `vmm-run-loop` check in
      `tests/integration/hvf/CMakeLists.txt` and `run_vmm_test.py`'s
      `CHECKS`.
      Verify: the `check-hvf` test `vmm-gic-injection` on a host whose
      `hv_gic_create` answers success, and the `check-hvf` test
      `vmm-run-loop` this item registers.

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

## F. vhost-user front end and the listening transport

The front end and the listening transport have landed.
`vmm/src/vhost_user/frontend.rs` implements the request set
`darwin/device/vhost_user/vhost_user_protocol.hpp:17-40` numbers,
`mod.rs` connects, reconnects and passes the descriptor on, and
`darwin/device/vhost_user/vhost_user_listening_transport.cpp:135` accepts the
connection and calls `VhostUserServer::runConnected`. The seam is the
protocol and the plain-C entry points only, which
[`architecture.md`](architecture.md#dependency-direction) states.

## G. Device tree and virtio-mmio transport

The tree and the MMIO transport have landed: `vmm/src/fdt.rs` writes the node
set, and `vmm/src/virtio_mmio.rs` serves the register window. Both queue
features have landed on both sides of the seam. The front end offers
`VIRTIO_F_EVENT_IDX` and `VIRTIO_F_INDIRECT_DESC`
(`darwin/vmm/vmm/src/vhost_user/frontend.rs:46-50`). The device server defines
the two bits (`darwin/device/vhost_user/vhost_user_protocol.hpp:49-50`) and the
ring header with the two event tail offsets (`:144-161`), adds them to every
device's `GET_FEATURES` reply through `queueFeatures`
(`vhost_user_device.hpp:91-99`), decides a notification with `needEvent`
(`vhost_user_server.cpp:510-514`) over the `used_event` tail in `notifyQueue`
(`:1511-1531`), writes `avail_event` in `suppressKicks` (`:2556-2604`), walks
an indirect descriptor table under its own length field (`:1044-1069`), and
grows each ring extent by one `u16` only when the feature is negotiated
(`:2534-2548`).

## H. Block and network devices

Neither device is on the vhost-user seam. A standard arm64 kernel binds
virtio-blk and virtio-net, so both are front ends inside the VMM. Both files
implement and test their queue service — `block.rs` serves a readiness through
`serve_job` (`:543`) from the worker `start_queue` (`:985`) starts, and
`net.rs` serves one in `drain_queue` (`:399`) and `transmit_queue` (`:485`)
over the batch calls `drain` (`:283`) and `transmit_batch` (`:343`) — and both
are wired to the machine.
`Machine::create` builds a `BlockDevice` from `MachineConfig.block_images`
(`assembly.rs:44-64`) and a `NetDevice` from `MachineConfig.net`
(`assembly.rs:108-122`), `Machine::wire_devices` (`assembly.rs:187-216`)
installs each device behind its `virtio,mmio` window with the tree entry
naming it, and a store to a window's `QueueNotify` register hands that queue
to its device (`virtio_mmio.rs:960-969`). A block completion raises its
window's line from the pump (`run.rs:90-110`), and a network frame reaches the
guest from the receiver (`run.rs:124-173`).

- [ ] H1. `vmm/src/block.rs` serves one read-only raw image and one writable
      raw image over virtio-blk, with the flush and read-only feature bits the
      kernel asks for, and no GPT or partition parsing: the guest reads its
      own partition table.
      The `vmm-block-async` name is registered in
      `tests/integration/hvf/CMakeLists.txt`, `run_vmm_test.py`'s `CHECKS`
      and `CMakePresets.json:503`, and runs the existing `block_net` target
      (`darwin/vmm/vmm/tests/block_net.rs`).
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
      `fcntl` takes a raw descriptor, so `hvf-sys` owns the call, beside the
      timebase and thread-attribute wrappers it already holds, and `vmm`'s
      file wrapper asks it to set the flag.
      The option exists because the host VFS
      otherwise holds a second copy of the blocks the guest page cache holds;
      on a device whose whole memory budget is the application's, that copy
      is what Jetsam counts against the process.
      `F_NOCACHE` is a vnode flag, so `fcntl(fd, F_GETFL)` does not read it
      back; the wrapper records every `fcntl` it issues so the test can
      assert the call.
      The machine builds the device from `MachineConfig.block_images` and
      maps its window. What remains is a real guest reading and writing
      through that window.
      Verify: a machine built from a `MachineConfig` that names two images
      exposes one block window, and a test places a read and a write behind it
      and reads the results back through `VolatileSlice`; the recorded call
      set on each descriptor begins with `F_NOCACHE` with value 1, and the
      `check-hvf` test `vmm-block-async` asserts the vCPU thread leaves the
      exit before the worker's `fsync` returns.

- [ ] H2. `vmm/src/net.rs` serves virtio-net and calls the four C entry points
      `darwin/device/network/device.cpp:19-56` exports
      (`darwin_uml_net_open`, `darwin_uml_net_irq_fd`, `darwin_uml_net_read`,
      `darwin_uml_net_write`) through `net-sys`'s safe wrappers, so the packet
      path stays in the existing provider and the VMM adds no second network
      stack. The wrappers are where the `unsafe` lives, so `vmm` keeps
      `#![forbid(unsafe_code)]`, and `vmm -> net-sys` is the only edge into
      the device layer, which is what keeps `vmm` out of a cycle with
      `vmm-ffi`. `NetDevice` holds the descriptors and the four calls through
      `open`, `irq_fd`, `drain` and `transmit_batch`; the machine builds it
      from `MachineConfig.net`, and a store to a queue's notify register
      hands that queue to `drain_queue` for the receive queue or
      `transmit_queue` for the transmit queue (`virtio_mmio.rs:1013-1042`).
      `transmit_queue` publishes through `transmit_batch`; `drain_queue` reads
      the chain itself and does not pass through `drain`, which only the
      `net.rs` tests call.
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
      (`vhost_user_server.cpp:1459-1478`), and one notification per batch
      follows the `notifyQueue`-once-per-`processQueue` pattern
      (`:2530-2531`), so a batch of transmits costs one guest notification
      rather than one each. `net.rs` repeats that shape on its own exit
      path; it does not run inside the C++ server.
      Verify: a machine that carries a net window routes one readiness into
      `drain` and one completion into `transmit_batch`, and `cargo test -p vmm`
      with stubbed entry points observes a transmit reaching
      `darwin_uml_net_write`, observes a receive interrupt injected once for
      several packets drained in one readiness, and observes the used ring
      published once for a batch of transmits.

- [ ] H3. The launcher starts one listening socket per device, passes each
      path to the VMM, and stops the VMM before it closes a socket. The
      device processes outlive neither the guest nor the VMM.
      Verify: a tooling test starts the launcher against a fake VMM, sends a
      stop, and asserts the sockets are closed after the VMM exits.

## I. Kernel artifact

The `hvf-6.18` family has landed. `kernel_artifact.py` names its ELF role
`hvf-arm64` in `ELF_ROLES`, and the family is outside `BRIDGE_FAMILIES`
because it boots no user-mode Linux guest, so its manifest carries no `abi`
block and `verify_elf` skips the bridge-import check. Its family-aware
`verify_config` drops the `CONFIG_UML` symbol set and requires
`CONFIG_ARM64_4K_PAGES`, and `verify_elf_geometry` holds the arm64 geometry.
`kernel/CMakeLists.txt:5-8` lists the product and `:40-49` imports the
accepted artifact through `UML_HVF_618_KERNEL_ARTIFACT_DIR`.
`kernel/hvf-6.18/` holds nine files: `README.md`, `build/build-kernel.sh`,
`build/publish-artifact.py`, `config/cross.env`, `config/hvf.fragment`,
`config/hvf-forbidden-options.txt`, `config/hvf-required-builtins.txt`,
`patches/metadata.env` and `patches/series/series.tsv`.

The family carries no kernel patch. The shared series is UML-only: it holds
the `arch/um` changes plus the Darwin devices and host-tool adaptations the
UML product carries (`ALSA-virtio`,
`drm-virtio`, `media` virtio video, `virt_wifi`, `virtio_console`, UBD,
mconsole, the shared-memory aperture, and
`kbuild-make-host-ELF-tools-portable-to-Darwin.patch`), plus generic kernel
fixes it needs and a standard image does not (`ext4`, `mm/vmalloc`,
`io_uring`). A standard `arch/arm64` kernel needs none of them, so
`kernel/hvf-6.18/patches/series/series.tsv` carries only its `tree` row and no
patch row.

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

## J. Run-loop cost

The device layer already has the fast path these items use. Each item removes
one round trip or one redundant hypervisor call from the path between a guest
request and the device that serves it, and none of them changes a protocol.
All but one have landed: range-wide `hv_vm_map`, the per-exit register set,
the per-run line assertion, the vTimer mask, and the per-vCPU state are in
`machine.rs`, `exit.rs`, `gic.rs` and `vtimer.rs`, with `ensure_masked`
(`vtimer.rs:414`) and `VcpuState` (`exit.rs:226-235`) holding the two shapes
they describe.

- [ ] J1. The front end already passes a notification descriptor it created
      for each queue in `SET_VRING_KICK` and `SET_VRING_CALL`
      (`vmm/src/vhost_user/frontend.rs:859-879`), and the tests
      `vmm-vhost-user-kick` and `vmm-vhost-user-call` exist. `hvf-sys` binds
      `kqueue` and `kevent` (`hvf-sys/src/event.rs`), and `receive_events`
      (`run.rs:124-173`) watches the network descriptors on it; the call
      descriptors `Frontend::drain_calls` reads and the kick `Frontend::kick`
      writes have no thread yet.
      The descriptor is a `socketpair` pair, not `eventfd`: Darwin has no
      `eventfd(2)`, and a socketpair is what `VhostUserServer` can read and
      write the same way.
      `VhostUserServer::configureKick`
      (`darwin/device/vhost_user/vhost_user_server.cpp:873-898`) stores that
      descriptor, `:3180` puts it in the poll set, and `drainKick`
      (`:900-929`) drains it by looping `read` until `EAGAIN`, so a burst on
      a socketpair coalesces into one `processQueue` instead of one per
      datagram. Without the descriptor the server sets `queue.polling` and
      `mainPollTimeout` (`:1181-1189`) returns 1 ms, so the VMM pays a round
      trip per kick and the device wakes a thousand times a second while
      idle.
      `SET_VRING_CALL` is the same choice for the used-ring notification: a
      descriptor at `:2990-3016` makes `signalQueue` (`:1080-1129`) write
      eight bytes, and the no-descriptor form sets `callPolling` and returns
      without notifying. Both descriptors are `O_NONBLOCK` on the VMM side,
      and a write that answers `EAGAIN` is dropped rather than retried: the
      reader drains the socket to `EAGAIN` and rescans the ring, so a
      coalesced kick is already honoured once the ring has the request.
      The VMM watches every call descriptor, `darwin_uml_net_irq_fd` and
      the stop pipe in one `kqueue`, and one OS thread blocks in
      `kevent` on it. `hvf-sys` owns the `kqueue`, `kevent` and
      `close` declarations behind safe wrappers, beside the timebase and
      thread-attribute wrappers it already holds, so `vmm` spells none of
      the raw descriptors and none of the `kevent` struct; the thread is a
      `std::thread`, not a kernel thread. That thread is the only place a
      device notification becomes visible: it drains each ready
      descriptor, sets the target vCPU's pending bit with an atomic
      fetch-or, and then wakes that vCPU by its recorded state
      (`exit.rs:476-491`), calling `hv_vcpus_exit` while the target is in the
      guest and signalling its park condition while it is parked. A kick
      descriptor is not in this
      set: the VMM writes kicks and reads calls, so a kick is watched by
      the server, not by the VMM. One thread serves every queue, so no
      queue gets a blocking thread of its own, and that thread never calls
      `hv_vcpu_set_pending_interrupt`: the interrupt is injected by the
      owning vCPU thread before its next `hv_vcpu_run`, which is the
      thread the call must run on. Without this thread a vCPU that is
      inside `hv_vcpu_run` and every other one that is parked would leave
      nobody reading the `kqueue`, and a call would wait for the park's
      own timeout instead.
      The virtual-timer deadline is not in this set: while a vCPU runs, HVF
      raises `HV_EXIT_REASON_VTIMER_ACTIVATED` at the deadline, and while
      it is parked, the timer's condition variable carries the same deadline,
      so a second copy in the `kqueue` would only add a wakeup.
      Verify: `EventQueue` has a unit test that adds two descriptors, waits,
      and reads exactly the ready one. `vmm-vhost-user-kick` asserts the
      server's queue reports `polling == false` and `callPolling == false`
      after a handshake, that one guest kick reaches `processQueue` without
      the poll timeout expiring, and that a second kick written while the
      first is still unread produces exactly one `processQueue`; the
      `vmm-vhost-user-call` test writes one call while the target vCPU is
      parked and asserts one `kevent` return, one pending-bit write and
      one condition signal, then writes one while it is in the guest and
      asserts one `hv_vcpus_exit` and no second `kevent` return for a call
      already drained.

## K. The 16.0 product

`MISSION.md` states the HVF mode for an iPad whose iPadOS is older than 16.4.
The oldest release the mode targets is 16.0, because a deployment target is
the lowest release a binary loads on and the mode has to load on every 16.x
release. The hypervisor is present through 16.3.1 either way. Every Apple
product builds at one floor per platform (`cmake/toolchains/Apple.cmake:8-22`),
so the mode needs a platform value of its own rather than a lower floor for
every iOS product.

The platform value and its network prefix have landed: `ios-16` is the fourth
value at `cmake/toolchains/Apple.cmake:18-20` with the floor 16.0,
`tests/tooling/cmake/test_apple_deployment_floor.py:24-29` repeats that table,
`CMakePresets.json:164-173` holds the `ios-16-device` configure preset and
`:225-238`/`:358-362` the `kernarium-ios-16` configure and build presets, and
`dependencies/platforms/ios-16-device-network-arm64.tsv` is the network
prefix receipt `dependencies/cmake/VerifyIosNetworkPrefix.cmake:22-23` and
`dependencies/build-ios-network.sh:30`/`:42`/`:106` select for it. What
remains is the signature, the runtime framework's product name and its
packaging, and the source floor.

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
      place such a signature is accepted.
      `Kernarium/Kernarium.xcodeproj/project.pbxproj` replaces the literal
      `CODE_SIGN_ENTITLEMENTS` of the application target's two configurations
      (`8AF5E8F3`, `8AF5E8F4`) with `$(KERNARIUM_ENTITLEMENTS)`. The
      project's own two configurations take
      `GuestHost/Config/Signing.xcconfig` as their base configuration, and a
      target inherits what that file sets. So the file gains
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

- [ ] K3. The GPU requirement in `Kernarium/Runtime/CMakeLists.txt` stops
      requiring the GPU stack for a product whose platform has none. The
      requirement moves behind `UML_KERNARIUM_RUNTIME_GPU`, defaulting ON,
      and the `UML::GpuDevice` link with its `Metal` and `MetalKit`
      frameworks follow it. The 16.0 runtime turns the switch OFF:
      KosmicKrisp needs
      Metal 4, which iPadOS 16 does not have, and `MISSION.md` states that
      this device runs a virtio-gpu whose 3-D context the host cannot create.
      `Kernarium/scripts/package-ios-frameworks.sh` packages the switch's
      slices, and `Kernarium/scripts/embed-device-framework.sh --from-floor
      26` embeds KosmicKrisp for the 26.0 product alone, so this product's
      build does not ask for a framework its package does not hold.
      The packaging script names the GPU stack in places a product without
      one cannot run: it builds `GPU_FRAMEWORKS` from `GL_FRAMEWORKS` and
      `KosmicKrisp`; verifies the device GPU prefix; requires every name in
      that list below it; creates the KosmicKrisp XCFramework; strips its
      debug map; and counts it and Mesa into the `ios-arm64` slice and its
      software-renderer check. So the GPU list becomes a per-product input,
      and `--runtimes` gains `ios-16`, which packages
      `KRuntime_16_6_18_4K` alone and leaves every GPU step out. That name
      is a second constant, `RUNTIME_16_4K`, with its own `RUNTIME_16_TREE`,
      beside `RUNTIME_4K` and `RUNTIME_TREE`: the device framework path and
      the XCFramework derive from the 16.0 pair the way the 26.0 ones derive
      from `RUNTIME_4K`.
      Xcode embeds `MesaEGL` and `MesaGallium` from an `Embed Frameworks`
      phase (`Kernarium/Kernarium.xcodeproj/project.pbxproj`) in the
      repository this plan was written against, and a package without them
      fails that phase. The two move to
      `embed-device-framework.sh --optional` beside KosmicKrisp: that option
      already embeds a framework the output holds, embeds nothing for one it
      does not, and fails when an embedded runtime links the missing one.
      `Embed Frameworks` itself goes: an entry of that phase is copied for
      every build and cannot be conditioned, so the runtimes move to
      `Kernarium/scripts/embed-runtime-frameworks.sh`, a script phase that
      embeds the set the build's deployment floor names.
      The runtime's name is an input, not a constant:
      `Kernarium/Runtime/CMakeLists.txt` builds it from the artifact family
      and the page variant, and gains a `KERNARIUM_RUNTIME_PRODUCT` segment
      (empty for the 26.0 products, `16` for this one), so the 16.0 framework
      is `KRuntime_16_6_18_4K`. That name is what keeps the two apart:
      `GuestHost/Sources/KernariumRuntimeLoader.mm` derives the one framework
      it opens from the build's deployment floor (`16` below 26.0, empty
      otherwise) and matches the whole name, and two `KRuntime_*_4K`
      frameworks in one application would make a prefix match find two and
      load neither. The name is also written into four checkers
      that read a packaged application, so each gains the product:
      `scripts/check-embedded-artifacts.py` names the 16.0 bundle in its
      `KERNELS` table and locates the framework it verifies against the
      accepted bundle; `tests/integration/support/kernarium.py` is
      `LINUX_RUNTIME_FRAMEWORKS`, which `require_automation_app` requires in
      an automation application; the `RUNTIME` constant of
      `tests/tooling/kernarium/test_package_framework_signatures.py` and the
      acknowledgements entry in `Andarium/scripts/acknowledgements.py` name
      the Android runtime's own framework, which this product does not
      change.
      `kernarium-ios-16` also sets `UML_KERNARIUM_RUNTIME_GPU` OFF and
      `KERNARIUM_RUNTIME_PRODUCT` to `16`, alongside the
      `UML_BUILD_KERNEL_RUNNER`, `UML_BUILD_NETWORK_PROVIDER` and
      `UML_BUILD_KERNARIUM_RUNTIME` it turns ON and the `UML_BUILD_AUDIO` it
      keeps ON. The runner and network provider are not inherited:
      `ios-16-device` descends from `macos-unit`, which clears
      them, and `Kernarium/Runtime/CMakeLists.txt` rejects a product that
      turns either off. The audio one is not either: the root
      `CMakeLists.txt` defaults `UML_BUILD_AUDIO` to `UML_BUILD_GPU`, so
      clearing the GPU would clear it too. `UML_BUILD_HVF_VMM` stays off in
      this preset: K3 proves the runtime framework builds with no GPU stack,
      and the VMM's own switch is A1's, A6's and B1's, configured on macOS. The
      framework's devices come from the C++ device layer, which this preset
      builds, so the 16.0 runtime's device set does not depend on the VMM
      switch.
      The runtime source compiles without the GPU: the option reaches
      `Kernarium/Runtime/KernariumRuntime.mm` as `KERNARIUM_RUNTIME_GPU`, the
      way the guest flavour already reaches it, and at 0 these go:
      the four `gpu/` includes under that guard; the GPU globals `activeGpu`,
      `gpuGate` and `ActiveGpuRegistration`; the `gpu_` boot member, its
      constructor parameter, its `startNextConnection` call, its
      `takeConnectionName` and the call site that passes the service; and
      the `InProcessGpuService` construction with the
      `ActiveGpuRegistration gpuRegistration` built from it.
      The `uml::gpu::` block in `runtimeReadStatistics` leaves
      `gpuMemory` unset, which `kernarium::statistics::reading` already
      accepts as `nullopt` because the field defaults to `std::nullopt`.
      Five references survive the includes and need a branch of
      their own: `uml::gpu::protocol::maximumEdidDimension`, outside the
      Android guard, whose value 4095 moves to an input-validation
      constant of the runtime; `uml::gpu::protocol::virtioGpuDeviceId`,
      with the whole GPU argument; `uml::gpu::NativeDisplay`, inside the
      Android high-refresh branch, which cannot run without a GPU and
      reports 60 Hz; `uml::gpu::GraphicsMemory`, declared in
      `darwin/device/gpu/in_process_service.hpp`; and
      `uml::gpu::ProcessIdentity`, declared in
      `darwin/device/gpu/context_memory_ledger.hpp`, the last two with
      their whole functions, which return -ENODEV at 0.
      Two names in the `uml::gpu` namespace are not part of the GPU device
      and stay: `virtioDeviceArgument`, declared in
      `darwin/device/vhost_user/in_process_vhost_user_service.hpp`, and
      `InProcessVhostUserService`, both built unconditionally by
      `darwin/CMakeLists.txt`. The first is called once for the GPU and
      once per other device; that whole header stays,
      so the guard covers the GPU call alone. The second declares the
      audio, video and video-encoder services, the battery and
      the camera, so those declarations stay and only the GPU
      service's own construction goes.
      `KernariumGpuHold.hpp` stays, because its `Gate` template names no GPU
      type until a call site instantiates it and its other includes are
      `KernariumRestartLoop.hpp`,
      `darwin/device/vhost_user/request_gate.hpp` and
      `darwin/device/camera/background_video.hpp`, all built unconditionally.
      `darwin/CMakeLists.txt` already adds `device/gpu` only under
      `UML_BUILD_GPU`, so no GPU target is named. The entry
      points keep their places in the table, because the
      loader checks every field, and answer what they already answer with no
      guest GPU: `set_gpu_hold` and `hold_gpu_when_idle` return -1,
      `guest_display_active` returns -1, `read_graphics_memory` and
      `read_gpu_waiters` return -ENODEV. `set_frame_sink` keeps the answers
      its branches give today: a null sink returns 0, and a width or rate of
      zero returns -EINVAL, as its declaration in
      `Kernarium/Runtime/KernariumRuntime.h` states. The width and
      rate check returns before `uml::gpu::setFrameTap`; the null branch
      keeps its answer but drops its `setFrameTap(nullptr, nullptr)` call,
      because the symbol lives in `uml_gpu_display`
      (`darwin/device/gpu/CMakeLists.txt`) and a product without the GPU
      stack does not link it. Nothing is installed either way, so the answer
      every caller sees is unchanged. The live branch returns 0 today
      and returns -ENODEV once the stack is gone, because no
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
      Verify: the three presets are in place, so the check is
      `cmake --preset kernarium-ios-16 && cmake --build --preset
      kernarium-ios-16`, then `otool -L` on the built framework names neither
      `KosmicKrisp` nor `MesaEGL`.

- [ ] K5. The sources the 16.0 product compiles hold no API newer than 16.0.
      `GuestHost/Core/Package.swift` moves its `.iOS` platform to `16.0`;
      `Andarium/AndariumCore/Package.swift` keeps `.iOS("26.0")`,
      because Andarium remains a 26.0 product. Four kinds of call need a
      partner on the older floor. `@Observable`
      (`GuestHost/Core/Sources/GuestHostCore/Update/UpdateNotice.swift`,
      iOS 17) becomes `ObservableObject` with `@Published`, and each view
      that reads what a read changes holds it as an `@ObservedObject`:
      Andarium's Home card reads `showsCard` and `offer` through an inner
      view of its own, and the shared detail and Info section already do.
      The two-argument `onChange(of:)` calls (iOS 17) in
      `GuestHost/Sources/UpdateNoticeViews.swift` on `notice.offer == nil`,
      in `Kernarium/Kernarium/EmulatorSettingsView.swift` on
      `configuration.vCPUCount` and on `configuration.rootfsFilename`, and
      in `Kernarium/Kernarium/ContentView.swift` on
      `spacePause.pause != nil` and on `launcher.phase` take the
      one-argument form that exists from 14.0. `.glassEffect` (iOS 26) on the
      card in `Kernarium/Kernarium/SpacePauseOverlay.swift` and on the
      floating controls and the badge in `Kernarium/Kernarium/ContentView.swift`
      moves behind `@available(iOS 26.0, *)`, with a `Material`
      background for the older floor; `glassEffectID` moves with
      it, and so does `GlassEffectContainer(spacing:)` in the same file,
      which is the container
      those effects need. `NavigationStack` stays as it is, because it exists
      from 16.0: it is the one in
      `Kernarium/Kernarium/EmulatorSettingsView.swift`
      and the one in `GuestHost/Sources/UpdateNoticeViews.swift`.
      `presentationSizing` in `GuestHost/Sources/UpdateNoticeViews.swift`
      also needs a branch,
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

- A jailbroken iPad on iPadOS 16.0 through 16.3.1 is the only place this
  repository can observe the iOS behaviour the 16.0 product depends on: the
  signed application of K2, the runtime framework of K3, and the source floor
  of K5 are all checked there, and nothing else in the tree reports XNU 22.
  `check-hvf` itself is not blocked: its presets are macOS presets, and any
  Apple silicon Mac answers `hv_vm_create` with the public
  `com.apple.security.hypervisor` entitlement.
- Whether HVF traps the `ICC_*` system registers on an iPadOS 16.x device is
  unmeasured, and so is whether `ID_AA64PFR0_EL1.GIC` reports the
  system-register interface there. `check-hvf` runs on macOS, so a device
  measurement is the only way to settle both: deploy the workspace's test
  binary to the device once and record the exit class each `ICC_*` access
  produces. A boot that never reaches `irq-gic-v3`'s probe is the signal that
  the field reads zero, which selects the userspace `GICC` window instead.
- The Apple SDK ships only with Xcode, whose installer requires macOS, so a
  Linux host links no Mach-O binary and runs no `check-hvf` test. The Rust
  Apple targets are a separate matter: `rustup target add` fetches each
  target's prebuilt `std` on any host, and `cargo build --target
  aarch64-apple-ios` produces an `.rlib` there, so a Linux host compiles the
  crates and runs `cargo fmt --check` and `cargo clippy` over them.
