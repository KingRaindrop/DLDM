#pragma once
#include <chrono>
#include <optional>
#include <string>
#include <vector>

namespace dldm {

// A request keeps its original exclusive end. The scheduler can shorten the
// writable interval while it is in flight. Only the owner writes to a lease.
struct Interval {
    long long begin=0, end=0;
    int failures=0;
};
struct Metrics {
    int target=1, active=0, peak=0;
    long long requests=0, splits=0, steals=0, backoffs=0, growths=0;
};
struct Snapshot {
    long long done=0;
    std::string positions;
    Metrics stats;
};

// Serialize schedule operations, but permit disk I/O between reserveWrite and
// advance. Time is explicit so backoff and tail stealing are testable offline.
class Schedule {
public:
    using Time=std::chrono::steady_clock::time_point;
    static constexpr int maxRetrySeconds=120;
    Schedule(long long size,bool ranged,int ceiling,Time now);
    void restore(const std::string& saved,int legacyCount,long long fileLength);
    std::optional<Interval> claim(int index,Time now,bool limited);
    Time nextClaim(Time now,bool limited) const;
    void headers(int index,Time now);
    long long offset(int index) const;
    unsigned writable(int index,unsigned bytes) const;
    unsigned reserveWrite(int index,unsigned bytes);
    bool advance(int index,unsigned bytes);
    void finish(int index,Time now);
    bool reduceForLimit(long long limit);
    void returnRemainder(int index);
    int retry(int index,Time now,int retryAfter);
    void sample(Time now,long long limit);
    Snapshot snapshot() const;
    bool complete() const;
    long long bytes() const { return done; }
    const Metrics& metrics() const { return stats; }
private:
    struct Lane {
        Interval part;
        bool busy=false, received=false, shortened=false;
        long long first=0;
        Time started{};
        unsigned writing=0;
    };
    const long long size;
    const bool ranged;
    const int ceiling;
    std::vector<Lane> lanes;
    std::vector<Interval> pending;
    Metrics stats;
    long long done=0, lastBytes=0;
    Time measured, blockedUntil{}, nextIncrease{};
    double beforeIncrease=0;
    int weakSamples=0;
    long long chunkSize=4*1024*1024;
    void grow(Time now,double baseline);
    Time tailTime(const Lane&) const;
    bool splitTail(int index,Time now,Interval& part);
};
} // namespace dldm
