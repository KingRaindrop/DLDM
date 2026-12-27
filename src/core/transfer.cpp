#include "core.hpp"
#include "scheduler.hpp"
#include "checkpoint.hpp"
#include "recheck.hpp"
#include "checkpoint_target.hpp"
#include "worker_diagnostics.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <memory>
#include <future>
#include <limits>
#include <map>
#include <mutex>
#include <set>
#include "transfer_sync.hpp"
#include <system_error>
#include <optional>
#include <thread>

namespace dldm {
namespace {
using Clock=std::chrono::steady_clock;
using namespace std::chrono_literals;
using Lock=std::lock_guard<TransferMutex>;

struct DiskFull : Error { DiskFull():Error("Not enough disk space. Free space and resume."){} };
struct Stopped {};
// Hand a throttled probe back to the worker. No partial has been opened at
// this point. Keep its retry budget and actual host even after redirects.
struct DeferredProbe { string host; int attempt; i64 generation; };

// The coordinator owns this connection. A competing writer can cost a
// display sample, never a retry or a five-second pause. Restore the normal
// busy handler before *any* mandatory state read or checkpoint transaction.
template<class Write> bool displayUpdate(DB& db,Write write) {
    struct Restore {
        sqlite3* conn;
        ~Restore() { sqlite3_busy_timeout(conn,DB::busyTimeoutMs); }
    } restore{db.raw()};
    sqlite3_busy_timeout(db.raw(),0);
    try {
        write();
        return true;
    } catch(const DbError& e) {
        if(e.code!=SQLITE_BUSY&&e.code!=SQLITE_LOCKED) throw;
        return false;
    }
}

// Parked jobs keep their file, ranges, retry budget and prepaid bytes.
// Prefer older ready jobs at request boundaries. Never revoke a live HTTP
// response or a write, or block with a slot, statement or plan lock held.
struct JobBudget {
    static constexpr size_t concurrent=3;
    TransferMutex mutex;
    TransferCondition changed;
    size_t free=concurrent;
    using Ticket=unsigned long long;
    static constexpr auto none=std::numeric_limits<Ticket>::max();
    Ticket next=0;
    std::set<Ticket> resuming;
    std::atomic<Ticket> recall{none};
    void update() {
        recall=free<resuming.size()?*resuming.begin():none;
        if(free&&!resuming.empty()) changed.notify_all();
    }
    size_t available() {
        Lock lock(mutex);
        return free>resuming.size()?free-resuming.size():0;
    }
};
struct JobPermit {
    JobBudget& pool;
    HANDLE rescan;
    JobBudget::Ticket ticket=0;
    bool held=false,queued=false;
    JobPermit(JobBudget& pool,HANDLE event):pool(pool),rescan(event) {}
    JobPermit(const JobPermit&)=delete;
    ~JobPermit() { release(); }
    bool reserve() {
        Lock lock(pool.mutex);
        if(pool.free<=pool.resuming.size()) return false;
        ticket=pool.next++;
        --pool.free;
        held=true;
        return true;
    }
    void release() {
        if(!held&&!queued) return;
        Lock lock(pool.mutex);
        if(std::exchange(held,false)) ++pool.free;
        if(std::exchange(queued,false)) pool.resuming.erase(ticket);
        pool.update();
    }
    void park() {
        if(!held&&!queued) return;
        release();
        if(rescan) SetEvent(rescan);
    }
    // Read by the lanes only between requests. The ticket is immutable
    // after reserve(); the coordinator arbitrates under the budget lock.
    bool recalled() const { return ticket>pool.recall.load(std::memory_order_relaxed); }
    bool resumeUntil(Clock::time_point deadline) {
        if(held) return true;
        std::unique_lock lock(pool.mutex);
        if(!queued) {
            pool.resuming.insert(ticket);
            queued=true;
            pool.update();
        }
        auto ready=[&]{ return pool.free&&*pool.resuming.begin()==ticket; };
        pool.changed.wait_until(lock,deadline,ready);
        if(!ready()) return false; // Preserve priority through control/sample ticks.
        pool.resuming.erase(ticket);
        queued=false;
        --pool.free;
        held=true;
        pool.update();
        return true;
    }
};

// Slot release, host cooldown, new work and external queue commands all wake
// the coordinator. Retain notifications received between dispatch and wait.
TransferMutex slotMutex;
constexpr int perHost=16;
struct Notice;
std::vector<Notice*> listeners;
struct Notice {
    TransferCondition ready;
    bool control=false,changed=false;
    wstring waitingOn;
    Notice() {
        Lock lock(slotMutex);
        listeners.push_back(this);
    }
    ~Notice() {
        Lock lock(slotMutex);
        listeners.erase(std::find(listeners.begin(),listeners.end(),this));
    }
    void signal() {
        Lock lock(slotMutex);
        changed=true;
        ready.notify_one();
    }
    bool wait(Clock::time_point until) {
        std::unique_lock lock(slotMutex);
        ready.wait_until(lock,until,[this]{ return control||changed; });
        waitingOn.clear();
        changed=false;
        return std::exchange(control,false);
    }
};
struct HostState {
    int busy=0;
    Clock::time_point until{};
};
std::map<wstring,HostState> slots;
// A separate relink process can publish a new deadline while this worker
// owns the queue. Merge before admitting new requests. Never step SQLite
// with the slot mutex held, or shorten a running monotonic deadline.
void syncCooldowns(DB& db,const wstring& only={}) {
    Query q(db.raw(),only.empty()?"SELECT host,until_ms FROM host_cooldowns":
                                  "SELECT host,until_ms FROM host_cooldowns WHERE host=?");
    if(!only.empty()) q.args(utf8(only));
    while(q.row()) {
        const auto delay=cooldown::remainingMs(q.num(1));
        if(!delay) continue;
        const auto host=wide(q.text(0));
        const auto deadline=Clock::now()+std::chrono::milliseconds(delay);
        Lock lock(slotMutex);
        auto& state=slots[host];
        state.until=std::max(state.until,deadline);
    }
}
// A throttled host may never be contacted again after the last task is
// canceled. Reap its cooldown even when no new request calls release().
bool expireCooldowns(Clock::time_point now) {
    Lock lock(slotMutex);
    bool expired=false;
    for(auto it=slots.begin();it!=slots.end();) {
        if(it->second.until!=Clock::time_point{}&&it->second.until<=now) {
            it->second.until={};
            expired=true;
        }
        if(!it->second.busy && it->second.until<=now) it=slots.erase(it);
        else ++it;
    }
    return expired;
}
struct Slot {
    wstring host;
    bool acquired=false;
    explicit Slot(wstring host):host(std::move(host)) {
        for(auto& c:this->host) if(c>=L'A'&&c<=L'Z') c+=L'a'-L'A';
    }
    Slot(const Slot&)=delete;
    Slot& operator=(const Slot&)=delete;
    Clock::time_point coolingUntil() const {
        Lock lock(slotMutex);
        auto it=slots.find(host);
        return it==slots.end()?Clock::time_point{}:it->second.until;
    }
    bool acquire(Notice& notice,Clock::time_point& deadline) {
        Lock lock(slotMutex);
        auto& state=slots[host];
        if(Clock::now()<state.until) {
            deadline=std::min(deadline,state.until);
            return false;
        }
        if(state.busy>=perHost) {
            notice.waitingOn=host;
            return false;
        }
        ++state.busy;
        acquired=true;
        return true;
    }
    i64 defer(int ms) {
        Lock lock(slotMutex);
        auto& state=slots[host];
        state.until=std::max(state.until,Clock::now()+std::chrono::milliseconds(ms));
        return cooldown::epochMs()+ms;
    }
    bool canContinue(Clock::time_point now) const {
        // Never chain a request past a host cooldown or a queued peer.
        Lock lock(slotMutex);
        if(now<slots.at(host).until) return false;
        for(const auto* n:listeners) if(n->waitingOn==host) return false;
        return true;
    }
    void release() {
        if(!acquired) return;
        Lock lock(slotMutex);
        auto it=slots.find(host);
        if(--it->second.busy==0&&it->second.until==Clock::time_point{}) slots.erase(it);
        acquired=false;
        for(auto* n:listeners) if(n->waitingOn==host) {
            n->waitingOn.clear();
            n->changed=true;
            n->ready.notify_one();
        }
    }
    ~Slot() { release(); }
};

// Small reads on fast links (notably TLS
// records) are coalesced; on slow links aim for <=80ms of pending data.
// WinHTTP reads straight into the unused suffix; libcurl owns its own blocks.
struct Batch {
    static constexpr unsigned smallest=16*KiB;
    // Coalesce pairs of reads into one write on fast capped links.
    // Fix the policy per job so live changes never increase the 1792 KiB
    // staging ceiling (512 + 3*128 + 12*64, or 4*256 + 12*64).
    Batch(int lane,bool bulk,bool wide)
        : largest(lane==0?(wide?512:256)*KiB:lane<4?(bulk?256:128)*KiB:64*KiB) {}
    unsigned largest;
    Clock::time_point lastWait=Clock::now();
    static constexpr unsigned readBlock=256*KiB;
    unsigned target=64*KiB,used=0;
    unsigned readOffset=0;
    std::unique_ptr<char[]> data;
    Clock::time_point began{};
    ReadBuffer next(i64 rate,bool first) {
        if(!data) data.reset(new char[largest]);
        // A larger synchronous WinHTTP request can stall the receive path.
        // Widen only the staging area, preserving the network read ceiling.
        auto bytes=largest-used;
        if(largest>readBlock) {
            // Finish the partial block after the initial 64 KiB read or a
            // resumed suffix. Keep subsequent pairs on 256 KiB boundaries.
            bytes=std::min(bytes,readBlock-readOffset%readBlock);
        }
        // Synchronous WinHTTP can wait for the entire request. Preserve
        // initial progress when a server sends 64 KiB then stalls.
        if(first) bytes=std::min(bytes,64u*1024);
        if(rate>0) bytes=unsigned(std::min<i64>(bytes,std::max<i64>(8*KiB,rate/8)));
        return {data.get()+used,bytes};
    }
    void adapt(Clock::time_point now) {
        const auto elapsed=now-began;
        if(elapsed<16ms) target=std::min(largest,target*2);
        else if(elapsed>=80ms) target=std::max(smallest,target/2);
        began=now;
    }
};

// One coordinator per job. Only the coordinator can access this DB connection.
// The plan mutex protects leases and assignments, not HTTP or disk writes.
class Transfer {
    DB db;
    const string id;
    JobPermit& permit;
    i64 generation=0;
    bool showingWait=false;
    wstring path,temp;
    string key,expectedHash;
    Remote remote;
    Handle file;
    std::optional<Schedule> schedule;
    std::unique_ptr<CheckpointIntegrity> integrity;
    Notice notice;
    TransferCondition rateChanged;
    int capacity=1;
    bool wideBatch=false;
    std::atomic<bool> stopped{false};
    std::atomic<i64> limit{0};
    TransferMutex planMutex,rateMutex;
    Clock::time_point lastToken=Clock::now();
    double credit=0;
    string state() { return db.scalar("SELECT state FROM jobs WHERE id=?",id); }
    void slotMessage(bool waiting) {
        if(showingWait==waiting) return;
        constexpr auto message="Waiting for a download slot";
        int updated=0;
        if(displayUpdate(db,[&]{
            updated=db.exec("UPDATE jobs SET error=? WHERE id=? AND attempt=? AND error=? "
                            "AND state IN ('probing','running')",
                            string(waiting?message:""),id,generation,string(waiting?"":message));
        })&&updated) {
            showingWait=waiting;
            notifyViews();
        }
    }
    template<class Check> bool resumePermit(Check check,Clock::time_point deadline=Clock::time_point::max()) {
        // During an uninterruptible response a lender may still have to
        // wait. Keep controls, speed samples and durable checkpoints live.
        while(!permit.resumeUntil(std::min(deadline,Clock::now()+200ms))) {
            check();
            slotMessage(true);
            if(Clock::now()>=deadline) return false;
        }
        slotMessage(false);
        check();
        return true;
    }
    void checkSpace(const wstring& dir,i64 bytes) {
        ULARGE_INTEGER available{};
        if(bytes>0&&GetDiskFreeSpaceExW(dir.c_str(),&available,nullptr,nullptr)&&
           i64(available.QuadPart)<bytes) throw DiskFull();
    }
    void truncate() {
        LARGE_INTEGER zero{};
        if(!SetFilePointerEx(file,zero,nullptr,FILE_BEGIN)||!SetEndOfFile(file)) osError("Reset temporary file");
    }
    Snapshot snapshot(bool durable) {
        // Preparation and finalization have no live lane threads.
        auto s=schedule->snapshot();
        if(durable&&integrity) integrity->capture(true);
        if(durable&&!FlushFileBuffers(file)) osError("Flush temporary file");
        return s;
    }
    Metrics written{};
    i64 lastDone=-1,lastSpeed=-1;
    Clock::time_point lastReported{};
    bool changed(const Metrics& m) const {
        return m.active!=written.active||m.target!=written.target||m.peak!=written.peak||
               m.requests!=written.requests||m.splits!=written.splits||m.steals!=written.steals||
               m.backoffs!=written.backoffs||m.growths!=written.growths;
    }
    void metrics(const Metrics& m) {
        // Keep the rowid and unique index stable on progress updates. Unlike
        // REPLACE, this does not delete/reinsert the row on each sample.
        if(!db.exec("UPDATE transfer_stats SET target=?,active=?,peak=?,requests=?,splits=?,steals=?,"
                    "backoffs=?,growths=? WHERE id=?",m.target,m.active,m.peak,m.requests,m.splits,
                    m.steals,m.backoffs,m.growths,id))
            db.exec("INSERT INTO transfer_stats(id,target,active,peak,requests,splits,steals,backoffs,growths) "
                    "VALUES(?,?,?,?,?,?,?,?,?)",id,m.target,m.active,m.peak,m.requests,m.splits,
                    m.steals,m.backoffs,m.growths);
        written=m;
    }
    void checkpoint(const Snapshot& s,i64 speed=0,bool durable=true) {
        if(!durable&&!changed(s.stats)) {
            if(lastDone==s.done&&lastSpeed==speed) return;
            // Background progress counters can ride on the next checkpoint.
            // Never postpone durable writes, start/stall transitions or the
            // foreground 1 Hz view. Limit CLI-only staleness to three seconds.
            if(lastSpeed>0&&speed>0&&Clock::now()-lastReported<3s) {
                Handle view(OpenEventW(SYNCHRONIZE,FALSE,queueEventName(L"view").c_str()));
                if(!view&&GetLastError()==ERROR_FILE_NOT_FOUND) return;
            }
        }
        // A simultaneous retry explicitly clears positions. Never resurrect
        // a prior attempt's ranges after that reset or after cancellation.
        Tx tx(db);
        // Publish the live counters and the corresponding progress together.
        // Only flushed snapshots may advance the restart checkpoint.
        int updated=durable?
            db.exec("UPDATE jobs SET done=?,positions=?,speed=CASE WHEN state='running' THEN ? ELSE 0 END "
                    "WHERE id=? AND state IN ('running','paused','queued') AND (positions<>'' OR resumable=0)",
                    s.done,s.positions,speed,id):
            db.exec("UPDATE jobs SET done=?,speed=? WHERE id=? AND state='running'",s.done,speed,id);
        if(updated&&changed(s.stats)) metrics(s.stats);
        if(durable&&updated&&integrity) integrity->save(db,id);
        tx.commit();
        if(durable&&integrity) integrity->committed();
        lastDone=s.done;
        lastSpeed=speed;
        lastReported=Clock::now();
    }
    void prepare(int attempt) {
        string url,oldEffective,oldTag,saved;
        i64 oldSize;
        int requested,oldCount,source;
        bool autoName,oldRanges,republishing;
        {
            Query q(db.raw(),"SELECT secret,path,automatic,requested,rate,sha,source,size,etag,resumable,segments,"
                             "positions,filekey,effective,(publishing=1 AND done=size AND size>0),attempt FROM jobs WHERE id=?");
            q.args(id);
            if(!q.row()) throw Error("Task missing");
            url=q.text(0); path=wide(q.text(1)); autoName=q.num(2)!=0;
            requested=int(q.num(3)); limit=q.num(4); expectedHash=q.text(5); source=int(q.num(6));
            oldSize=q.num(7); oldTag=q.text(8); oldRanges=q.num(9)!=0; oldCount=int(q.num(10));
            saved=q.text(11); key=q.text(12); oldEffective=q.text(13);
            republishing=q.num(14)!=0;
            generation=q.num(15);
        }
        const auto link=readLink(db,url);
        for(;;++attempt) {
            Slot slot(L"");
            auto admit=[&](const wstring& host) {
                // A redirect must not hold a source slot while waiting on
                // its target. Recheck even same-host redirects and retries.
                slot.release();
                slot.host=host;
                auto check=Clock::time_point::max();
                while(!slot.acquire(notice,check)) {
                    if(check!=Clock::time_point::max()) throw DeferredProbe{utf8(host),attempt,generation};
                    notice.wait(Clock::now()+2s);
                    if(state()!="probing") throw Stopped();
                }
                if(state()!="probing") throw Stopped();
            };
            try {
                remote=probe(link.url,source==2,link.proxy,admit);
                break;
            } catch(const HttpError& e) {
                if(!e.retryable) throw;
                const int delay=cooldown::delayMs(e.retryAfterSeconds,400<<std::min(2,attempt));
                const bool exhausted=attempt>=3||e.retryAfterSeconds>Schedule::maxRetrySeconds;
                if(e.status==429||e.status==503) {
                    cooldown::save(db,slot.host,slot.defer(delay));
                    if(exhausted) throw;
                    throw DeferredProbe{utf8(e.host),attempt+1,generation};
                }
                if(exhausted) throw;
                slot.release();
                const auto due=Clock::now()+std::chrono::milliseconds(delay);
                while(Clock::now()<due) {
                    notice.wait(std::min(due,Clock::now()+2s));
                    if(state()!="probing") throw Stopped();
                }
            }
        }
        if(state()!="probing") throw Stopped();
        if(requested<1||requested>16||oldCount<1||oldCount>16) throw InvalidCheckpoint("Invalid concurrency");
        const bool resume=oldRanges&&!saved.empty();
        const bool changed=oldSize!=remote.size||oldTag!=utf8(remote.etag);
        bool compareTarget=false;
        if(resume) {
            constexpr auto change="Source changed or no longer supports ranges. Retry from the start.";
            if(changed||!remote.ranges||oldEffective.empty()) throw InvalidCheckpoint(change);
            const CheckpointTarget previous(oldEffective);
            if(!previous.accepts(remote)) throw InvalidCheckpoint(change);
            compareTarget=previous.needsComparison(remote);
        }
        if(source==2&&changed) throw Error("Browser resource changed. Start a new download.");
        auto dir=path.substr(0,path.find_last_of(L"\\/")+1);
        std::replace(dir.begin(),dir.end(),L'/',L'\\');
        if(autoName&&!remote.filename.empty()&&key.empty()) {
            Tx tx(db);
            // The original name was already validated and reserved at
            // enqueue. A bad server suggestion must not invalidate it.
            bool usable=join(dir,remote.filename).size()<MAX_PATH;
            if(usable) {
                try {
                    safeName(remote.filename);
                    checkDestination(join(dir,remote.filename));
                } catch(const Error&) { usable=false; }
            }
            if(usable) path=choosePath(db,dir,remote.filename,id,path);
            db.exec("UPDATE jobs SET path=?,automatic=0,leafkey=? WHERE id=?",utf8(path),leafKey(path),id);
            tx.commit();
        }
        checkDestination(path);
        // A retry of a verified, complete checkpoint must retain its publish
        // action if the conflict persists. Recheck identity and hashes before
        // trying the same non-overwriting move again.
        if(!(resume&&republishing)&&exists(path))
            throw Error("Destination already exists. Choose another name.");
        const bool fresh=key.empty();
        if(fresh) checkSpace(dir,remote.size);
        temp=partial(path,id,key);
        file.value=CreateFileW(temp.c_str(),GENERIC_READ|GENERIC_WRITE,0,nullptr,
                        key.empty()?CREATE_NEW:OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr);
        if(!file && !key.empty() && GetLastError()==ERROR_FILE_NOT_FOUND) {
            // A missing partial can be recreated only when starting at byte
            // zero. CREATE_NEW also protects a file appearing in the meantime.
            if(resume) throw InvalidCheckpoint("Missing partial file. Retry from the start.");
            file.value=CreateFileW(temp.c_str(),GENERIC_READ|GENERIC_WRITE,0,nullptr,
                                   CREATE_NEW,FILE_FLAG_OPEN_REPARSE_POINT,nullptr);
            key.clear();
        }
        if(!file) osError("Open temporary file");
        string identity=fileId(file);
        if(!key.empty()&&key!=identity) throw InvalidCheckpoint("Temporary file was replaced");
        if(key.empty()) {
            key=identity;
            db.exec("UPDATE jobs SET filekey=? WHERE id=?",key,id);
        }
        if(!resume) truncate();
        capacity=remote.ranges?int(std::min<i64>({requested,perHost,std::max<i64>(1,remote.size/MiB)})):1;
        schedule.emplace(remote.size,remote.ranges,capacity,Clock::now());
        // A supplied full-file SHA-256 is already enforced before publication.
        if(remote.ranges&&expectedHash.empty()) integrity=std::make_unique<CheckpointIntegrity>();
        if(resume) {
            LARGE_INTEGER length{};
            if(!GetFileSizeEx(file,&length)) osError("Read temporary file size");
            try { schedule->restore(saved,oldCount,length.QuadPart); }
            catch(const Error& error) { throw InvalidCheckpoint(error.what()); }
            if(integrity||compareTarget) {
                // Every new request, including retries and disjoint extents,
                // competes for a host slot. No SQLite statement spans a wait.
                Slot slot(remote.host);
                auto readRate=[&]{
                    Query q(db.raw(),"SELECT rate FROM jobs WHERE id=? AND state='probing' AND attempt=?");
                    q.args(id,generation);
                    if(!q.row()) throw Stopped();
                    return q.num(0);
                };
                auto admit=[&]{
                    for(;;) {
                        syncCooldowns(db,remote.host);
                        if(permit.held&&permit.recalled()) permit.park();
                        auto until=Clock::time_point::max();
                        if(!permit.held) {
                            until=slot.coolingUntil();
                            if(until<=Clock::now()) {
                                resumePermit(readRate);
                                until=Clock::time_point::max();
                            }
                        }
                        if(permit.held&&slot.acquire(notice,until)) return;
                        if(until!=Clock::time_point::max()) permit.park();
                        // A granted slot is checked by CheckPayload::window.
                        // While blocked, still observe cancellation each turn.
                        readRate();
                        notice.wait(std::min(until,Clock::now()+1s));
                    }
                };
                int retries=0;
                auto retry=[&](const HttpError& error) {
                    if(!deferCheck(db,remote.host,retries,error,[&](int delay){return slot.defer(delay);}))
                        return false;
                    // A live rate edit can cause the next window to wait for
                    // credit before admission. Yield during this wait too.
                    slot.release();
                    permit.park();
                    return true;
                };
                CheckPayload check{CheckpointIntegrity::invalidData,readRate,admit,retry,[&]{slot.release();}};
                // A peer can receive 429 during the multi-second prepayment
                // loop. Give up only the permit, not the clock or credit.
                check.prepay=[&]{
                    if(permit.held&&(permit.recalled()||slot.coolingUntil()>Clock::now())) permit.park();
                };
                const auto regions=savedRegions(saved,remote.size,oldCount,length.QuadPart);
                // Online revalidation is a distinct phase. Only successful
                // byte comparisons count, never requests, holes or local I/O.
                const auto total=schedule->bytes();
                i64 checked=0;
                Clock::time_point reportAt{};
                check.progress=[&](unsigned bytes) {
                    checked+=bytes;
                    const auto now=Clock::now();
                    if(!total||now<reportAt) return;
                    reportAt=now+500ms;
                    if(displayUpdate(db,[&]{
                        if(!db.exec("INSERT OR REPLACE INTO verification(id,attempt,checked,total) "
                                    "SELECT id,attempt,?,? FROM jobs WHERE id=? AND state='probing' AND attempt=?",
                                    checked,total,id,generation)) throw Stopped();
                    })) notifyViews();
                    else readRate(); // Still require the same state and generation.
                };
                if(integrity) integrity->verify(db,id,file,remote,regions,readRate,check,compareTarget);
                else compareSaved(file,remote,regions,check,CheckScope::migrateTarget);
                // Rechecking has already paid for its own bytes. Do not earn
                // a second allowance for the same interval in throttle().
                if(checked) lastToken=Clock::now();
            }
        }
        auto initial=snapshot(false);
        // Out-of-order writes can already allocate the unwritten gaps in an
        // ordinary file. Do not count that space a second time on resume.
        i64 occupied=initial.done;
        FILE_STANDARD_INFO allocation{};
        if(resume && GetFileInformationByHandleEx(file,FileStandardInfo,&allocation,sizeof(allocation)))
            occupied=std::clamp<i64>(allocation.AllocationSize.QuadPart,initial.done,remote.size);
        if(!fresh) checkSpace(dir,remote.size-occupied);
        Tx tx(db);
        if(!db.exec("UPDATE jobs SET state='running',publishing=0,size=?,host=?,etag=?,resumable=?,segments=?,"
                    "done=?,positions=?,effective=? WHERE id=? AND state='probing'",
            remote.size,utf8(remote.host),utf8(remote.etag),remote.ranges,capacity,initial.done,initial.positions,
            CheckpointTarget::protect(remote),id)) throw Stopped();
        metrics(initial.stats);
        if(integrity) integrity->save(db,id);
        tx.commit();
        if(integrity) integrity->committed();
    }
    // Only the coordinator assigns work and creates threads. Reuse each
    // lane's HTTP and staging resources; unused lanes sleep without a timer.
    struct Lane {
        const int index;
        Slot slot;
        TransferCondition ready;
        std::optional<Interval> request;
        std::thread thread;
        Clock::time_point idleSince{};
        bool retire=false;
        // Coordinator sets this under both locks. The owning lane reads it
        // under rateMutex or planMutex and clears it under planMutex.
        bool yielding=false;
        Lane(int i,const wstring& host):index(i),slot(host) {}
    };
    std::vector<std::unique_ptr<Lane>> workers;
    std::exception_ptr first;

