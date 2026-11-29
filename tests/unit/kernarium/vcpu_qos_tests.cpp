// SPDX-License-Identifier: GPL-2.0-or-later

#include "KernariumVcpuQos.hpp"
#include "platform/background_figures.hpp"
#include "require.hpp"

#include <mach/mach.h>
#include <mach/task_policy.h>
#include <pthread.h>
#include <pthread/qos.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

/* The raise of the vCPU carriers' quality of service: which threads it takes,
 * that the system's own priority query reads it back and reads the old value
 * after the end, and that nothing is left held at the end of a raise, of an
 * object or of a thread that went. The threads here are stand-ins named as the
 * host names a carrier ("uml-vcpu-N-carrier"). */
namespace {

using uml::testing::require;

/* A thread that has a name and waits to be released, as a carrier waits for
 * the guest's work. */
class Worker final {
public:
    explicit Worker(std::string name)
        : name_(std::move(name))
    {
        thread_ = std::thread([this] {
            (void)pthread_setname_np(name_.c_str());
            {
                std::lock_guard lock(mutex_);
                mach_ = pthread_mach_thread_np(pthread_self());
                ready_ = true;
            }
            changed_.notify_all();
            std::unique_lock lock(mutex_);
            changed_.wait(lock, [this] { return released_; });
        });
        std::unique_lock lock(mutex_);
        changed_.wait(lock, [this] { return ready_; });
    }

    Worker(const Worker&) = delete;
    Worker& operator=(const Worker&) = delete;

    ~Worker() { finish(); }

    /* Lets the thread return, and waits until it has. */
    void finish()
    {
        {
            std::lock_guard lock(mutex_);
            released_ = true;
        }
        changed_.notify_all();
        if (thread_.joinable())
            thread_.join();
    }

    /* The base priority the system gives the thread now. */
    [[nodiscard]] int priority() const
    {
        thread_extended_info_data_t info {};
        mach_msg_type_number_t count = THREAD_EXTENDED_INFO_COUNT;
        require(thread_info(mach_, THREAD_EXTENDED_INFO, reinterpret_cast<thread_info_t>(&info), &count) ==
                    KERN_SUCCESS,
            "the thread's priority could not be read");
        return info.pth_priority;
    }

    /* The quality of service the thread asked for, which a raise leaves alone. */
    [[nodiscard]] qos_class_t requested() const
    {
        qos_class_t qos = QOS_CLASS_UNSPECIFIED;
        int relative = 0;
        require(pthread_get_qos_class_np(pthread_from_mach_thread_np(mach_), &qos, &relative) == 0,
            "the thread's quality of service could not be read");
        return qos;
    }

private:
    std::string name_;
    std::thread thread_;
    std::mutex mutex_;
    std::condition_variable changed_;
    bool ready_ = false;
    bool released_ = false;
    mach_port_t mach_ = MACH_PORT_NULL;
};

/* An override shows in a thread's priority only where the application's own
 * role leaves the thread below it: this process takes the role of an
 * application in the background for the test, as the application is while its
 * sound plays, and gives the old one back. */
class BackgroundRole final {
public:
    BackgroundRole()
    {
        mach_msg_type_number_t count = TASK_CATEGORY_POLICY_COUNT;
        boolean_t isDefault = FALSE;
        require(task_policy_get(mach_task_self(), TASK_CATEGORY_POLICY,
                    reinterpret_cast<task_policy_t>(&before_), &count, &isDefault) == KERN_SUCCESS,
            "the process's role could not be read");
        task_category_policy_data_t background {.role = TASK_BACKGROUND_APPLICATION};
        require(task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY,
                    reinterpret_cast<task_policy_t>(&background), TASK_CATEGORY_POLICY_COUNT) == KERN_SUCCESS,
            "the process could not take the background role");
    }

    BackgroundRole(const BackgroundRole&) = delete;
    BackgroundRole& operator=(const BackgroundRole&) = delete;

