# Stylus input plan

The touchscreen reports one tool, `MT_TOOL_FINGER`, and three values per
contact: slot, position and whether it is down. An Apple Pencil therefore
arrives as a finger, and its pressure and identity are dropped at the first
hop. This document states the work that makes a Pencil a stylus to the guest.
Every item is one checkbox, names the file it produces, and ends with the
command that decides it is done. An item that lands is deleted from this file;
the result is stated in the owning document instead.

The layer is shared by both modes. A pen contact is a virtio-input report, so
the UML mode and the HVF mode carry it the same way, and nothing here waits for
the HVF runtime.

Source references below are to LineageOS 24 (`android_frameworks_native`,
`lineage-24.0`), the revision this project's Android product is built from, and
to Linux `v6.18`.

What the guest can and cannot receive:

- **Identity and pressure**: supported. Linux transmits an `EV_ABS` bitmap
  whole (`drivers/virtio/virtio_input.c:290-291`) and calls
  `input_set_abs_params` for every advertised axis (`:303-308`), so an added
  axis needs no kernel change. Android maps `MT_TOOL_PEN` to
  `ToolType::STYLUS` (`MultiTouchMotionAccumulator.cpp:163-164`) and
  calibrates pressure as `PHYSICAL` when the device has the axis
  (`TouchInputMapper.cpp:1157-1159`), scaled by `1.0f / maxValue` (`:660`).
- **Tilt**: not supported. The multi-touch path writes `tiltX` and `tiltY` as
  zeros (`MultiTouchInputMapper.cpp:106-107`); only the single-touch
  accumulator reads `ABS_TILT_X`/`ABS_TILT_Y`
  (`SingleTouchMotionAccumulator.cpp:34-35`). An `ABS_MT_ORIENTATION` axis
  would reach `AMOTION_EVENT_AXIS_ORIENTATION` as a direction angle, which is
  the contact's long axis, not the pen's angle to the screen.
- **Hover**: not part of this plan.

The order:

- `A1` before `A2` and `A3`.
- `A2`, `A3` before `A4` and `B2`.
- `B1` before `B2`, and `B2` before every item of group `C`. `B1` and `B3`
  land in one change: both add a field to the same table and share the bump
  to version 58, so a tree carrying one without the other has no version of
  its own.
- `A5` before `A6`, and `A6` before `B3` and `C3`: the device report and its
  runtime entry point exist before the host sends one.
- `B3` before `C3`, and `C3` needs `B2`'s loader forwarder for the same
  reason.

## A. The device layer's pen report

`darwin/device/input/virtio` builds every report the guest reads, so the three
values become tool, pressure and the existing position.

- [ ] A1. `darwin/device/input/virtio/protocol.hpp` gains
      `absoluteMtPressure = 0x3a` beside the other `EV_ABS` codes (`:43-47`)
      and `toolTypePen = 1` beside `toolTypeFinger` and `toolTypePalm`
      (`:51-52`), and gains `stylusPressureMaximum` beside
      `touchscreenAbsoluteMaximum` (`:80`). The tool-type maximum the device
      answers stays `toolTypePalm` (`virtio_input_device.cpp:804`), which
      already covers `toolTypePen`; no other constant moves.
      Verify: `ctest --test-dir .build/presets/macos-unit
      -R '^virtio-input-protocol$' --output-on-failure`.