    // A token bucket shared by the task. Wait until this read can be paid
    // for, or until a cancellation or limit update invalidates that deadline.
    unsigned throttle(const Lane& lane,Batch& batch,unsigned bytes) {
        if(!limit) return stopped?0:bytes;
        double paid=0;
        std::unique_lock lock(rateMutex);
        while(!stopped&&!lane.yielding) {
            auto rate=limit.load();
            if(!rate) return bytes;
            // Recompute the slice after a live limit change too. Paying for
            // a prior large read at 1 KiB/s would stall progress for minutes.
            const unsigned slice=unsigned(std::min<i64>(bytes,std::max<i64>(KiB,rate/8)));
            if(paid>=slice) return unsigned(paid);
            auto now=Clock::now();
            credit=std::min(credit+std::chrono::duration<double>(now-lastToken).count()*rate,
                            std::max(65536.,rate*0.25));
            lastToken=now;
            auto taken=std::min(credit,slice-paid);
            paid+=taken;
            credit-=taken;
            if(paid>=slice) return slice;
            // Refill up to 24 ms of credit in one wake on fast capped links.
            // The original rate and burst ceiling still apply. A control
            // signal interrupts the wait regardless of how low the rate is.
            batch.lastWait=now;
            rateChanged.wait_for(lock,std::chrono::duration<double>(std::max(0.024,(slice-paid)/rate)));
        }
        return 0;
    }

