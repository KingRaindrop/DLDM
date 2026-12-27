#pragma once
#include "cooldown.hpp"
#include <algorithm>
#include <chrono>
#include <thread>

namespace dldm {
// Relink and checkpoint migration must enforce the same limits on the
// verification traffic, independently of the transport or transfer state.
class CheckPayload {
    const std::function<i64()> readRate;
    const std::function<void()> admit;
    using Clock=std::chrono::steady_clock;
    Clock::time_point poll{},deadline=Clock::now();
    i64 rate=0;
    i64 charge(unsigned bytes) {
        auto now=Clock::now();
        if(!bytes) deadline=now;
        if(rate) deadline+=std::chrono::microseconds((i64(bytes)*1000000+rate-1)/rate);
        for(;;) {
            if(now>=poll) {
                // Never hold a statement or transaction across a wait. A
                // cancel or rate change must also interrupt a very slow read.
                const auto updated=readRate();
                if(rate!=updated) {
                    if(rate&&updated&&deadline>now) {
                        auto debt=std::chrono::duration<double>(deadline-now)*double(rate)/double(updated);
                        deadline=now+std::chrono::duration_cast<Clock::duration>(debt);
                    } else deadline=now;
                    rate=updated;
                }
                poll=now+std::chrono::milliseconds(200);
            }
            if(!rate||now>=deadline) return rate;
            std::this_thread::sleep_until(std::min(deadline,poll));
            now=Clock::now();
        }
    }
    // Begin with short requests so an immediate cancel or rate edit stays
    // cheap. Then combine up to eight seconds at a time. Earn the excess
    // *before* sending the request: the server can fill TCP buffers instantly,
    // but cumulative traffic never leads the configured rate by over a second.
    int windows=0;
    i64 prepaid=0;
public:
    i64 window(i64 remaining) {
        auto current=charge(0);
        const bool warmup=windows<2;
        if(warmup) ++windows;
        auto previous=Clock::now();
        double credit=double(prepaid); // A rejected range delivered no bytes.
        for(;;) {
            const auto cap=warmup?current:std::max(current,std::min(256*KiB,8*current));
            const auto count=current?std::min(remaining,cap):remaining;
            prepaid=current?std::max<i64>(0,count-current):0;
            if(credit>=prepaid) {
                admit();
                // Refresh on every new request. Multiple migration windows
                // can complete inside the 200 ms body polling interval.
                // Recompute without spending the same credit twice.
                poll={};
                if(charge(0)!=current) {
                    release();
                    current=rate;
                    previous=Clock::now();
                    continue;
                }
                deadline=Clock::now();
                return count;
            }
            const auto wait=std::chrono::duration<double>((prepaid-credit)/current);
            if(prepay) prepay();
            std::this_thread::sleep_until(std::min(poll,previous+std::chrono::ceil<Clock::duration>(wait)));
            const auto now=Clock::now();
            credit+=std::chrono::duration<double>(now-previous).count()*current;
            previous=now;
            current=charge(0);
        }
    }
    void received(unsigned bytes) {
        const auto paid=std::min<i64>(prepaid,bytes);
        prepaid-=paid;
        charge(bytes-unsigned(paid));
    }

    const std::function<bool(const HttpError&)> retry;
    const std::function<void()> release;
    std::function<void()> prepay;
    std::function<void(unsigned)> progress;
    const char* const mismatch;
    CheckPayload(const char* message,std::function<i64()> rate,std::function<void()> begin,
                 std::function<bool(const HttpError&)> backoff,std::function<void()> end=[]{})
        :readRate(std::move(rate)),admit(std::move(begin)),retry(std::move(backoff)),
         release(std::move(end)),mismatch(message) {}
};

// Persist even the last server-imposed delay so other jobs cannot bypass
// an exhausted retry budget. Each subsequent window performs admission anew.
template<class Defer>
bool deferCheck(DB& db,const wstring& host,int& retries,const HttpError& error,Defer defer) {
    if((error.status!=429&&error.status!=503)||host.empty()) return false;
    const auto delay=cooldown::delayMs(error.retryAfterSeconds,400<<std::min(2,retries));
    cooldown::save(db,host,defer(delay));
    notifyWorker();
    return error.retryAfterSeconds<=Schedule::maxRetrySeconds&&retries++<3;
}
} // namespace dldm