    ~BackgroundRole()
    {
        (void)task_policy_set(mach_task_self(), TASK_CATEGORY_POLICY,
            reinterpret_cast<task_policy_t>(&before_), TASK_CATEGORY_POLICY_COUNT);
    }

private:
    task_category_policy_data_t before_ {};
};

std::vector<std::unique_ptr<Worker>> carriers(int count)
{
    std::vector<std::unique_ptr<Worker>> workers;
    for (int index = 0; index < count; ++index)
        workers.push_back(std::make_unique<Worker>("uml-vcpu-" + std::to_string(index) + "-carrier"));
    return workers;
}

/* The carriers, and only they, are raised, the system's priority query reads
 * the raise, and the end gives every priority back and leaves the quality of
 * service that the thread asked for as it was. */
void theCarriersAreRaisedAndOnlyThey()
{
    const BackgroundRole role;
    auto workers = carriers(3);
    Worker audio {"uml-audio"};
    Worker unnamed {""};

    const int carrierBefore = workers[0]->priority();
    const int audioBefore = audio.priority();
    const int unnamedBefore = unnamed.priority();
    const qos_class_t asked = workers[0]->requested();
    for (const auto& worker : workers)
        require(worker->priority() == carrierBefore, "the stand-in carriers do not start alike");

    kernarium::vcpu::QosRaise raise;
    require(raise.raised() == 0, "an override stood before any raise");
    require(raise.set(true) == 3, "the raise did not take the three carriers");
    require(raise.raised() == 3, "the raise holds another number of overrides than it raised");
    for (const auto& worker : workers) {
        require(worker->priority() > carrierBefore, "a carrier was not raised");
        require(worker->requested() == asked, "the raise changed the quality of service the carrier asked for");
    }
    require(audio.priority() == audioBefore, "a thread of another name was raised");
    require(unnamed.priority() == unnamedBefore, "a thread of no name was raised");

    require(raise.set(false) == 3, "the end did not end the three overrides");
    require(raise.raised() == 0, "an override stood after its end");
    for (const auto& worker : workers) {
        require(worker->priority() == carrierBefore, "a carrier kept its raise after the end");
        require(worker->requested() == asked, "the end changed the quality of service the carrier asked for");
    }
    require(raise.set(false) == 0, "an end with nothing raised ended something");
}

/* A second raise renews the first: it holds one override for each carrier and
 * not two, and one end ends all of them. */
void aRaiseStandingIsRenewedNotDoubled()
{
    const BackgroundRole role;
    auto workers = carriers(2);
    const int before = workers[0]->priority();

    kernarium::vcpu::QosRaise raise;
    require(raise.set(true) == 2, "the first raise did not take the two carriers");
    require(raise.set(true) == 2, "the second raise did not take the two carriers");
    require(raise.raised() == 2, "a raise standing was doubled by the next");
    require(raise.set(false) == 2, "the end did not end the two overrides");
    for (const auto& worker : workers)
        require(worker->priority() == before, "an override outlived the one end");
}

/* A raise reaches the carriers that exist when it is asked, and the end of it
 * is a call of its own: carriers that came later are not raised by the first
 * call, and those that went leave nothing held. */
void aGuestThatRestartedLeavesNothingHeld()
{
    const BackgroundRole role;
    kernarium::vcpu::QosRaise raise;
    {
        auto old = carriers(2);
        require(raise.set(true) == 2, "the raise did not take the old guest's carriers");
        /* The guest ends: its carriers return, with the raise standing. */
    }
    require(raise.raised() == 2, "the overrides of threads that went were dropped before the end");

    auto restarted = carriers(2);
    const int before = restarted[0]->priority();
    require(restarted[1]->priority() == before, "the new carriers do not start alike");
    require(raise.set(false) == 2, "the end did not end the overrides of the old guest's carriers");
    require(raise.raised() == 0, "an override of the old guest outlived the end");
    for (const auto& worker : restarted)
        require(worker->priority() == before, "the end touched the new guest's carriers");

    /* The new guest's carriers are raised by a raise of their own, and a
     * destroyed object ends it. */
    {
        kernarium::vcpu::QosRaise next;
        require(next.set(true) == 2, "the raise did not take the new guest's carriers");
        for (const auto& worker : restarted)
            require(worker->priority() > before, "a carrier of the new guest was not raised");
    }
    for (const auto& worker : restarted)
        require(worker->priority() == before, "a destroyed raise left a carrier raised");
}