    // Pin the bytes until the synchronous positional write returns. A tail
    // split may transfer only the suffix AFTER this write. No file cursor is
    // shared between calls, and the scheduler lock is never held across I/O.
    bool writeChunk(int index,const void* data,unsigned bytes) {
        OVERLAPPED position{};
        i64 offset;
        unsigned n;
        {
            Lock lock(planMutex);
            if(stopped) return false;
            n=schedule->reserveWrite(index,bytes);
            if(!n) return false;
            offset=schedule->offset(index);
            position.Offset=DWORD(offset);
            position.OffsetHigh=DWORD(offset>>32);
        }
        DWORD wrote=0;
        if(!WriteFile(file,data,n,&wrote,&position)) {
            if(GetLastError()==ERROR_DISK_FULL||GetLastError()==ERROR_HANDLE_DISK_FULL) throw DiskFull();
            osError("Write temporary file");
        }
        if(wrote!=n) throw Error("Short write to temporary file");
        bool more,grow;
        {
            std::shared_lock<CheckpointIntegrity::Gate> guard;
            if(integrity) {
                guard=std::shared_lock(integrity->gate);
                integrity->append(index,offset,data,wrote);
            }
            Lock lock(planMutex);
            more=schedule->advance(index,wrote);
            auto previous=schedule->metrics().target;
            schedule->sample(Clock::now(),limit.load());
            grow=previous<schedule->metrics().target;
        }
        if(grow) notice.signal();
        return more;
    }