- [ ] A2. `darwin/device/input/virtio/touchscreen.hpp` and `touchscreen.cpp`
      keep a contact's tool type and pressure. `touch()` keeps its signature and
      reports a finger at `stylusPressureMaximum`; a second entry reports a pen
      contact, which sets `MT_TOOL_PEN` before the tracking ID as the finger
      path already does (`touchscreen.cpp:66-76`), and every report of a
      pressed contact carries `ABS_MT_PRESSURE`. A pen's pressure is clamped to
      at least one, because Android reads a pressure of zero as a hovering
      pointer (`MultiTouchInputMapper.cpp:132-134`) and would not deliver the
      contact at all. A lift and a cancel carry no pressure event: neither
      path gains one, so a cancel stays at the event count it has today. A
      finger press of a new contact grows from nine to
      ten with the pressure event, and a lift at a new point grows from
      thirteen to fourteen: its first sub-report is a press report and carries
      the event too. A pen press reports ten events, the same as a finger's,
      because the only difference is the tool type's value. Every sequence
      stays inside the sixteen the buffer holds (`touchscreen.hpp:17`). The
      comment above `events` states the new longest sequence.
      Verify: `ctest --test-dir .build/presets/macos-unit
      -R '^virtio-input-protocol$' --output-on-failure`, whose
      `aReportFitsItsBuffer` (`virtio_input_tests.cpp:532`) gains a pen press
      of ten events, a pen lift of fourteen, a pen press whose force is zero,
      and moves its finger expectations from nine and thirteen to ten and
      fourteen.

- [ ] A3. `darwin/device/input/virtio/virtio_input_device.cpp` advertises the
      axis: `touchscreenEventBits` sets `absoluteMtPressure` in the `EV_ABS`
      bitmap (`:635-648`), and the touchscreen branch of `configAbsoluteInfo`
      answers its range (`:788-808`). Every press and every move of a finger
      reports the maximum, for the reason A2 gives.
      `darwin/device/input/README.md` states the pen in the touchscreen row and
      the pressure axis beside the contact axes, and keeps the rule that a
      device's identity and bitmaps only ever gain.
      Verify: `ctest --test-dir .build/presets/macos-unit
      -R '^virtio-input-protocol$' --output-on-failure`, whose bitmap check
      (`virtio_input_tests.cpp:76-83`) gains the new bit and whose
      `configAbsoluteInfo` check answers `stylusPressureMaximum`.

- [ ] A4. `tests/integration/input/touchscreen_reports.cpp` gains a pen
      sequence, so the guest probe builds a device with the pressure axis and
      replays the reports. `tests/integration/input/touch_cancel_probe.py`
      keeps its assertions unchanged: it sets one `UI_ABS_SETUP` per axis the
      device description lists (`:108-117`), and its tool-type check (`:277`)
      still reads `0..MT_TOOL_PALM`.
      Verify: `ctest --test-dir .build/presets/macos-integration
      -R '^guest-touch-cancel$' --output-on-failure`.

- [ ] A5. `darwin/device/input/virtio/protocol.hpp` gains `buttonStylus =
      0x14b` and `buttonStylus2 = 0x14c` beside `buttonTouch` (`:55`), and
      gains no second pen tool type: A1 already adds `toolTypePen`. The
      comment above the two buttons
      states that a stylus button is a key edge and not a contact, and that
      `buttonStylus2` is the only code a pen's own gesture reaches the guest
      through. `touchscreenEventBits` (`virtio_input_device.cpp:635-648`) sets
      both bits in the `EV_KEY` bitmap; the touchscreen answers
      `configAbsoluteInfo` for neither, because they are not axes.
      `darwin/device/input/README.md:19` names the two buttons in the
      touchscreen row.
      Verify: `ctest --test-dir .build/presets/macos-unit
      -R '^virtio-input-protocol$' --output-on-failure`, whose bitmap check
      (`virtio_input_tests.cpp:76-83`) gains the two bits.

- [ ] A6. `darwin/device/input/virtio/touchscreen.hpp` and `touchscreen.cpp`
      gain `stylusButton(std::uint32_t slot, std::uint16_t code, bool
      pressed)`, which reports one `EV_KEY` edge for a contact's button at the
      contact's current position. The report carries `BTN_TOUCH` unchanged and
      no `MT_*` event: Android's input reader derives a button edge from a
      change in the button state it accumulates
      (`TouchButtonAccumulator.cpp:35-40`), and emits it as
      `AMOTION_EVENT_ACTION_BUTTON_PRESS` or `_RELEASE` against the pointer
      that is already down (`TouchInputMapper.cpp:2005-2020`). That dispatch
      names its pointer with `findActiveIdBits`, which returns the touching
      bits when any contact is down and the hovering bits otherwise; with
      neither, `dispatchMotion` asserts a non-zero pointer count. A report
      therefore requires a contact that is down, and one for any other slot is
      ignored: a pen tap that reaches the guest is the double tap a person
      makes while the nib is on the display. A press and a release are two
      calls, because the reader compares consecutive reports' button states and
      one report holding both edges has no change between them. Each report is
      four events: `BTN_TOUCH`, the slot, the button edge, and `SYN_REPORT`.
      Verify: the same test's `aReportFitsItsBuffer` (`:532`) covers the
      four-event report and asserts a report for a slot that is not down is
      empty.

