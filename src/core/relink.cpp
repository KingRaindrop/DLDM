#include "core.hpp"
#include "scheduler.hpp"
#include "checkpoint.hpp"
#include "recheck.hpp"
#include "checkpoint_target.hpp"
#include <algorithm>
#include <array>
#include <charconv>
#include <chrono>
#include <cstring>
#include <thread>

namespace dldm {
// Normalize both legacy fixed cursors and v2 ranges with the same validator
// the worker uses. Never use an unchecked database string as JSON or an offset.
std::vector<std::pair<i64,i64>> savedRegions(const string& saved,i64 size,int count,i64 length) {
    Schedule state(size,true,1,Schedule::Time{});
    state.restore(saved,count,length);
    auto canonical=state.snapshot().positions;
    std::vector<std::pair<i64,i64>> regions;
    const char *p=canonical.data()+3, *end=canonical.data()+canonical.size();
    while(p<end) {
        i64 start=0,stop=0;
        auto a=std::from_chars(p,end,start);
        if(a.ec!=std::errc{}||a.ptr==end||*a.ptr!='-') throw Error("Invalid checkpoint");
        auto b=std::from_chars(a.ptr+1,end,stop);
        if(b.ec!=std::errc{}) throw Error("Invalid checkpoint");
        regions.emplace_back(start,stop);
        p=b.ptr+(b.ptr!=end);
    }
    return regions;
}

namespace {
constexpr auto busy="Task is busy or has no verified checkpoint";
constexpr auto mismatch="Replacement link does not match the original file";
void checkBudget(const std::vector<std::pair<i64,i64>>& regions) {
    i64 budget=maxRecheck;
    if(regions.size()>64) throw Error(recheckTooLarge);
    for(auto [a,b]:regions) {
        if(b-a>budget) throw Error(recheckTooLarge);
        budget-=b-a;
    }
}
// Stream a single range. Do not allocate a buffer the size of the checkpoint.
void compareWindow(HANDLE file,const Remote& candidate,i64 offset,i64 length,CheckPayload& check) {
    std::array<char,64*KiB> data;
    LARGE_INTEGER pos{};
    pos.QuadPart=offset;
    if(!SetFilePointerEx(file,pos,nullptr,FILE_BEGIN)) throw Error(busy);
    const auto compare=[&](const void* block,unsigned bytes){
        if(bytes>length) throw Error(check.mismatch);
        check.received(bytes);
        auto cursor=static_cast<const char*>(block);
        while(bytes) {
            const DWORD count=std::min<DWORD>(bytes,DWORD(data.size()));
            DWORD n=0;
            if(!ReadFile(file,data.data(),count,&n,nullptr)||n!=count) throw Error(busy);
            if(std::memcmp(data.data(),cursor,n)!=0) throw InvalidCheckpoint(check.mismatch);
            if(check.progress) check.progress(n);
            cursor+=n;
            bytes-=n;
            length-=n;
            offset+=n;
        }
        return true;
    };
    while(length) {
        const auto start=offset;
        // Even an unlimited migration must yield the host slot and check
        // for cancellation, live limits and cooldowns between windows.
        auto stop=start+check.window(std::min(length,maxRecheck));
        for(;;) {
            try {
                receive(candidate,start,stop-1,compare);
                check.release();
                break;
            } catch(const HttpError& error) {
                if(offset!=start||!check.retry(error)) throw;
                check.release();
                // Backoff is not a rate credit. Reset the deadline and
                // respect a downshift while the server asked us to wait.
                stop=start+check.window(stop-start);
            }
        }
        if(offset!=stop) throw Error(check.mismatch);
    }
}
}

void compareSaved(HANDLE file,const Remote& candidate,const std::vector<std::pair<i64,i64>>& regions,
                  CheckPayload& check,CheckScope scope) {
    // A replacement link or ordinary pre-hash checkpoint must fail before
    // the first payload GET if it exceeds the original total budget.
    if(scope==CheckScope::bounded) checkBudget(regions);
    // Validated disjoint durable extents only, never holes. A target upgrade
    // is committed by prepare() only after *every* comparison succeeds.
    if(check.progress) check.progress(0);
    for(auto [a,b]:regions) compareWindow(file,candidate,a,b-a,check);
}

void relink(DB& db,const string& id,const wstring& url) try {
    validateUrl(url);
    string secret,tag,saved,key,effective,sha,path;
    i64 size=0,generation=0;
    int count=0;
    bool browser=false;
    {
        Query q(db.raw(),"SELECT secret,etag,positions,filekey,effective,sha,path,size,segments,source,attempt "
                         "FROM jobs WHERE id=? AND state IN ('paused','failed') AND resumable=1 AND publishing=0");
        q.args(id);
        if(!q.row()) throw Error(busy);
        secret=q.text(0); tag=q.text(1); saved=q.text(2); key=q.text(3); effective=q.text(4);
        sha=q.text(5); path=q.text(6); size=q.num(7); count=int(q.num(8)); browser=q.num(9)==2;
        generation=q.num(10);
    }
    if(size<=0||saved.empty()||key.empty()||tag.empty()||effective.empty()) throw Error(busy);
    const auto link=readLink(db,secret);
    cooldown::ensure(db);
    // This CLI does not own the background worker's slots. Share deadlines
    // through the queue and recheck them on every hop, including redirects.
    auto admit=[&](const wstring& host) {
        const auto key=utf8(host);
        for(;;) {
            i64 delay=0;
            {
                Query q(db.raw(),"SELECT coalesce((SELECT until_ms FROM host_cooldowns WHERE host=?),0) "
                                 "FROM jobs WHERE id=? AND attempt=? AND state IN ('paused','failed')");
                q.args(key,id,generation);
                if(!q.row()) throw Error(busy);
                delay=cooldown::remainingMs(q.num(0));
            }
            if(!delay) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(std::min<i64>(delay,200)));
        }
    };
    int retries=0;
    auto throttle=[&](const HttpError& error,const wstring& host) {
        return deferCheck(db,host,retries,error,[](int delay){ return cooldown::epochMs()+delay; });
    };
    Remote candidate;
    for(;;) {
        try {
            candidate=probe(url,browser,link.proxy,admit);
            break;
        } catch(const HttpError& error) {
            if(!throttle(error,error.host)) throw;
        }
    }
    const CheckpointTarget previous(effective);
    auto resource=[](const wstring& s){return s.substr(0,s.find_first_of(L"?#"));};
    if(!candidate.ranges||candidate.size!=size||utf8(candidate.etag)!=tag||
       (sha.empty()&&resource(candidate.url)!=resource(previous.url))) throw Error(mismatch);