/* The session record's count of the time the carriers were raised: a raise
 * counts while it stands, an end stops it, and a raise of nothing counts
 * nothing. */
void theTimeOfTheRaiseIsCounted()
{
    namespace platform = uml::platform;
    using namespace std::chrono_literals;
    platform::forgetBackgroundFigures();
    {
        kernarium::vcpu::QosRaise none;
        require(none.set(true) == 0, "a raise took a thread with no carrier's name");
        std::this_thread::sleep_for(20ms);
        require(platform::backgroundFigures().raise_ns == 0, "a raise of nothing was counted");
    }
    const BackgroundRole role;
    auto workers = carriers(2);
    kernarium::vcpu::QosRaise raise;
    require(raise.set(true) == 2, "the raise did not take the two carriers");
    std::this_thread::sleep_for(30ms);
    const auto during = platform::backgroundFigures().raise_ns;
    require(during >= 25'000'000ULL && during < 5'000'000'000ULL, "a raise in force was not counted");
    require(raise.set(true) == 2, "the renewed raise did not take the two carriers");
    require(raise.set(false) == 2, "the end did not end the two overrides");
    const auto ended = platform::backgroundFigures().raise_ns;
    require(ended >= during, "the count fell");
    std::this_thread::sleep_for(20ms);
    require(platform::backgroundFigures().raise_ns == ended, "an end went on counting");
    platform::forgetBackgroundFigures();
}

/* No carrier, no raise: the call says zero and holds nothing. */
void noCarriersNoRaise()
{
    Worker audio {"uml-audio"};
    kernarium::vcpu::QosRaise raise;
    require(raise.set(true) == 0, "a raise took a thread with no carrier's name");
    require(raise.raised() == 0, "a raise holds an override with no carrier");
    require(raise.set(false) == 0, "the end of nothing ended something");
}

/* Calls from several threads leave no override held once every one has ended
 * its own, and none of the calls fails. */
void callsFromSeveralThreadsDoNotLeak()
{
    const BackgroundRole role;
    auto workers = carriers(2);
    const int before = workers[0]->priority();
    kernarium::vcpu::QosRaise raise;
    std::atomic<int> failures {0};
    std::vector<std::thread> callers;
    for (int index = 0; index < 4; ++index)
        callers.emplace_back([&] {
            for (int round = 0; round < 200; ++round) {
                if (raise.set(true) != 2)
                    failures.fetch_add(1);
                if (raise.set(false) < 0)
                    failures.fetch_add(1);
            }
        });
    for (auto& caller : callers)
        caller.join();
    require(failures.load() == 0, "a call raced with another and failed");
    require(raise.set(false) >= 0 && raise.raised() == 0, "an override was left held by the racing calls");
    for (const auto& worker : workers)
        require(worker->priority() == before, "a carrier was left raised by the racing calls");
}

}  // namespace

int main()
{
    theCarriersAreRaisedAndOnlyThey();
    aRaiseStandingIsRenewedNotDoubled();
    aGuestThatRestartedLeavesNothingHeld();
    noCarriersNoRaise();
    theTimeOfTheRaiseIsCounted();
    callsFromSeveralThreadsDoNotLeak();
    std::puts("PASS: the vCPU carriers' quality of service is raised and given back, and nothing is left held");
    return EXIT_SUCCESS;
}