## B. The public runtime API

The table is versioned by `KERNARIUM_RUNTIME_API_VERSION`
(`Kernarium/Runtime/KernariumRuntime.h:16`, today `57U`) and the loader takes
that number and nothing else (`GuestHost/Sources/KernariumRuntimeLoader.mm:445-505`),
so a pen entry point is a new table field and a new version. Three places carry
the field and change together: the declaration (`KernariumRuntime.h:1503-1564`),
the one aggregate initializer that fills the published table
(`KernariumRuntime.mm:3858-3911`), and the loader's check
(`KernariumRuntimeLoader.mm:445-505`).

- [ ] B1. `Kernarium/Runtime/KernariumRuntime.h` declares
      `kernarium_runtime_send_stylus_function`, appends `send_stylus` to
      `kernarium_runtime_api` (`:1503-1564`), sets
      `KERNARIUM_RUNTIME_API_VERSION` to `58`, and records the change in the
      version comment (`:8-16`). `KERNARIUM_RUNTIME_STYLUS_PRESSURE_MAXIMUM`
      joins the touch constants beside `KERNARIUM_RUNTIME_TOUCH_MAXIMUM`
      (`:52-55`). The declaration states that pressure is the pen's value on
      that range and at least one, that a slot is the same slot `send_touch`
      uses, and that a slot's tool type does not change while it is down.
      Verify: `ctest --test-dir .build/presets/macos-unit
      -R '^kernarium-loader-api-table$' --output-on-failure`.

- [ ] B2. `Kernarium/Runtime/KernariumRuntime.mm` implements the entry point
      beside `runtimeSendTouch` (`:3127-3138`), pairs the range with the
      device's by `static_assert` beside the existing touch ones
      (`:3108-3114`), and sets `.send_stylus` in the aggregate initializer
      (`:3858-3911`) without which the loader refuses the whole table.
      `GuestHost/Sources/KernariumRuntimeLoader.h` and
      `KernariumRuntimeLoader.mm` forward it as
      `kernarium_runtime_loader_send_stylus`, with `validApi` (`:445-505`)
      requiring the new pointer.
      Verify: `ctest --test-dir .build/presets/macos-unit
      -R '^kernarium-loader-api-table$|^kernarium-loader-memory-pressure$'
      --output-on-failure`, and a build of the framework that loads, which is
      what catches a missing initializer: the test's `fullTable`
      (`loader_memory_pressure_tests.mm:146-160`) fills every entry itself and
      cannot see the published table.

- [ ] B3. `Kernarium/Runtime/KernariumRuntime.h` declares
      `kernarium_runtime_send_stylus_button_function`, taking a slot, a button
      code and a pressed flag, and appends `send_stylus_button` to
      `kernarium_runtime_api` (`:1503-1564`) beside `cancel_touch` (`:1530`).
      It shares B1's bump to `58`: the version comment (`:8-16`) names both
      entries, because a table with one of them and not the other has no
      version of its own. The button code is the `BTN_STYLUS` or `BTN_STYLUS2`
      value the device header states, and `KERNARIUM_RUNTIME_STYLUS_SECONDARY`
      names the second one beside `KERNARIUM_RUNTIME_TOUCH_MAXIMUM`
      (`:52-55`). The declaration states that the slot is one `send_stylus` or
      `send_touch` has down, that the call adds no movement, that a slot with
      no contact down is ignored, and that a press and its release are two
      calls.
      `KernariumRuntime.mm` implements it beside `runtimeCancelTouch`
      (`:3140-3147`), pairs the constant with the device header by
      `static_assert` beside the touch ones (`:3108-3114`), sets
      `.send_stylus_button` in the aggregate initializer (`:3858-3911`), and
      `GuestHost/Sources/KernariumRuntimeLoader.h` and `.mm` forward it as
      `kernarium_runtime_loader_send_stylus_button`, with `validApi`
      (`:445-505`) requiring the new pointer.
      Verify: `ctest --test-dir .build/presets/macos-unit
      -R '^kernarium-loader-api-table$|^kernarium-loader-memory-pressure$'
      --output-on-failure` after the test's `fullTable` gains the entry, and a
      build of the framework that loads.