    // Do not hold a SQLite read or write transaction over network operations.
    Handle file(CreateFileW(partial(wide(path),id,key).c_str(),GENERIC_READ,0,nullptr,
                            OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
    LARGE_INTEGER length{};
    if(!file||fileId(file)!=key||!GetFileSizeEx(file,&length)) throw Error(busy);
    const auto regions=savedRegions(saved,size,count,length.QuadPart);
    if(regions.empty()||(regions.size()==1&&regions[0].second-regions[0].first==size)) throw Error(busy);
    auto readRate=[&]{
        Query q(db.raw(),"SELECT rate FROM jobs WHERE id=? AND attempt=? AND state IN ('paused','failed')");
        q.args(id,generation);
        if(!q.row()) throw Error(busy);
        return q.num(0);
    };
    CheckPayload check{mismatch,readRate,[&]{admit(candidate.host);},
                       [&](const HttpError& error){return throttle(error,candidate.host);}};
    CheckpointIntegrity upgrade;
    // Fail an over-budget replacement before reading a potentially huge
    // partial. All admissible replacements still need the local digest pass.
    const bool changedTarget=sha.empty()&&previous.needsComparison(candidate);
    if(changedTarget) checkBudget(regions);
    // Check existing digests under this exclusive handle before any payload
    // GET. A pre-hash checkpoint instead needs one full remote comparison,
    // whose proof will be committed together with the replacement URL.
    const bool compared=sha.empty()&&upgrade.verify(db,id,file,candidate,regions,readRate,check);
    if(!compared&&changedTarget) {
        // A changed query or legacy proxy target can select another resource with the same ETag.
        // Every reused byte must match the new resource before changing URL.
        compareSaved(file,candidate,regions,check);
    } else if(!compared) {
        // With a pinned SHA-256 the entire file is checked before publication.
        // Unchanged effective URLs retain their strong validator's scope.
        auto head=regions.front(),tail=regions.back();
        i64 first=std::min<i64>(16384,head.second-head.first);
        compareWindow(file,candidate,head.first,first,check);
        i64 last=std::max({tail.first,tail.second-16384,head.first+first});
        if(last<tail.second) compareWindow(file,candidate,last,tail.second-last,check);
    }
    auto replacement=replaceLinkSecret(db,secret,url);
    auto target=CheckpointTarget::protect(candidate);
    Tx tx(db);
    if(!db.exec("UPDATE jobs SET state='queued',secret=?,effective=?,host=?,error='',speed=0 "
                "WHERE id=? AND attempt=? AND state IN ('paused','failed') AND publishing=0 AND resumable=1 "
                "AND secret=? AND effective=? AND positions=? AND size=? AND etag=? AND filekey=? AND path=?",
                replacement,target,utf8(candidate.host),id,generation,secret,effective,saved,size,tag,key,path)) throw Error(busy);
    upgrade.save(db,id);
    file.close(); // Release the file before another worker can see the new state.
    tx.commit();
} catch(...) {
    // Cancellation may have launched a cleanup worker which already exited
    // while our exclusive handle prevented deletion. All locals, including
    // that handle and any transaction, have been released at this point.
    try {
        if(!db.scalar("SELECT 1 FROM jobs WHERE id=? AND state='canceled' AND filekey<>''",id).empty())
            startWorker();
    } catch(...) { /* Preserve the original validation error. */ }
    throw;
}
} // namespace dldm