    bool flushBatch(int index,Batch& batch) {
        if(!batch.used) return true;
        const auto n=std::exchange(batch.used,0u);
        batch.adapt(Clock::now());
        return writeChunk(index,batch.data.get(),n);
    }
    bool consume(const Lane& lane,Batch& batch,const void* data,unsigned bytes) {
        const int index=lane.index;
        auto cursor=static_cast<const char*>(data);
        while(bytes) {
            // Even at very low limits, show useful partial progress and let
            // a pause preserve it instead of waiting for a full network block.
            const unsigned n=throttle(lane,batch,std::min(bytes,batch.largest));
            if(!n) return false;
            const auto now=Clock::now();
            // Coalescing is useful only with spare throughput. If the lane
            // hasn't needed any credit wait for two batch intervals, revert
            // to the normal write size. Change only at an empty boundary:
            // a WinHTTP read may alias the outstanding suffix.
            if(batch.largest>Batch::readBlock&&!batch.used&&now-batch.lastWait>=160ms) {
                batch.largest=Batch::readBlock;
                batch.target=std::min(batch.target,batch.largest);
            }
            if(!batch.used&&(n>=batch.target||now-batch.began>=80ms)) {
                batch.adapt(now);
                if(!writeChunk(index,cursor,n)) return false;
            } else {
                if(!batch.data) batch.data.reset(new char[batch.largest]);
                // A network block may straddle the batch size threshold.
                if(batch.used+n>batch.largest&&!flushBatch(index,batch)) return false;
                // A mid-read rate change may split this block, and the next
                // slice may overlap the start of a freshly flushed buffer.
                auto dest=batch.data.get()+batch.used;
                if(cursor!=dest) std::memmove(dest,cursor,n);
                batch.used+=n;
                if((batch.used>=batch.target||now-batch.began>=80ms)&&!flushBatch(index,batch))
                    return false;
            }
            bytes-=n;
            cursor+=n;
        }
        return true;
    }

