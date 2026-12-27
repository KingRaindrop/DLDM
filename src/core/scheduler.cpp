#include "scheduler.hpp"
#include <algorithm>
#include <limits>
#include <stdexcept>

namespace dldm {
namespace {
using namespace std::chrono_literals;
using i64=long long;
using Error=std::runtime_error;
constexpr i64 unit=64*1024;
constexpr i64 minimum=8*unit;
constexpr i64 normalMax=128*unit; // 8 MiB
constexpr i64 bulkMax=512*unit;   // 32 MiB
constexpr i64 singleLaneRate=1024*1024;

[[noreturn]] void corrupt() {
    throw Error("Invalid checkpoint or missing partial data. Retry from the start.");
}
i64 number(const std::string& source,size_t& cursor) {
    i64 result=0;
    const auto start=cursor;
    while(cursor<source.size()&&source[cursor]>='0'&&source[cursor]<='9') {
        int digit=source[cursor++]-'0';
        if(result>(std::numeric_limits<i64>::max()-digit)/10) corrupt();
        result=result*10+digit;
    }
    if(cursor==start) corrupt();
    return result;
}
void expect(const std::string& s,size_t& cursor,char token) {
    if(cursor>=s.size()||s[cursor++]!=token) corrupt();
}
} // namespace

Schedule::Schedule(i64 length,bool ranges,int cap,Time now)
    :size(length),ranged(ranges),ceiling(cap),measured(now) {
    if(cap<1||cap>16||(ranged&&size<=0)||(!ranged&&cap!=1))
        throw Error("Invalid schedule");
    lanes.resize(cap);
    pending.push_back({0,size});
}

void Schedule::restore(const std::string& saved,int legacyCount,i64 fileLength) {
    if(!ranged||saved.empty()) return;
    if(legacyCount<1||legacyCount>16||fileLength<0||fileLength>size) corrupt();
    std::vector<Interval> gaps;
    i64 last=0,total=0;
    auto record=[&](i64 begin,i64 end) {
        if(begin<last||end<=begin||end>size||end>fileLength) corrupt();
        if(begin!=last) gaps.push_back({last,begin});
        last=end;
        total+=end-begin;
    };
    size_t cursor=0;
    if(saved.compare(0,3,"v2:")==0) {
        // v2 stores only complete, durable intervals. Unclaimed bytes and
        // unfinished parts of active leases both become available on restart.
        cursor=3;
        while(cursor<saved.size()) {
            auto begin=number(saved,cursor);
            expect(saved,cursor,'-');
            auto end=number(saved,cursor);
            record(begin,end);
            if(cursor==saved.size()) break;
            expect(saved,cursor,',');
            if(cursor==saved.size()) corrupt();
        }
    } else {
        // DLDM 0.1 saved a cursor per fixed lane and put the remainder in the last lane.
        const i64 block=size/legacyCount;
        if(!block) corrupt();
        for(int i=0;i<legacyCount;++i) {
            if(i) expect(saved,cursor,',');
            i64 begin=block*i,end=i+1==legacyCount?size:block*(i+1);
            auto pos=number(saved,cursor);
            if(pos<begin||pos>end) corrupt();
            if(pos!=begin) record(begin,pos);
        }
        if(cursor!=saved.size()) corrupt();
    }
    if(last<size) gaps.push_back({last,size});
    pending=std::move(gaps);
    done=lastBytes=total;
}

Snapshot Schedule::snapshot() const {
    Snapshot out{done,{},stats};
    if(!ranged) return out;
    auto gaps=pending;
    for(const auto& l:lanes) if(l.busy&&l.part.begin<l.part.end) gaps.push_back(l.part);
    std::sort(gaps.begin(),gaps.end(),[](const auto& a,const auto& b){return a.begin<b.begin;});
    out.positions="v2:";
    i64 covered=0,last=0;
    auto record=[&](i64 end) {
        if(end==last) return;
        if(covered) out.positions+=',';
        out.positions+=std::to_string(last)+"-"+std::to_string(end);
        covered+=end-last;
    };
    for(const auto& part:gaps) {
        if(part.begin<last||part.end<=part.begin||part.end>size) throw Error("Overlapping transfer leases");
        record(part.begin);
        last=part.end;
    }
    record(size);
    if(covered!=done) throw Error("Incomplete transfer map");
    return out;
}

bool Schedule::complete() const {
    return stats.active==0&&pending.empty()&&(size<0||done==size);
}

Schedule::Time Schedule::tailTime(const Lane& l) const {
    if(!l.busy||!l.received||l.shortened) return Time::max();
    const auto left=l.part.end-l.part.begin-l.writing;
    if(left<2*minimum) return Time::max();
    // The transfer must have started 700ms ago and have >= 1s remaining
    // at the observed rate. Compute that deadline rather than polling it.
    const auto seconds=double(l.part.begin-l.first)/left;
    const auto delay=std::chrono::ceil<Time::duration>(std::chrono::duration<double>(seconds));
    return l.started+std::max<Time::duration>(700ms,delay);
}

Schedule::Time Schedule::nextClaim(Time now,bool limited) const {
    if(stats.active>=stats.target) return Time::max();
    Time ready=now;
    if(pending.empty()) {
        if(!ranged||limited) return Time::max();
        ready=Time::max();
        for(const auto& l:lanes) ready=std::min(ready,tailTime(l));
    }
    return std::max(ready,blockedUntil);
}

bool Schedule::splitTail(int index,Time now,Interval& part) {
    // A slow final response may otherwise monopolize the remaining time.
    // Give away its unwritten suffix once. Normal work uses non-overlapping
    // requests so WinHTTP can consume their complete bodies and reuse sockets.
    Lane* slow=nullptr;
    i64 largest=0;
    for(int i=0;i<ceiling;++i) {
        auto& l=lanes[i];
        if(i==index||now<tailTime(l)) continue;
        const auto left=l.part.end-l.part.begin-l.writing;
        if(left<=largest) continue;
        largest=left;
        slow=&l;
    }
    if(!slow) return false;
    auto cut=slow->part.begin+slow->writing+(largest/(2*unit))*unit;
    part={cut,slow->part.end,slow->part.failures};
    slow->part.end=cut;
    slow->shortened=true;
    ++stats.splits;
    ++stats.steals;
    return true;
}

std::optional<Interval> Schedule::claim(int index,Time now,bool limited) {
    auto& lane=lanes.at(index);
    if(lane.busy) throw Error("Worker already has a lease");
    if(stats.active>=stats.target||now<blockedUntil) return {};
    Interval part;
    if(!pending.empty()) {
        auto largest=std::max_element(pending.begin(),pending.end(),[](const Interval& a,const Interval& b) {
            // Retry the failed interval before opening more of a huge file.
            // Otherwise a throttled server could see a fresh retry budget
            // for every as-yet unrequested part of the file.
            if(a.failures!=b.failures) return a.failures<b.failures;
            return a.end-a.begin<b.end-b.begin;
        });
        part=*largest;
        const auto left=part.end-part.begin;
        if(ranged&&!part.failures&&ceiling>1&&left>=2*minimum) {
            // Requests get larger on fast links. Near EOF divide the largest
            // remaining gap in half, keeping at least 512 KiB on both sides.
            // A cap can be applied while a large response is still in flight.
            // Keep the original bounded requests from the next lease onward.
            const auto target=limited?std::min(chunkSize,normalMax):chunkSize;
            i64 length=std::min(target,left-minimum);
            if(left<=target+minimum) length=(left/(2*unit))*unit;
            part.end=part.begin+length;
            largest->begin=part.end;
            ++stats.splits;
        } else pending.erase(largest);
    } else if(!ranged||limited||!splitTail(index,now,part)) return {};
    lane={part,true,false,false,part.begin,now};
    ++stats.requests;
    stats.peak=std::max(stats.peak,++stats.active);
    return part;
}

void Schedule::headers(int index,Time now) {
    auto& lane=lanes.at(index);
    lane.started=now;
    lane.received=true;
}
i64 Schedule::offset(int index) const { return lanes.at(index).part.begin; }
unsigned Schedule::writable(int index,unsigned bytes) const {
    const auto& lane=lanes.at(index);
    if(!lane.busy) throw Error("Unexpected transfer data");
    if(lane.part.end<0) return bytes;
    const auto left=lane.part.end-lane.part.begin;
    if(bytes>left&&!lane.shortened) throw Error("Transfer exceeded requested range");
    return unsigned(std::min<i64>(bytes,left));
}
unsigned Schedule::reserveWrite(int index,unsigned bytes) {
    auto& lane=lanes.at(index);
    if(lane.writing) throw Error("Overlapping lane write");
    return lane.writing=writable(index,bytes);
}
bool Schedule::advance(int index,unsigned bytes) {
    auto& lane=lanes.at(index);
    if(lane.writing&&lane.writing!=bytes) throw Error("Mismatched lane write");
    lane.writing=0;
    lane.part.begin+=bytes;
    done+=bytes;
    return !lane.shortened||lane.part.begin<lane.part.end;
}
void Schedule::grow(Time now,double baseline) {
    ++stats.target;
    ++stats.growths;
    beforeIncrease=baseline;
    weakSamples=0;
    nextIncrease=now+300ms;
}
void Schedule::finish(int index,Time now) {
    auto& lane=lanes.at(index);
    if(!lane.busy||(lane.part.end>=0&&lane.part.begin!=lane.part.end)) throw Error("Incomplete transfer interval");
    if(ranged&&lane.received&&!lane.shortened) {
        auto secs=std::max(0.001,std::chrono::duration<double>(now-lane.started).count());
        // Large, fast transfers otherwise reopen an HTTP request and start a
        // new checkpoint digest every few milliseconds. Grow only after
        // measuring the lane. Keep short requests on small or slower jobs.
        const auto speed=(lane.part.end-lane.first)/secs;
        const auto cap=size>=4*bulkMax?bulkMax:normalMax;
        const auto target=std::max(std::min<double>(normalMax,speed),speed*.25);
        const auto estimate=std::clamp<i64>(i64(std::min<double>(cap,target)),minimum,cap);
        chunkSize=((chunkSize+estimate)/(2*unit))*unit;
    }
    lane.busy=false;
    --stats.active;
}
bool Schedule::reduceForLimit(i64 limit) {
    // A manual drop below the single-lane threshold should not have to wait
    // for multiple large, in-flight responses to finish at the new rate.
    if(!ranged||ceiling==1||limit<=0||limit>singleLaneRate) return false;
    stats.target=1;
    beforeIncrease=0;
    weakSamples=0;
    return stats.active>1;
}
void Schedule::returnRemainder(int index) {
    // The owner must have stopped its HTTP reader and drained its paid
    // buffer. Until then the entire suffix still belongs to that owner.
    auto& lane=lanes.at(index);
    if(!ranged||!lane.busy||lane.writing||lane.part.begin>lane.part.end)
        throw Error("Invalid transfer lease return");
    if(lane.part.begin<lane.part.end) pending.push_back(lane.part);
    lane.busy=false;
    --stats.active;
}
int Schedule::retry(int index,Time now,int retryAfter) {
    auto& lane=lanes.at(index);
    if(!lane.busy||lane.part.failures>=3||retryAfter>maxRetrySeconds) return -1;
    auto part=lane.part;
    if(!ranged) {
        done=lastBytes=0;
        part.begin=0;
    }
    const int delay=std::max(400<<part.failures,1000*std::max(0,retryAfter));
    ++part.failures;
    pending.push_back(part);
    lane.busy=false;
    --stats.active;
    ++stats.backoffs;
    // Simultaneous failures from the same wave only halve concurrency once.
    if(now>=blockedUntil) stats.target=std::max(1,stats.target/2);
    blockedUntil=std::max(blockedUntil,now+std::chrono::milliseconds(delay));
    nextIncrease=blockedUntil+700ms;
    beforeIncrease=0;
    weakSamples=0;
    return delay;
}

void Schedule::sample(Time now,i64 limit) {
    if(!ranged||ceiling==1||pending.empty()||now<blockedUntil) return;
    const i64 delta=done-lastBytes;
    const auto elapsed=now-measured;
    // A first batch under a rate cap includes connection setup and the
    // shaper's initial wait. Let one lane demonstrate it can sustain the cap
    // before opening a second socket, keeping uncapped warmup immediate.
    if(limit>0&&stats.target==1&&elapsed<500ms) return;
    // Ramp immediately once the first response has actually made progress.
    // Evaluate later increases over a longer interval to avoid oscillation.
    bool warmup=stats.target==1&&stats.growths==0&&delta>=4*unit;
    if(!warmup&&elapsed<300ms) return;
    if(delta<=0) return;
    double rate=delta/std::max(0.001,std::chrono::duration<double>(elapsed).count());
    measured=now;
    lastBytes=done;
    if(now<nextIncrease) return;
    if(limit>0&&(rate>=0.9*limit||limit<=singleLaneRate)) {
        stats.target=std::max(1,stats.target-1);
        beforeIncrease=0;
        nextIncrease=now+600ms;
        return;
    }
    if(beforeIncrease>0&&rate<1.08*beforeIncrease) {
        if(++weakSamples<2) return;
        stats.target=std::max(1,stats.target-1);
        nextIncrease=now+2s;
        beforeIncrease=0;
        weakSamples=0;
        return;
    }
    weakSamples=0;
    // A sub-100ms burst is too short to be a useful throughput baseline.
    if(stats.target<ceiling&&stats.active>=stats.target) grow(now,elapsed<100ms?0:rate);
}
} // namespace dldm
