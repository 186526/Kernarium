// SPDX-License-Identifier: Apache-2.0

#define LOG_TAG "andarium.bluetooth"

#include "BluetoothHci.hpp"

#include <android/binder_auto_utils.h>
#include <log/log.h>

#include <atomic>
#include <utility>

namespace andarium::bluetooth {
using aidl::android::hardware::bluetooth::IBluetoothHciCallbacks;
using aidl::android::hardware::bluetooth::Status;

namespace {
Status status_of(InitStatus status) {
    switch (status) {
        case InitStatus::success: return Status::SUCCESS;
        case InitStatus::already_initialized: return Status::ALREADY_INITIALIZED;
        case InitStatus::unable_to_open_interface: return Status::UNABLE_TO_OPEN_INTERFACE;
        case InitStatus::hardware_initialization_error: return Status::HARDWARE_INITIALIZATION_ERROR;
        case InitStatus::unknown: break;
    }
    return Status::UNKNOWN;
}

// The binder of a stack that died hands this the object it was linked with.
void on_death(void* cookie) { static_cast<BluetoothHci*>(cookie)->callback_died(); }

// The calls the stack makes with a packet that is not worth a log line each
// are counted by the core; these are the ones that say something once.
std::atomic<bool> logged_sco{false};
std::atomic<bool> logged_iso{false};
}  // namespace

BluetoothHci::BluetoothHci()
    : link_(*this), death_recipient_(AIBinder_DeathRecipient_new(on_death)) {}

void BluetoothHci::start() { link_.start(); }

ndk::ScopedAStatus BluetoothHci::initialize(const std::shared_ptr<IBluetoothHciCallbacks>& callback) {
    if (callback == nullptr) {
        ALOGE("initialize without a callback");
        return ndk::ScopedAStatus::fromExceptionCode(EX_ILLEGAL_ARGUMENT);
    }
    std::lock_guard lifecycle(lifecycle_mutex_);
    // The stack that is open keeps its callback: a second one is told so, and
    // is recorded nowhere.
    const bool open = callback_copy() != nullptr;
    InitStatus status = open ? InitStatus::already_initialized : InitStatus::success;
    if (!open) {
        {
            std::lock_guard lock(mutex_);
            callback_ = callback;
        }
        status = link_.initialize();
        if (status == InitStatus::success) {
            // The stack's process dying is the stack closing: the host is told
            // so and starts clean.
            AIBinder_linkToDeath(callback->asBinder().get(), death_recipient_.get(), this);
        } else {
            forget_callback();
        }
    }
    if (status != InitStatus::success) {
        ALOGW("initialize refused: %s", status == InitStatus::already_initialized ? "the HAL is open" : "no link");
        callback->initializationComplete(status_of(status));
    }
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus BluetoothHci::close() {
    std::lock_guard lifecycle(lifecycle_mutex_);
    forget_callback();
    link_.close();
    return ndk::ScopedAStatus::ok();
}

void BluetoothHci::callback_died() {
    ALOGW("the stack's process died");
    std::lock_guard lifecycle(lifecycle_mutex_);
    forget_callback();
    link_.close();
}

void BluetoothHci::forget_callback() {
    std::lock_guard lock(mutex_);
    if (callback_ != nullptr) {
        AIBinder_unlinkToDeath(callback_->asBinder().get(), death_recipient_.get(), this);
        callback_.reset();
    }
}

// Every call that sends something to the host answers the stack at once: what
// the host cannot take is dropped by the core and counted, as a controller
// that is not there would drop it.
ndk::ScopedAStatus BluetoothHci::sendHciCommand(const std::vector<uint8_t>& command) {
    link_.command(command);
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus BluetoothHci::sendAclData(const std::vector<uint8_t>& data) {
    link_.acl(data);
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus BluetoothHci::sendScoData(const std::vector<uint8_t>&) {
    if (!logged_sco.exchange(true)) ALOGW("SCO data is not carried: the controller has no SCO");
    return ndk::ScopedAStatus::ok();
}

ndk::ScopedAStatus BluetoothHci::sendIsoData(const std::vector<uint8_t>&) {
    if (!logged_iso.exchange(true)) ALOGW("ISO data is not carried: the controller has no ISO");
    return ndk::ScopedAStatus::ok();
}

std::shared_ptr<IBluetoothHciCallbacks> BluetoothHci::callback_copy() {
    std::lock_guard lock(mutex_);
    return callback_;
}

void BluetoothHci::init_complete(InitStatus status) {
    const auto callback = callback_copy();
    if (callback == nullptr) return;
    callback->initializationComplete(status_of(status));
    // A failed initialization leaves no stack open: the next initialize is a
    // new one.
    if (status != InitStatus::success) forget_callback();
}

void BluetoothHci::event(std::span<const uint8_t> packet) {
    if (const auto callback = callback_copy()) {
        callback->hciEventReceived(std::vector<uint8_t>(packet.begin(), packet.end()));
    }
}

void BluetoothHci::acl(std::span<const uint8_t> packet) {
    if (const auto callback = callback_copy()) {
        callback->aclDataReceived(std::vector<uint8_t>(packet.begin(), packet.end()));
    }
}
}  // namespace andarium::bluetooth