    void stop(std::exception_ptr error={}) {
        {
            std::scoped_lock lock(planMutex,rateMutex);
            if(error&&!first) first=error;
            stopped=true;
            for(auto& w:workers) w->ready.notify_one();
        }
        rateChanged.notify_all();
        notice.signal();
    }
    void lane(Lane& w) {
        Batch batch(w.index,!wideBatch&&remote.size>=128*MiB&&limit.load()==0,wideBatch);
        int index=w.index;
        for(;;) {
            Interval request;
            {
                std::unique_lock lock(planMutex);
                w.ready.wait(lock,[&]{ return stopped||w.retire||w.request.has_value(); });
                if(stopped||w.retire) return;
                request=*w.request;
            }
            try {
                batch.readOffset=unsigned(request.begin);
                receive(remote,request.begin,remote.ranges?request.end-1:-1,
                    [&](const void* data,unsigned n) {
                        // Only the low bits are used for alignment.
                        batch.readOffset+=n;
                        return consume(w,batch,data,n);
                    },
                    [&]{
                        Lock lock(planMutex);
                        batch.began=Clock::now();
                        schedule->headers(index,batch.began);
                    },
                    [&,first=true]() mutable { return batch.next(limit.load(),std::exchange(first,false)); });
                if(stopped) return;
                flushBatch(index,batch);
                Lock lock(planMutex);
                if(stopped) return;
                const auto now=Clock::now();
                if(std::exchange(w.yielding,false)) schedule->returnRemainder(index);
                else schedule->finish(index,now);
                // After a downshift return work to the low indices, whose
                // larger staging buffers coalesce fast reads. Otherwise the
                // last auxiliary lane could monopolize a single-stream job.
                const bool limited=limit.load()!=0;
                if(index<schedule->metrics().target&&schedule->nextClaim(now,limited)<=now&&!permit.recalled()&&
                   w.slot.canContinue(now)) {
                    w.request=schedule->claim(index,now,limited);
                    if(w.request) continue;
                }
                w.slot.release();
                w.request.reset();
                w.idleSince=now;
            } catch(const HttpError& e) {
                if(stopped) return;
                if(!e.retryable) throw;
                // A buffered read can finish an already shortened lease
                // even if the superseded remainder of the response failed.
                bool finished=remote.ranges&&!flushBatch(index,batch);
                if(stopped) return;
                if(!remote.ranges) { batch.used=0; truncate(); }
                std::unique_lock lock(planMutex);
                w.yielding=false;
                i64 cooldown=0;
                bool exhausted=false;
                if(finished) schedule->finish(index,Clock::now());
                else {
                    int delay=schedule->retry(index,Clock::now(),e.retryAfterSeconds);
                    exhausted=delay<0;
                    if(e.status==429||e.status==503) {
                        // Even when this lease has spent its retry budget,
                        // the server's last cooldown still binds other jobs.
                        if(exhausted) delay=dldm::cooldown::delayMs(e.retryAfterSeconds,1600);
                        cooldown=w.slot.defer(delay);
                    } else if(exhausted) throw;
                }
                w.slot.release();
                // An exhausted lane must not be assigned again while its
                // coordinator is still being notified of the failure.
                if(!exhausted) w.request.reset();
                w.idleSince=Clock::now();
                lock.unlock();
                if(cooldown) {
                    // A lane must never share the coordinator's connection
                    // or hold the scheduling lock during a SQLite write.
                    DB writer;
                    dldm::cooldown::save(writer,w.slot.host,cooldown);
                }
                if(exhausted) throw;
            }
            notice.signal();
        }
    }
    // Reclaim dormant lane stacks, TLS and staging after a sustained drop
    // in parallelism. Use the existing sample tick, never a lane timer.
    void trimIdle(Clock::time_point now) {
        for(size_t i=1;i<workers.size();++i) {
            auto& w=*workers[i];
            {
                Lock lock(planMutex);
                if(stopped||!w.thread.joinable()||w.request||now-w.idleSince<8s) continue;
                w.retire=true;
                w.ready.notify_one();
            }
            // Only this coordinator assigns or joins a thread. The lane can
            // exit even while another thread is recording an error.
            w.thread.join();
        }
    }
    bool dispatch(Clock::time_point& deadline) {
        std::unique_lock lock(planMutex);
        while(!stopped&&!schedule->complete()) {
            const auto now=Clock::now();
            const bool limited=limit.load()!=0;
            const auto due=schedule->nextClaim(now,limited);
            const bool active=schedule->metrics().active!=0;
            if(due>now) {
                if(!active) permit.park();
                deadline=std::min(deadline,due);
                break;
            }
            // A ready lender takes priority over new leases. Drain all
            // already assigned requests and their paid buffers first.
            if(permit.held&&permit.recalled()) {
                if(active) break;
                permit.park();
            }
            if(!permit.held) {
                const auto until=workers.empty()?Clock::time_point{}:workers.front()->slot.coolingUntil();
                if(until>now) {
                    permit.park();
                    deadline=std::min(deadline,until);
                    break;
                }
                lock.unlock();
                if(!resumePermit([&]{if(!control()) throw Stopped();},deadline)) return true;
                lock.lock();
                continue; // Recompute after a rate edit, pause or new cooldown.
            }
            auto idle=std::find_if(workers.begin(),workers.end(),[](const auto& w){return !w->request;});
            if(idle==workers.end()) {
                if(workers.size()>=size_t(capacity)) throw Error("Transfer lane capacity exceeded");
                workers.push_back(std::make_unique<Lane>(int(workers.size()),remote.host));
                idle=workers.end()-1;
            }
            auto& w=**idle;
            // Acquire the host slot BEFORE shortening another owner's response.
            if(!w.slot.acquire(notice,deadline)) {
                if(!active&&w.slot.coolingUntil()>now) permit.park();
                break;
            }
            w.request=schedule->claim(w.index,now,limited);
            if(!w.request) throw Error("Missing transfer lease");
            w.retire=false;
            if(!w.thread.joinable()) w.thread=std::thread([this,&w] {
                try { lane(w); } catch(...) { stop(std::current_exception()); }
            });
            else w.ready.notify_one();
        }
        return !stopped&&!schedule->complete();
    }
    bool control() {
        if(showingWait&&permit.held) slotMessage(false);
        Query q(db.raw(),"SELECT state,rate FROM jobs WHERE id=? AND attempt=?");
        q.args(id,generation);
        if(!q.row()||q.text(0)!="running") return false;
        if(limit.load()!=q.num(1)) {
            std::scoped_lock lock(planMutex,rateMutex);
            const auto rate=q.num(1);
            limit=rate;
            credit=0;
            lastToken=Clock::now();
            if(schedule->reduceForLimit(rate)) {
                // Prefer an owner that has made progress over one still
                // waiting on headers. Never revoke another lane's write.
                Lane* keep=nullptr;
                for(auto& w:workers) if(w->request&&!w->yielding) {
                    if(!keep) keep=w.get();
                    if(schedule->offset(w->index)>w->request->begin) { keep=w.get(); break; }
                }
                for(auto& w:workers) if(w->request&&w.get()!=keep) w->yielding=true;
            }
            rateChanged.notify_all();
        }
        return true;
    }
    void runLanes() {
        auto previous=snapshot(false).done,flushed=previous;
        auto measured=Clock::now(),durable=measured,check=measured+2s;
        auto nextSample=measured+500ms;
        i64 speed=0;
        try {
            // Probe waits may have consumed the control notification. Read
            // the latest rate and state before the very first data request.
            if(!control()) throw Stopped();
            wideBatch=remote.size>=64*MiB&&limit.load()>=32*MiB;
            workers.reserve(capacity);
            for(;;) {
                // UI samples once a second. Preserve a bounded recovery window
                // on fast links; slow links avoid forcing tiny disk flushes.
                auto deadline=std::min(nextSample,check);
                if(!dispatch(deadline)) break;
                bool command=notice.wait(deadline);
                auto now=Clock::now();
                if(command||now>=check) {
                    if(!control()) { stop(); break; }
                    check=now+2s; // safety net for old clients with no notifications
                }
                if(now>=nextSample) {
                    trimIdle(now);
                    Snapshot s;
                    bool flush;
                    {
                        // Always acquire in the same order as writeChunk. A
                        // digest and its progress cursor form one checkpoint.
                        std::unique_lock<CheckpointIntegrity::Gate> guard;
                        if(integrity) guard=std::unique_lock(integrity->gate);
                        Lock lock(planMutex);
                        auto bytes=schedule->bytes();
                        flush=remote.ranges&&bytes>flushed&&now-durable>=1s&&
                              (bytes-flushed>=MiB||now-durable>=3s);
                        // A mid-transfer FlushFileBuffers serializes synchronous
                        // writes to the same handle. For a fast uncapped tail,
                        // coalesce with the mandatory final flush. This deadline
                        // is measured from the previous durable sample, never
                        // extended by a stalled server or a speed change.
                        if(flush&&!limit.load()&&now<durable+1350ms&&
                           remote.size>=bytes&&remote.size-bytes<=384*MiB) {
                            auto span=std::chrono::duration<double>(now-measured).count();
                            auto recent=span>0?(bytes-previous)/span:0.;
                            if(recent>=64*MiB&&(remote.size-bytes)<=recent*0.30) {
                                nextSample=durable+1350ms;
                                continue;
                            }
                        }
                        if(flush) s=schedule->snapshot();
                        else s={bytes,{},schedule->metrics()};
                        if(flush&&integrity) integrity->capture();
                    }
                    auto delta=std::max<i64>(0,s.done-previous);
                    auto rate=i64(delta/std::chrono::duration<double>(now-measured).count());
                    speed=rate&&speed?(speed*2+rate)/3:rate;
                    if(flush) {
                        // Only completed extents are included. No scheduler
                        // or hash lock is held over the filesystem barrier.
                        if(!FlushFileBuffers(file)) osError("Flush temporary file");
                        flushed=s.done;
                        durable=now;
                    }
                    // Give immediate feedback twice in the first second, then
                    // match the desktop's 1 Hz display cadence. Final pause,
                    // cancellation and release still use explicit checkpoints.
                    nextSample=now+(lastDone<0?500ms:1s);
                    checkpoint(s,speed,flush);
                    previous=s.done;
                    measured=now;
                }
            }
        } catch(...) { stop(std::current_exception()); }
        bool interrupted=stopped.load();
        stop();
        for(auto& w:workers) if(w->thread.joinable()) w->thread.join();
        workers.clear();
        checkpoint(snapshot(true));
        if(first) std::rethrow_exception(first);
        if(interrupted||state()!="running") throw Stopped();
    }
    void publish() {
        auto final=snapshot(false);
        if(!schedule->complete()) throw Error("Incomplete transfer");
        LARGE_INTEGER len{};
        if(!GetFileSizeEx(file,&len)||len.QuadPart!=final.done||
           (remote.size>=0&&remote.size!=final.done)) throw Error("File size mismatch");
        if(!expectedHash.empty()&&hashFile(file,[this]{
            if(state()!="running") throw Stopped();
        })!=expectedHash)
            throw Error("SHA-256 mismatch. Retry from the start.");
        file.close();
        markInternet(temp);
        if(!db.exec("UPDATE jobs SET publishing=1,size=? WHERE id=? AND state='running'",final.done,id))
            throw Stopped();
        Tx tx(db);
        if(state()!="running") throw Stopped();
        checkDestination(path);
        if(!MoveFileExW(temp.c_str(),path.c_str(),MOVEFILE_WRITE_THROUGH)) osError("Publish file without overwriting");
        db.exec("UPDATE jobs SET state='completed',publishing=0,speed=0,error='',positions='' WHERE id=?",id);
        tx.commit();
    }
public:
    Transfer(string key,JobPermit& permit):id(std::move(key)),permit(permit) {}
    void run(int attempt) {
        try {
            prepare(attempt);
            runLanes();
            publish();
        } catch(const Stopped&) {
            // Pause, cancellation or requeue was already persisted by the client.
        } catch(const DiskFull& e) {
            db.exec("UPDATE jobs SET state='paused',error=?,speed=0 WHERE id=? AND state IN ('probing','running')",string(e.what()),id);
        } catch(const std::system_error&) {
            db.exec("UPDATE jobs SET state='failed',error='Worker resource unavailable',speed=0 "
                    "WHERE id=? AND state IN ('probing','running')",id);
        } catch(const InvalidCheckpoint& e) {
            db.exec("UPDATE jobs SET state='failed',error=?,speed=0,publishing=0 "
                    "WHERE id=? AND state IN ('probing','running')",string(e.what()),id);
        } catch(const std::exception& e) {
            db.exec("UPDATE jobs SET state='failed',error=?,speed=0 "
                    "WHERE id=? AND state IN ('probing','running')",string(e.what()),id);
        }
    }
};

bool tidy(DB& db,const string& id) {
    // Only remove a file if it still has the identity created by this job.
    string path,identity;
    {
        Query q(db.raw(),"SELECT path,filekey FROM jobs WHERE id=? AND state='canceled' AND filekey<>''");
        q.args(id);
        if(!q.row()) return false;
        path=q.text(0);
        identity=q.text(1);
    }
    const auto name=partial(wide(path),id,identity);
    Handle f(CreateFileW(name.c_str(),DELETE|FILE_READ_ATTRIBUTES,0,nullptr,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
    if(f) {
        if(fileId(f)!=identity) return false;
        FILE_DISPOSITION_INFO disposition{TRUE};
        if(!SetFileInformationByHandle(f,FileDispositionInfo,&disposition,sizeof(disposition))) return false;
    } else {
        const DWORD error=GetLastError();
        if(error!=ERROR_FILE_NOT_FOUND&&error!=ERROR_PATH_NOT_FOUND) return false;
    }
    // Include speed to invalidate existing catalog_details triggers as well.
    return db.exec("UPDATE jobs SET filekey='',positions='',speed=0 WHERE id=? AND state='canceled' "
                   "AND filekey=? AND path=?",id,identity,path)!=0;
}

void recover(DB& db) {
    Tx tx(db);
    cooldown::ensure(db);
    const auto now=cooldown::epochMs();
    db.exec("DELETE FROM host_cooldowns WHERE until_ms<=? OR until_ms>?",now,now+cooldown::maxDelayMs);
    syncCooldowns(db);
    worker_diagnostics::recoverJobs(db,false);
    db.exec("DELETE FROM jobs WHERE state='ready' AND created<strftime('%s','now')-86400");
    tx.commit();
}
} // namespace

void wakeTransfers() {
    Lock lock(slotMutex);
    for(auto* notice:listeners) {
        notice->control=true;
        notice->ready.notify_one();
    }
}

void notifyWorker() noexcept {
    signalQueue(L"control");
    try {
        // Pre-canonical clients used literal relative strings. Only hint at
        // a control reread when an actual owner exists here and the modern
        // event is absent. Never use a legacy event as evidence of ownership
        // or to skip a launch, and never signal a relative rescan or view.
        const auto raw=queue_events::environmentRoot();
        if(!queue_events::relative(raw)) return;
        Handle modern(OpenEventW(SYNCHRONIZE,FALSE,queueEventName(L"control").c_str()));
        if(modern||GetLastError()!=ERROR_FILE_NOT_FOUND) return;
        Handle lock(CreateFileW(join(home(),L"worker.lock").c_str(),GENERIC_READ,
            FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,nullptr,OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
        if(!lock&&GetLastError()==ERROR_SHARING_VIOLATION)
            queue_events::signal(queue_events::name(L"control",raw));
    } catch(...) {}
}

void startWorker() {
    // The existing job-completion event doubles as a request to rescan.
    // Only a live owner publishes it. Synchronize with its final idle check
    // so it can't disappear between the signal and the next queue scan.
    {
        worker_diagnostics::Entry entry(1000);
        if(entry) {
            Handle rescan(OpenEventW(EVENT_MODIFY_STATE,FALSE,queueEventName(L"rescan").c_str()));
            if(rescan) {
                // An event handle can outlive its worker. Only skip launching
                // if this queue's exclusive worker lock is actually held.
                Handle owner(CreateFileW(join(home(),L"worker.lock").c_str(),GENERIC_READ,
                    FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,nullptr,OPEN_EXISTING,
                    FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
                if(!owner&&GetLastError()==ERROR_SHARING_VIOLATION&&SetEvent(rescan)) {
                    notifyWorker();
                    return;
                }
            }
        }
    }
    // First launch, old worker or inaccessible events: retain the lock-based
    // startup path. The lock remains authoritative for concurrent producers.
    notifyWorker();
    wchar_t path[MAX_PATH]{};
    auto n=GetModuleFileNameW(nullptr,path,MAX_PATH);
    if(!n||n>=MAX_PATH) throw Error("Cannot locate worker executable");
    wstring command=L"\""+wstring(path)+L"\" worker";
    STARTUPINFOW si{}; si.cb=sizeof(si);
    PROCESS_INFORMATION pi{};
    // The worker uses only the queue database. It needs neither the CLI's
    // pipes nor a private hidden console and its conhost process.
    if(!CreateProcessW(path,command.data(),nullptr,nullptr,FALSE,DETACHED_PROCESS,nullptr,nullptr,&si,&pi))
        osError("Start background downloads");
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
}
static bool serveQueue() {
    worker_diagnostics::Owner guard;
    if(!guard) return false;
    std::unique_ptr<DB> connection;
    try {
        for(int attempt=0;;++attempt) {
            try {
                connection=std::make_unique<DB>();
                if(attempt) sqlite3_busy_timeout(connection->raw(),2200);
                recover(*connection);
                if(attempt) sqlite3_busy_timeout(connection->raw(),DB::busyTimeoutMs);
                break;
            } catch(const DbError& e) {
                if(e.code!=SQLITE_BUSY&&e.code!=SQLITE_LOCKED) throw;
                connection.reset();
                if(attempt) throw Error("Queue database is busy. Retry starting downloads.");
                Sleep(120);
            }
        }
    } catch(...) {
        // A known startup failure isn't a crash. Preserve an earlier crash's
        // marker if its recovery transaction could not be committed.
        if(!guard.interrupted) guard.finish();
        throw;
    }
    DB& db=*connection;
    // An older relative client signals a different auto-reset event. Poll
    // changes only for this configuration, without stealing another queue's
    // wake-ups by joining a shared, ambiguous relative event.
    const bool legacy=queue_events::relative(queue_events::environmentRoot());
    string version=legacy?db.scalar("PRAGMA data_version"):string();
    if(guard.interrupted) notifyViews();
    Handle change(CreateEventW(nullptr,FALSE,FALSE,queueEventName(L"control").c_str()));
    Handle finished(CreateEventW(nullptr,FALSE,FALSE,queueEventName(L"rescan").c_str()));
    if(!finished) finished.value=CreateEventW(nullptr,FALSE,FALSE,nullptr);
    JobBudget budget;
    struct Job {
        JobPermit permit;
        std::atomic<bool> done{false};
        std::future<void> thread;
        Job(JobBudget& budget,HANDLE event):permit(budget,event) {}
    };
    // Keep both handles alive until every asynchronous job has joined.
    std::map<string,Job> active;
    std::map<string,DeferredProbe> deferred;
    // Cache only an exhaustive, all-blocked scan with no jobs in flight.
    // queue_counts includes insert, delete, state and host changes, but not
    // pure rate edits. A new host or the first expiry always forces a scan.
    string blockedRevision;
    auto blockedUntil=Clock::time_point{};
    // Snapshot the small host table before scanning the queue. Never hold
    // the slot mutex over SQLite, or a read transaction over a state change.
    auto readyJobs=[&](Clock::time_point& nextProbe,size_t limit) {
        std::map<string,Clock::time_point> cooling;
        const auto now=Clock::now();
        std::vector<string> result;
        string revision;
        if(active.empty()&&blockedUntil>now) {
            revision=db.scalar("SELECT revision FROM queue_counts WHERE state='queued'");
            if(!revision.empty()&&revision==blockedRevision) {
                nextProbe=blockedUntil;
                return result;
            }
        }
        blockedUntil={};
        {
            Lock lock(slotMutex);
            for(const auto& [host,state]:slots)
                if(state.until>now) cooling.emplace(utf8(host),state.until);
        }
        if(active.empty()&&!cooling.empty()&&revision.empty())
            revision=db.scalar("SELECT revision FROM queue_counts WHERE state='queued'");
        // Start at the oldest row on every scan. Expired hosts immediately
        // regain their position, even with a steady stream of new jobs.
        const bool haveRetries=!deferred.empty();
        Query q(db.raw(),haveRetries?"SELECT id,host,attempt FROM jobs WHERE state='queued' ORDER BY rowid":
                                     "SELECT id,host FROM jobs WHERE state='queued' ORDER BY rowid");
        while(result.size()<limit&&q.row()) {
            auto id=q.text(0);
            if(active.count(id)) continue;
            auto retry=deferred.find(id);
            if(retry!=deferred.end()&&retry->second.generation!=q.num(2)) {
                // A pause followed by relink/resume can happen between two
                // sweeps. Never carry the previous URL's host or retry count.
                deferred.erase(retry);
                retry=deferred.end();
            }
            if(!cooling.empty()) {
                auto host=retry!=deferred.end()?retry->second.host:q.text(1);
                for(auto& c:host) if(c>='A'&&c<='Z') c+='a'-'A';
                auto found=cooling.find(host);
                if(found!=cooling.end()) {
                    nextProbe=std::min(nextProbe,found->second);
                    continue;
                }
            }
            result.push_back(std::move(id));
        }
        if(!revision.empty()&&result.empty()&&nextProbe!=Clock::time_point::max()) {
            blockedRevision=std::move(revision);
            blockedUntil=nextProbe;
        }
        return result;
    };
    auto idleSince=Clock::time_point{};
    auto nextSweep=Clock::now();
    i64 cleanupCursor=0;
    for(;;) {
        if(Clock::now()>=nextSweep) {
            if(expireCooldowns(Clock::now()))
                db.exec("DELETE FROM host_cooldowns WHERE until_ms<=?",cooldown::epochMs());
            for(auto it=deferred.begin();it!=deferred.end();) {
                if(db.scalar("SELECT 1 FROM jobs WHERE id=? AND state='queued' AND attempt=?",
                             it->first,it->second.generation).empty())
                    it=deferred.erase(it);
                else ++it;
            }
            nextSweep=Clock::now()+1s;
        }
        for(auto it=active.begin();it!=active.end();) {
            if(!it->second.done.load()) { ++it; continue; }
            try { it->second.thread.get(); }
            catch(const DeferredProbe& retry) {
                if(db.exec("UPDATE jobs SET state='queued' WHERE id=? AND state='probing' AND attempt=?",
                           it->first,retry.generation)) {
                    deferred.emplace(it->first,retry);
                    notifyViews();
                }
            }
            catch(const std::exception& e) {
                db.exec("UPDATE jobs SET state='failed',error=?,speed=0 WHERE id=? AND state IN ('running','probing')",
                        string(e.what()),it->first);
            }
            it=active.erase(it);
        }
        auto nextProbe=Clock::time_point::max();
        // Bound parked verification contexts even if many different sites
        // are throttling at the same time. At most three do work concurrently.
        if(const auto limit=std::min(budget.available(),2*JobBudget::concurrent-active.size())) {
            for(const auto& id:readyJobs(nextProbe,limit)) {
                auto& job=active.try_emplace(id,budget,finished.value).first->second;
                if(!job.permit.reserve()) { active.erase(id); break; }
                if(!db.exec("UPDATE jobs SET state='probing',error='',speed=0 WHERE id=? AND state='queued'",id)) {
                    active.erase(id);
                    continue;
                }
                auto retry=deferred.extract(id);
                const int attempt=retry.empty()?0:retry.mapped().attempt;
                try {
                    job.thread=std::async(std::launch::async,[id,attempt,&job,event=finished.value]{
                        struct Done {
                            Job& job;
                            HANDLE event;
                            ~Done() { job.permit.release(); notifyViews(); job.done=true; if(event) SetEvent(event); }
                        } done{job,event};
                        Transfer(id,job.permit).run(attempt);
                    });
                } catch(const std::system_error&) {
                    active.erase(id);
                    // Thread exhaustion must not strand this job in probing or
                    // terminate unrelated, already running downloads.
                    db.exec("UPDATE jobs SET state='failed',error='Worker resource unavailable',speed=0 "
                            "WHERE id=? AND state='probing'",id);
                }
            }
        }
        {
            // Bound each cleanup pass. A locked partial must not starve later
            // rows, or keep every canceled id resident while the queue runs.
            std::vector<string> batch;
            {
                Query q(db.raw(),"SELECT rowid,id FROM jobs INDEXED BY jobs_cleanup WHERE rowid>? AND state='canceled' "
                                 "AND filekey<>'' ORDER BY rowid LIMIT 32");
                q.args(cleanupCursor);
                while(q.row()) { cleanupCursor=q.num(0); batch.push_back(q.text(1)); }
            }
            if(batch.size()<32) cleanupCursor=0;
            bool cleaned=false;
            for(const auto& id:batch) if(!active.count(id)) {
                try { cleaned|=tidy(db,id); } catch(const Error&) {}
            }
            if(cleaned) notifyViews();
        }
        const auto now=Clock::now();
        const bool waiting=nextProbe!=Clock::time_point::max();
        if(!active.empty()||waiting) idleSince={};
        else if(idleSince==Clock::time_point{}) idleSince=now;
        if(active.empty()&&!waiting&&!cleanupCursor&&now-idleSince>=900ms) {
            {
                worker_diagnostics::Entry entry(10000);
                if(entry&&finished&&WaitForSingleObject(finished,0)==WAIT_OBJECT_0) continue;
                finished.close();
                guard.finish();
            }
            // A producer may have enqueued just before the lock was released.
            // Reacquire in this process so a retargeted directory alias
            // can never redirect the final rescan to an unrelated queue.
            return !db.scalar("SELECT 1 FROM jobs WHERE state='queued'").empty();
        }
        // A pending cleanup batch yields briefly. Otherwise only controls,
        // job completion, the idle grace period or the safety sweep wake us.
        DWORD delay=cleanupCursor?15:2000;
        if(waiting) {
            auto left=std::chrono::ceil<std::chrono::milliseconds>(nextProbe-now).count();
            delay=DWORD(std::clamp<long long>(left,1,delay));
        } else if(active.empty()&&!cleanupCursor) {
            const auto left=std::chrono::duration_cast<std::chrono::milliseconds>(idleSince+900ms-now);
            delay=DWORD(std::max<long long>(1,left.count()));
        }
        if(legacy&&(!active.empty()||waiting)) delay=std::min<DWORD>(delay,120);
        HANDLE events[]={change.value,finished.value};
        auto rc=WaitForMultipleObjects(2,events,FALSE,delay);
        if(rc==WAIT_FAILED) { Sleep(200); rc=WAIT_OBJECT_0; }
        if(legacy&&rc==WAIT_TIMEOUT) {
            auto current=db.scalar("PRAGMA data_version");
            if(current!=version) {
                version=std::move(current);
                rc=WAIT_OBJECT_0;
            }
        }
        if(rc==WAIT_OBJECT_0||rc==WAIT_OBJECT_0+1) syncCooldowns(db);
        if(rc==WAIT_OBJECT_0) wakeTransfers();
    }
}
int worker() {
    Handle directory;
    pinWorkerHome(directory);
    while(serveQueue()) {}
    return 0;
}
} // namespace dldm
