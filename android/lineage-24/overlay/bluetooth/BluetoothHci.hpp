// SPDX-License-Identifier: Apache-2.0
//
// android.hardware.bluetooth.IBluetoothHci/default for the guest: the stack's
// HCI packets go to the host application's LE controller over the private
// stream (HostLink) and its events and ACL data come back, in order. The
// stack's callback is called with no lock of the HAL held; the HAL's state is
// the HalCore's.
#pragma once

#include <aidl/android/hardware/bluetooth/BnBluetoothHci.h>
#include <aidl/android/hardware/bluetooth/IBluetoothHciCallbacks.h>

#include <memory>
#include <mutex>
#include <span>
#include <vector>

#include "HostLink.hpp"

namespace andarium::bluetooth {
class BluetoothHci final : public aidl::android::hardware::bluetooth::BnBluetoothHci, private StackPort {
public:
    BluetoothHci();

    // Starts the link. Called once, after the object is held by a shared pointer.
    void start();

    ndk::ScopedAStatus initialize(
        const std::shared_ptr<aidl::android::hardware::bluetooth::IBluetoothHciCallbacks>& callback) override;
    ndk::ScopedAStatus close() override;
    ndk::ScopedAStatus sendHciCommand(const std::vector<uint8_t>& command) override;
    ndk::ScopedAStatus sendAclData(const std::vector<uint8_t>& data) override;
    ndk::ScopedAStatus sendScoData(const std::vector<uint8_t>& data) override;
    ndk::ScopedAStatus sendIsoData(const std::vector<uint8_t>& data) override;

    // The stack's process died (its callback binder is gone).
    void callback_died();

private:
    void init_complete(InitStatus status) override;
    void event(std::span<const uint8_t> packet) override;
    void acl(std::span<const uint8_t> packet) override;

    std::shared_ptr<aidl::android::hardware::bluetooth::IBluetoothHciCallbacks> callback_copy();
    void forget_callback();

    HostLink link_;
    // Serializes initialize, close and the stack's death: one stack at a time
    // is opened or closed. Never held by a call that the host's stream makes.
    std::mutex lifecycle_mutex_;
    // Guards callback_ alone, for a moment, and is never held across a call.
    std::mutex mutex_;
    std::shared_ptr<aidl::android::hardware::bluetooth::IBluetoothHciCallbacks> callback_;
    ndk::ScopedAIBinder_DeathRecipient death_recipient_;
};
}  // namespace andarium::bluetooth
