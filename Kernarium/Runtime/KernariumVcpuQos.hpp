// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include "platform/background_figures.hpp"

#include <mach/mach.h>
#include <pthread.h>
#include <pthread/qos.h>

#include <cstring>
#include <mutex>
#include <vector>

namespace kernarium::vcpu {

/* The guest's vCPU carrier threads, which the host names "uml-vcpu-..." when it
 * starts them. */
inline constexpr char carrierPrefix[] = "uml-vcpu-";

/* Calls `change(thread)` for each carrier thread of this process, with its
 * Mach port, and returns how many calls answered true; a negative value when
 * the process's threads could not be listed. A thread that exits meanwhile is
 * one the call may or may not see. */
template <typename Change>
[[nodiscard]] int forEachCarrier(Change&& change)
{
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS)
        return -1;
    int changed = 0;
    for (mach_msg_type_number_t index = 0; index < count; ++index) {
        thread_extended_info_data_t info {};
        mach_msg_type_number_t infoCount = THREAD_EXTENDED_INFO_COUNT;
        if (thread_info(
                threads[index],
                THREAD_EXTENDED_INFO,
                reinterpret_cast<thread_info_t>(&info),
                &infoCount) == KERN_SUCCESS &&
            std::strncmp(info.pth_name, carrierPrefix, sizeof(carrierPrefix) - 1U) == 0 &&
            change(threads[index])) {
            ++changed;
        }
        (void)mach_port_deallocate(mach_task_self(), threads[index]);
    }
    (void)vm_deallocate(
        mach_task_self(),
        reinterpret_cast<vm_address_t>(threads),
        count * sizeof(thread_act_t));
    return changed;
}

/* The user-initiated quality of service for the carriers while the
 * application lifts them for a sound that plays behind its screen. The
 * carriers keep the default quality of service, which the system runs mostly
 * on the efficiency cores while the application is in the background, long
 * enough behind other work to run the sound's ring dry. An override raises a
 * thread's quality of service without touching the one the thread asked for,
 * so ending it gives the thread back exactly what it had.
 *
 * It holds every override it started, in this object and nowhere else, so that
 * nothing outlives a call that ends them: `set(false)` ends them all, those of
 * threads that have gone included, and a `set(true)` that finds some ends them
 * first and raises the threads that exist now. Calls may come from any thread. */
class QosRaise final {
public:
    QosRaise() = default;
    QosRaise(const QosRaise&) = delete;
    QosRaise& operator=(const QosRaise&) = delete;
    ~QosRaise() { (void)set(false); }

    /* Raises the carriers that exist now (true), or ends every raise (false).
     * Returns the number of threads raised, or of overrides ended; a negative
     * value if the threads could not be listed (nothing is raised then). */
    int set(bool raised)
    {
        std::lock_guard lock(mutex_);
        const int ended = endAll();
        if (!raised) {
            ::uml::platform::noteBackgroundRaise(false);
            return ended;
        }
        const int started = forEachCarrier([this](thread_act_t thread) {
            const pthread_t carrier = pthread_from_mach_thread_np(thread);
            if (carrier == nullptr)
                return false;
            const pthread_override_t override =
                pthread_override_qos_class_start_np(carrier, QOS_CLASS_USER_INITIATED, 0);
            if (override == nullptr)
                return false;
            try {
                overrides_.push_back(override);
            } catch (...) {
                (void)pthread_override_qos_class_end_np(override);
                return false;
            }
            return true;
        });
        /* The session record counts the time some thread was raised. */
        ::uml::platform::noteBackgroundRaise(!overrides_.empty());
        return started;
    }

    /* How many overrides stand now. */
    [[nodiscard]] std::size_t raised() const
    {
        std::lock_guard lock(mutex_);
        return overrides_.size();
    }

private:
    int endAll()
    {
        const int ended = static_cast<int>(overrides_.size());
        for (const pthread_override_t override : overrides_)
            (void)pthread_override_qos_class_end_np(override);
        overrides_.clear();
        return ended;
    }

    mutable std::mutex mutex_;
    std::vector<pthread_override_t> overrides_;
};

} // namespace kernarium::vcpu
