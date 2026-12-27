#pragma once
#include "core.hpp"
#include "scheduler.hpp"
#include <algorithm>
#include <chrono>

namespace dldm::cooldown {
// A single request stops retrying beyond Schedule::maxRetrySeconds. Still
// protect the host across restarts, but never trust a delay over one hour.
constexpr int maxSeconds=3600;
constexpr i64 maxDelayMs=1000*maxSeconds+1;
inline int delayMs(int seconds,int minimum) {
    return std::max(minimum,1000*std::clamp(seconds,0,maxSeconds));
}
// Wall-clock deadlines survive worker and CLI restarts. Persist only the
// canonical host, never the request path or a signed query.
inline i64 epochMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::system_clock::now().time_since_epoch()).count();
}
inline i64 remainingMs(i64 until) {
    const auto now=epochMs();
    return until>now&&until<=now+maxDelayMs?until-now:0;
}
inline void ensure(DB& db) {
    db.exec("CREATE TABLE IF NOT EXISTS host_cooldowns(host TEXT PRIMARY KEY,until_ms INTEGER NOT NULL) WITHOUT ROWID");
}
inline void save(DB& db,const wstring& host,i64 until) {
    // INSERT OR REPLACE works on older Windows SQLite builds too.
    const auto key=utf8(host);
    db.exec("INSERT OR REPLACE INTO host_cooldowns(host,until_ms) "
            "VALUES(?,max(?,coalesce((SELECT until_ms FROM host_cooldowns WHERE host=? AND until_ms<=?),0)))",
            key,until,key,epochMs()+maxDelayMs);
}
} // namespace dldm::cooldown