## C. The host application

A contact becomes a sample: a point, a tool and a pressure. `GuestInput.swift`
stays free of UIKit and receives the sample from the view; the view is what
reads a `UITouch`.

- [ ] C1. `GuestHost/Sources/GuestInput.swift` makes the sample the unit of a
      contact. `GuestTouchEvent` (`:129-141`) carries the tool and the
      pressure, `GuestTouchGeometry.touchEvent(at:pressed:)` (`:269-286`) takes
      them as parameters, and `GuestTouchPath` (`:357`) keeps the last sample
      so that the release and the cancel it synthesizes (`:471-485`,
      `:498-508`) repeat the contact's own tool. The movement entry points take
      samples rather than bare points, so a coalesced sample carries its own
      force; `GuestTouchSamples.ordered` (`:216-224`) orders samples. Every
      caller that builds an event or a path follows: `AndariumTests` has seven
      constructions and `KernariumTests` thirty-four, and both suites build
      paths and samples as well.
      One sample is one report, and `send_touch` submits each report on its
      own. The queue wakes the guest only when a write takes it from empty to
      non-empty (`darwin/device/input/virtio/virtio_input_device.cpp:249-257`),
      so the samples taken while the guest drains a report cost no second
      notification. Its bound is `maximumQueuedEvents = 4096`
      (`darwin/device/input/virtio/virtio_input_device.cpp:19`), and one
      `InputEvent` is 8 bytes (`darwin/device/input/virtio/protocol.hpp:140-147`),
      far above one frame of 240 Hz sampling, and merging samples would drop
      the pressure and position readings A2 and C2 exist to carry.
      Verify: `xcodebuild test -project Andarium/Andarium.xcodeproj
      -scheme Andarium -destination 'platform=iOS Simulator,name=<simulator>'
      -only-testing:AndariumTests/MultitouchTests`, and the same command with
      `-project Kernarium/Kernarium.xcodeproj -scheme Kernarium
      -only-testing:KernariumTests/KernariumTests`. Both suites today compare
      against `GuestTouchEvent(x:y:pressed:)` from their own geometry
      (`MultitouchTests.swift:34-35`), so they state the new sample explicitly.

- [ ] C2. `GuestHost/Sources/GuestDisplay.swift` reads the tool: `touchesBegan`
      (`:390-406`) and `touchesMoved` (`:408-425`) take `touch.type == .pencil`
      and `force / maximumPossibleForce` as the sample, and `sendTouchEvents`
      (`:512-527`) calls the stylus entry point for a pen contact and
      `kernarium_runtime_loader_send_touch` for a finger. A device or a
      simulator can report `maximumPossibleForce` as zero, so the ratio is
      taken only when that value is positive, clamped to `[0, 1]`, and mapped
      onto `[1, KERNARIUM_RUNTIME_STYLUS_PRESSURE_MAXIMUM]`; a contact with no
      usable force reports the maximum, the same value a finger reports. Both
      applications share these files ([`README.md`](README.md) row
      `GuestHost`), so the Linux product gains the same input.
      Verify: `xcodebuild test -project Andarium/Andarium.xcodeproj
      -scheme Andarium -destination 'platform=iOS Simulator,name=<simulator>'
      -only-testing:AndariumTests/GuestHardwareInputTests`, whose `FakeTouch`
      (`GuestHardwareInputTests.swift:34`) gains `force` and
      `maximumPossibleForce` overrides, and the same run on a device with a
      Pencil through `AndariumUITests`.

