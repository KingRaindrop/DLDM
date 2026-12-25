#include "core.hpp"
#include "scheduler.hpp"
#include "checkpoint.hpp"
#include <algorithm>
#include <array>
#include <charconv>
#include <chrono>
#include <cstring>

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
// Stream a single range. Do not allocate a buffer the size of the checkpoint.
void compareWindow(HANDLE file,const Remote& candidate,i64 offset,i64 length,const CheckPayload& check) {
    check(0);
    std::array<char,64*KiB> data;
    LARGE_INTEGER pos{};
    pos.QuadPart=offset;
    if(!SetFilePointerEx(file,pos,nullptr,FILE_BEGIN)) throw Error(busy);
    i64 remaining=length;
    receive(candidate,offset,offset+length-1,[&](const void* block,unsigned bytes){
        if(bytes>remaining) throw Error(mismatch);
        check(bytes);
        auto cursor=static_cast<const char*>(block);
        while(bytes) {
            const DWORD count=std::min<DWORD>(bytes,DWORD(data.size()));
            DWORD n=0;
            if(!ReadFile(file,data.data(),count,&n,nullptr)||n!=count) throw Error(busy);
            if(std::memcmp(data.data(),cursor,n)!=0) throw Error(mismatch);
            cursor+=n;
            bytes-=n;
            remaining-=n;
        }
        return true;
    });
    if(remaining) throw Error(mismatch);
}
}

void compareSaved(HANDLE file,const Remote& candidate,const std::vector<std::pair<i64,i64>>& regions,const CheckPayload& check) {
    // Check the budget before making even one payload request. The validated
    // regions are non-overlapping and may be far apart in a sparse file.
    i64 budget=maxRecheck;
    if(regions.size()>64) throw Error(recheckTooLarge);
    for(auto [a,b]:regions) {
        if(b-a>budget) throw Error(recheckTooLarge);
        budget-=b-a;
    }
    for(auto [a,b]:regions) compareWindow(file,candidate,a,b-a,check);
}

void relink(DB& db,const string& id,const wstring& url) {
    validateUrl(url);
    string secret,tag,saved,key,effective,sha,path;
    i64 size=0;
    int count=0;
    bool browser=false;
    {
        Query q(db.raw(),"SELECT secret,etag,positions,filekey,effective,sha,path,size,segments,source "
                         "FROM jobs WHERE id=? AND state IN ('paused','failed') AND resumable=1 AND publishing=0");
        q.args(id);
        if(!q.row()) throw Error(busy);
        secret=q.text(0); tag=q.text(1); saved=q.text(2); key=q.text(3); effective=q.text(4);
        sha=q.text(5); path=q.text(6); size=q.num(7); count=int(q.num(8)); browser=q.num(9)==2;
    }
    if(size<=0||saved.empty()||key.empty()||tag.empty()||effective.empty()) throw Error(busy);
    const auto link=readLink(db,secret);
    auto candidate=probe(url,browser,link.proxy);
    auto resource=[](const wstring& s){return s.substr(0,s.find_first_of(L"?#"));};
    if(!candidate.ranges||candidate.size!=size||utf8(candidate.etag)!=tag||
       (sha.empty()&&resource(candidate.url)!=resource(unseal(effective)))) throw Error(mismatch);

    // Do not hold a SQLite read or write transaction over network operations.
    Handle file(CreateFileW(partial(wide(path),id).c_str(),GENERIC_READ,0,nullptr,
                            OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
    LARGE_INTEGER length{};
    if(!file||fileId(file)!=key||!GetFileSizeEx(file,&length)) throw Error(busy);
    const auto regions=savedRegions(saved,size,count,length.QuadPart);
    if(regions.empty()||(regions.size()==1&&regions[0].second-regions[0].first==size)) throw Error(busy);
    auto poll=std::chrono::steady_clock::time_point{};
    auto check=[&](unsigned) {
        auto now=std::chrono::steady_clock::now();
        if(now<poll) return;
        if(db.scalar("SELECT 1 FROM jobs WHERE id=? AND state IN ('paused','failed')",id).empty())
            throw Error(busy);
        poll=now+std::chrono::milliseconds(200);
    };
    CheckpointIntegrity upgrade;
    if(sha.empty()&&db.scalar("SELECT 1 FROM checkpoint_hashes WHERE id=? LIMIT 1",id).empty()) {
        // Check a legacy partial once and persist the proof with the new URL.
        upgrade.verify(db,id,file,candidate,regions,[]{},check);
    } else if(sha.empty()&&candidate.url!=unseal(effective)) {
        // A changed query can select another resource with the same ETag.
        // Every reused byte must match the new resource before changing URL.
        compareSaved(file,candidate,regions,check);
    } else {
        // With a pinned SHA-256 the entire file is checked before publication.
        // Unchanged effective URLs retain their strong validator's scope.
        auto head=regions.front(),tail=regions.back();
        i64 first=std::min<i64>(16384,head.second-head.first);
        compareWindow(file,candidate,head.first,first,check);
        i64 last=std::max({tail.first,tail.second-16384,head.first+first});
        if(last<tail.second) compareWindow(file,candidate,last,tail.second-last,check);
    }
    auto replacement=replaceLinkSecret(db,secret,url);
    auto target=seal(candidate.url);
    Tx tx(db);
    if(!db.exec("UPDATE jobs SET state='queued',secret=?,effective=?,error='',speed=0 "
                "WHERE id=? AND state IN ('paused','failed') AND publishing=0 AND resumable=1 "
                "AND secret=? AND effective=? AND positions=? AND size=? AND etag=? AND filekey=? AND path=?",
                replacement,target,id,secret,effective,saved,size,tag,key,path)) throw Error(busy);
    upgrade.save(db,id);
    file.close(); // Release the file before another worker can see the new state.
    tx.commit();
}
} // namespace dldm
