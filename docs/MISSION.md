# Mission

The product runs an arm64 Linux guest on an Apple device in one of two
modes, and a device chooses the mode its hardware and OS version can run.
This document owns that goal, the boundary between the modes, and the
conditions each one must meet. The contracts it depends on are in
[`architecture.md`](architecture.md), [`graphics.md`](graphics.md) and the
subsystem READMEs beside the code.

## The two modes

**User-Mode Linux (UML).** The guest kernel is an `arch/um` kernel. Host and
guest share one address space: the kernel is linked at
`DARWIN_UML_NATIVE_LINK_ADDRESS` (48 GiB, asserted by
`tests/unit/emulator/emulator_options_tests.cpp`) and runs as native host
code inside the native kernel window (`darwin/runtime/native_kernel_layout.hpp`,
[`architecture.md`](architecture.md#memory-and-executable-code)). Guest EL0
tasks run on a CPU engine: the gadget engine or the JIT under
`darwin/cpu/arm64`. Guest RAM is a linear window the software MMU maps; the
guest commits and releases pages as it uses them
(`darwin/memory/guest_ram_commitment.cpp`).

**Hardware virtualization (HVF).** The guest kernel is a standard
`arch/arm64` kernel. It runs at EL1 under `Hypervisor.framework`, which owns
the Stage-2 page tables and the GIC. Guest EL0 code runs on the hardware CPU.
This mode has no software MMU and no CPU engine in the guest's path.

The modes run different kernel artifacts, not one kernel behind two CPU
backends. An `arch/um` kernel is linked to run inside this process below
48 GiB; an `arch/arm64` kernel takes its memory, CPUs and devices from a boot
protocol the hypervisor provides. A launch names the mode, and the mode
selects the kernel, the runtime and the transport together.

## The UML runtime stays

The UML mode remains the only mode a device on iPadOS 16.4 or later can run,
and it remains the reference for everything the device layer does. The gadget
engine and the JIT stay in the product as the UML mode's execution path. They
also run the UML mode on a device whose hypervisor is absent, or present and
denied the entitlement.

Each execution path belongs to one mode. The gadget engine and the JIT
execute the EL0 tasks of an `arch/um` kernel; the hardware CPU executes those
of an `arch/arm64` kernel at EL1. An `arch/um` kernel has no EL1 to run at,
and an `arch/arm64` kernel has no CPU engine in its path.

## The HVF runtime is new

The HVF mode needs four components this repository does not have.

**A virtual machine.** `hv_vm_create`, one `hv_vcpu_run` loop per vCPU, and
the exit handling for PSCI, MMIO, WFE/WFI and the system registers. The
reference implementations are crosvm's
[macOS/aarch64 port](https://github.com/ericcurtin/crosvm/pull/1) and
[libkrun's HVF backend](https://github.com/libkrun/libkrun/blob/main/src/hvf/src/lib.rs).

**A virtio transport.** The guest kernel binds virtio-mmio or virtio-pci. No
file under `darwin` names either, and no PCI emulation exists. The transport
is what turns a device's used-ring notification into the interrupt the
hypervisor injects.

**A device tree.** A standard arm64 kernel takes its topology from a
flattened device tree: memory, CPUs, the GIC, and each virtio node. No file
under `darwin` names an FDT.

**A memory model.** Guest RAM is mapped into the virtual machine with
`hv_vm_map`, at 16 KiB granularity, the host page of every Apple product.
`protocol::sharedMemoryMapAlignment` in
`darwin/device/vhost_user/vhost_user_protocol.hpp` is already that value. A
hypervisor guest cannot be sized like a 1536 MiB UML guest on a device whose
process limit ends below that: `hv_vm_map` maps the region whole, and the mode
budgets the guest's size as resident instead of relying on the demand paging a
UML guest gets.

## The HVF runtime is written in Rust

The four components above are one Rust program, `hvf-vmm`. The device layer
stays C++, and the two meet at the standard vhost-user protocol over a Unix
socket, never at a shared C++ type. The C symbols that cross that seam are
the four `darwin_uml_net_*` imports and the exported `uml_hvf_vmm_*` entry
points. All are `extern "C"` declarations in a header, not C++ types.
`net-sys` holds the four imports and `vmm-ffi` holds the exported entry
points, which keeps one dependency direction per crate: `vmm` depends on
`hvf-sys` and `net-sys`, and `vmm-ffi` depends on `vmm`. The listening
transport's call into
`VhostUserServer::runConnected` is not one of them: that is a C++ member
function, and the listener that calls it is C++ that joins the same archive.

The VMM owns the address translation, the exit loop, the interrupt routing
and the guest's vhost-user front-end. Two crates provide the data structures:
[`vm-fdt`](https://github.com/rust-vmm/vm-fdt) for the device tree and
[`vm-memory`](https://github.com/rust-vmm/vm-memory) for guest RAM. The
vhost-user message layer is this project's own, because
[`vhost 0.18.1`](https://github.com/rust-vmm/vhost) depends unconditionally
on a Linux-only `EventFd` and therefore cannot compile for a Darwin target;
[`HVF_PLAN.md`](HVF_PLAN.md#c-rust-workspace-and-its-checks) names the
lines. Descriptor passing comes from `vmm_sys_util::sock_ctrl_msg`, which
does carry a Darwin branch. The `Hypervisor.framework` bindings are this
project's own; the iOS framework is the hand-decompiled one, not the macOS
dylib.

The guest kernel is a standard `arch/arm64` kernel built from an upstream tag
with no patch of this project's applied. `kernel/hvf-6.18/` carries an empty
patch series whose tree is the upstream tree, a configuration fragment, and
the accepted artifact. The build runs on a Linux host that cross-compiles for
`arm64`; the Darwin host-tool adaptations under `kernel/common/patches` exist
for a macOS host and are not used. The line is `6.18`, the same line the UML
mode builds, so one release series covers both artifacts.

Three crates hold `unsafe`, and each owns one boundary. `hvf-sys`
owns the `hv_*` declarations and exposes safe `Vm`, `Vcpu` and `VcpuExit`
types over them. It also wraps the Darwin calls the run loop makes:
`mach_absolute_time`, `mach_timebase_info`,
`pthread_cond_timedwait_relative_np`, the `kqueue`/`kevent` pair,
`vm_remap` and `fcntl`. `vmm` therefore names no raw descriptor and no
Mach or pthread entry point.
`net-sys` owns the `darwin_uml_net_open`,
`darwin_uml_net_irq_fd`, `darwin_uml_net_read` and `darwin_uml_net_write`
imports. `vmm-ffi` owns the exported `uml_hvf_vmm_*` entry points. `vmm` and
`vmm-cli` declare `#![forbid(unsafe_code)]` and reach those symbols through
the safe wrappers the crates expose. Guest RAM is allocated with
`GuestMemoryMmap::from_ranges`, a safe function that builds each region
through `MmapRegionBuilder::new`; `MmapRegion::from_range` exists only under
the `xen` feature and is not used. `cargo clippy -- -D
clippy::undocumented_unsafe_blocks`
requires a `// SAFETY:` line above every remaining `unsafe` block.

The device servers are unchanged. `VhostUserServer::runConnected` already
takes a connected descriptor, so a listening transport accepts the connection
and hands it over, and the existing nine devices serve it. The Rust program
holds no `VhostUserDevice` and no `uml::` type.

Build and layout, as the target contract (HVF_PLAN groups A to C produce it):

- The workspace is `darwin/vmm/`, one Cargo workspace whose crates keep the
  edges `vmm -> hvf-sys`, `vmm -> net-sys` and `vmm-ffi -> vmm`. Its archive
  product is
  a static library merged into the emulator archive as carried objects, the
  way `darwin/emulator/CMakeLists.txt` already carries `uml_memory_heap`.
  `scripts/build-xcframework.sh` builds it for `macos`, `ios` and
  `ios-simulator`, all arm64, before the archive is verified. Its binary
  product is `vmm-cli`, the standalone VMM process that H3 launches and the
  `check-hvf` tests run.
- The library exports a C ABI declared in `darwin/vmm/include/uml_hvf_vmm.h`
  under a `uml_hvf_vmm_` prefix. `scripts/check-public-api.py` checks that
  ABI once A7 extends it: today `:29` holds one `OWNED_PREFIX`, `:133` selects
  which `nm` lines count as definitions by that one prefix, `:135` prefixes
  every declared name with one `_`, and `:149` takes one `--headers`
  directory, so A7 replaces the constant with a prefix table keyed by header
  directory and makes the option repeatable.
- The Rust workspace is covered by `cargo fmt --check`, `cargo clippy
  -- -D warnings` in `check-unit`, and `cargo test` for the parts that do not
  need a hypervisor. The VMM's own integration tests run under the `check-hvf`
  workflow on a host that answers `hv_vm_create`.
- `Cargo.lock` is committed. Dependency updates are their own change.

## The seam between the modes

The device layer is shared, and the seam is the standard vhost-user protocol,
not this project's invention.
`darwin/device/vhost_user/vhost_user_protocol.hpp` states
`vhostUserVersion = 1` and the request set a front-end sends.
Each of the nine `VhostUserDevice` subclasses under `darwin/device` (sound,
battery, camera, console, GNSS, input, video, video encoder, vsock) serves a
virtio device whose guest driver is the same in both kernels. The GPU's
`GpuVhostUserDevice` (`darwin/device/gpu/gpu_vhost_user_server.cpp`) serves
the standard virtio-gpu command set.

The guest's virtio driver is the front-end and `VhostUserServer` is the
backend. Two transports carry the guest end of the connection:

- The in-process transport, `InProcessVhostUserService`, gives the UML
  guest's kernel one end of a `socketpair`, named on the kernel command line
  by `virtio_uml.device=<connection>:<id>`.
- The HVF mode needs a listening transport. It accepts a Unix socket
  connection and hands the connected descriptor to
  `VhostUserServer::runConnected`, so a guest whose kernel has a standard
  virtio transport reaches the same backend.

A device reaches guest memory through the transport's mapping table
(`VhostUserServer::translate`), never through the guest page tables. A VMM
that publishes its guest RAM to the backend through that table needs no
device change.

Block storage and networking are not on this seam. A UML guest's disks are
`ubd` devices (`kernel/common/README.md`, "Block devices and filesystems"),
served by an exit call rather than a virtio queue, and the macOS launcher's
`ubd0c=`/`root=/dev/ubda` arguments are the UML form. A standard arm64
kernel binds virtio-blk instead, so the storage path is new code in the HVF
mode. The disk layout and GPT work in `darwin/device/block` do not depend on
the transport and are shared; `darwin/device/block/ubd_path.hpp` stays with
the UML mode, which keeps `ubd`.

## Graphics is the constraint that decides the mode

[`graphics.md`](graphics.md) states the one rendering path every product
uses: guest Mesa reaches virglrenderer, which reaches Mesa Zink over the
KosmicKrisp Vulkan driver, which needs Metal 4. Every product builds at the
deployment floor `cmake/toolchains/Apple.cmake` sets for its platform: 27.0
on macOS, 26.0 on the iOS device and the iOS Simulator, and 16.0 for the HVF
product.

An iPad on iPadOS 16.0 through 16.3.1 has no Metal 4, so it has no
KosmicKrisp, so the graphics stack this project maintains cannot run there.
A device in that position runs the UML mode without the graphics stack, or
the HVF mode with a virtio-gpu device whose 3-D context the host cannot
create. Neither mode gives that device the GPU path a device on 26.0 has.

Making the HVF mode useful on 16.0 through 16.3.1 therefore means a host GL
provider the deployment floor admits.
[`graphics.md`](graphics.md#no-host-gl-provider-reaches-the-guests-floor)
records why none of the candidates reaches the guest's floor today, so the
graphics stack on such a device stays unwritten.

## The version boundary

`Hypervisor.framework` is present in the iOS and iPadOS kernel through
16.3.1, and Apple removed it in 16.4. On M1 and M2 iPads the kernel carries
the hypervisor Mach trap through 16.3.1, and a process holding
`com.apple.private.hypervisor` reaches it; the userspace framework is not
shipped, so it comes from the hand-decompiled
[utmapp/Hypervisor](https://github.com/utmapp/Hypervisor), whose PR #3 added
the XNU 22 (iOS 16) offsets and was tested on an M1 iPad Pro on 16.1.1.

The entitlement is a signing input, not a runtime switch. The HVF archive
signs with the entitlements file that carries the key, and the default
archive keeps the two keys every product already signs with. `HVF_PLAN.md`
K2 states the override and the place that records it.

The mode check is a runtime call, not a build variant. `hv_vm_create`
answers `HV_UNSUPPORTED` (`0xfae9400f`) where the kernel has no hypervisor,
and `HV_DENIED` (`0xfae94007`) where the entitlement is missing. A launch
that names the HVF mode on a host that answers either is refused before it
maps anything, and the refusal names the answer.

`IPHONEOS_DEPLOYMENT_TARGET` is a separate constraint. It is the platform
floor `cmake/toolchains/Apple.cmake` enforces, which refuses any other value.
The HVF product builds at the `ios-16` platform value the plan adds, whose
floor is 16.0, so one binary loads on every 16.x release and the mode reaches
the oldest one. The UML product keeps its 26.0 floor.

## Acceptance

A mode is complete when a guest of that mode reaches a shell and uses every
device the mode offers.

- **UML mode**: the current state. `check-unit`, `check-integration` and the
  graphics workflows in [`testing.md`](testing.md) are its evidence.
- **HVF mode**: a standard `arch/arm64` kernel boots to init on an iPad on
  iPadOS 16.0 through 16.3.1, binds its virtio-blk root and its virtio
  console, and reaches a shell. The remaining eight devices follow, each when
  its transport path is exercised end to end. The GPU is absent on this
  product, for the reason the graphics section states.

Every guest illegal-instruction failure stays a correctness blocker in both
modes. The UML mode's rule is in [`../AGENTS.md`](../AGENTS.md); the HVF
mode inherits it, because a missing instruction in an `arch/arm64` guest is
the same class of defect.

## Out of scope

- Running an `arch/um` kernel at EL1, or an `arch/arm64` kernel inside this
  process. Neither kernel artifact boots the other mode.
- A second host graphics backend, until [`graphics.md`](graphics.md) states
  one.
- Emulating a hypervisor for a device that has none. A device on 16.4 or
  later runs the UML mode.
- Submitting the maintained kernel changes upstream.
