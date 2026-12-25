#pragma once

#include <windows.h>
#include <chrono>
#include <mutex>
#include <system_error>

namespace dldm {

// MinGW's POSIX threading runtime allocates kernel objects for contended
// mutexes and condition variables. The Windows equivalents have no persistent
// handles, even when a transfer retains several dormant lanes for reuse.
class TransferMutex {
    friend class TransferCondition;
    SRWLOCK value = SRWLOCK_INIT;
public:
    TransferMutex() = default;
    TransferMutex(const TransferMutex&) = delete;
    TransferMutex& operator=(const TransferMutex&) = delete;
    void lock() noexcept { AcquireSRWLockExclusive(&value); }
    bool try_lock() noexcept { return TryAcquireSRWLockExclusive(&value) != FALSE; }
    void unlock() noexcept { ReleaseSRWLockExclusive(&value); }
};

class TransferCondition {
    using Lock = std::unique_lock<TransferMutex>;
    using Clock = std::chrono::steady_clock;
    CONDITION_VARIABLE value = CONDITION_VARIABLE_INIT;

    void sleep(Lock& lock, DWORD timeout) {
        // Windows atomically releases the exclusive lock and reacquires it
        // before returning. The C++ unique_lock retains ownership throughout.
        if (!SleepConditionVariableSRW(&value, &lock.mutex()->value, timeout, 0)) {
            const DWORD code = GetLastError();
            if (code != ERROR_TIMEOUT)
                throw std::system_error(int(code), std::system_category(), "Wait for transfer");
        }
    }
public:
    TransferCondition() = default;
    TransferCondition(const TransferCondition&) = delete;
    TransferCondition& operator=(const TransferCondition&) = delete;
    void notify_one() noexcept { WakeConditionVariable(&value); }
    void notify_all() noexcept { WakeAllConditionVariable(&value); }

    template<class Predicate>
    void wait(Lock& lock, Predicate ready) {
        while (!ready()) sleep(lock, INFINITE);
    }
    template<class Rep, class Period>
    void wait_for(Lock& lock, std::chrono::duration<Rep, Period> delay) {
        // Round up to avoid spinning on the last fraction of a millisecond.
        const auto ms = std::chrono::ceil<std::chrono::milliseconds>(delay).count();
        if (ms > 0) sleep(lock, ms >= INFINITE ? INFINITE - 1 : DWORD(ms));
    }
    template<class Predicate>
    void wait_until(Lock& lock, Clock::time_point deadline, Predicate ready) {
        while (!ready()) {
            const auto now = Clock::now();
            if (now >= deadline) return;
            wait_for(lock, deadline - now);
        }
    }
};
} // namespace dldm