- [ ] C3. `GuestHost/Sources/GuestDisplay.swift` registers a
      `UIPencilInteraction` in `installPointerRecognizers` (`:651-676`), the
      one place the view installs its `UIPointerInteraction`, and implements
      `pencilInteraction(_:didReceiveTap:)`. A tap sends
      `kernarium_runtime_loader_send_stylus_button` down and up with
      `KERNARIUM_RUNTIME_STYLUS_SECONDARY` at the slot the pen's current
      contact holds. Gated on A6's contract, the tap reaches the guest only
      while the nib is on the display: a double tap made with the pen lifted
      has no active pointer for Android's `dispatchButtonPress` to name, and
      the call is dropped. The view keeps the pen's slot only for the contact
      it has already reported and does not synthesize a position; a tap with
      no pen contact down sends nothing, and the person sees no response
      until the Hover support this plan excludes makes a lifted pen a contact
      Android can attach a button edge to.
      The two calls are separate events, as A6 requires.
      `UIPencilInteraction.preferredTapAction` is the person's system-wide
      choice for what a double tap does, and the view honours it: `.ignore`
      sends nothing to the guest, and every other value sends the button edge.
      `pencilInteraction(_:didReceiveTap:)` is iOS 17.5, so the method is
      marked `@available(iOS 17.5, *)` and the view implements
      `pencilInteractionDidTap(_:)`, which exists from iOS 12.1 and is
      deprecated at 17.5, for every floor below it. The HVF product builds at
      iPadOS 16.0 (`HVF_PLAN.md` K1 and K5) and compiles this file, so both
      callbacks exist there; Andarium keeps its 26.0 floor and compiles the
      same two.
      Verify: `xcodebuild test -project Andarium/Andarium.xcodeproj
      -scheme Andarium -destination 'platform=iOS Simulator,name=<simulator>'
      -only-testing:AndariumTests/GuestHardwareInputTests`, which gains a tap
      delivered to a stub delegate and asserts one press and one release in
      that order, and the same run on a device with a Pencil 2 through
      `AndariumUITests`.

## Blocked on conditions outside the tree

- The Apple SDK is not available on a Linux host, so every `Verify:` above
  runs on an Apple silicon Mac.
- A Pencil on a device is the only end-to-end evidence that the guest reads a
  stylus. `AndariumTests/MultitouchTests` and `GuestHardwareInputTests` build
  the sample and the report; they do not touch a Pencil.
- A double tap exists only on an Apple Pencil 2 and later. An Apple Pencil 1
  has no gesture to report, and the `UIPencilInteraction` callbacks never
  arrive for one.
- A person who sets double tap to "Ignore" in Settings sends nothing to the
  guest, because C3 honours `UIPencilInteraction.preferredTapAction`.
- Android delivers `BTN_STYLUS2` to an application only while
  `stylusButtonMotionEventsEnabled` is true. `filterButtonState`
  (`TouchInputMapper.cpp:105-111`) drops both stylus button bits when it is
  false, and the constructor sets it true
  (`services/inputflinger/include/InputReaderBase.h:304`). A product that turns
  stylus button reporting off makes the tap invisible to its applications.
- A pen contact that is down is the only context a button edge reaches the
  guest in, for the reason C3 states: a lifted double tap has no active
  pointer for `findActiveIdBits` to name, and `dispatchMotion` asserts against
  an empty set. Supporting a lifted double tap means reporting a hovering pen
  contact, which this plan excludes.
- The deployment floor of the product that compiles this code is 26.0
  (`cmake/toolchains/Apple.cmake:11-22`), and every
  `IPHONEOS_DEPLOYMENT_TARGET` in
  `Kernarium/Kernarium.xcodeproj/project.pbxproj` is that value. The HVF
  product builds the same file at 16.0 (`HVF_PLAN.md` K5), and
  `UITouch.TouchType.pencil` and `force` exist from iOS 9.1 and
  `UIHoverGestureRecognizer` from iOS 13, so only
  `pencilInteraction(_:didReceiveTap:)` at iOS 17.5 is an API the 16.0 build
  cannot call. C3 carries the `@available` branch and the older callback for
  that reason, and both floors are compile-tested.
