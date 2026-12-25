// Offline deterministic scheduling tests. There is no wall-clock sleep here.
#include "../src/core/scheduler.hpp"
#include <algorithm>
#include <cstdio>
#include <limits>
#include <random>
#include <stdexcept>
#include <vector>

#define CHECK(expr) do { if(!(expr)) throw std::runtime_error("Check failed: " #expr); } while(false)

using namespace std::chrono_literals;
using dldm::Schedule;
using dldm::Interval;
using i64=long long;
constexpr i64 MiB=1024*1024;
constexpr auto epoch=Schedule::Time{};

void plateau() {
    Schedule plan(64*MiB,true,4,epoch);
    CHECK(plan.claim(0,epoch,false));
    CHECK(!plan.claim(1,epoch,false));
    auto tick=[&](int ms,unsigned amount) {
        plan.advance(0,amount);
        plan.sample(epoch+std::chrono::milliseconds(ms),0);
    };
    tick(200,256*1024);
    CHECK(plan.metrics().target==2);
    CHECK(plan.claim(1,epoch+200ms,false));
    tick(500,800*1024);
    CHECK(plan.metrics().target==3);
    CHECK(plan.claim(2,epoch+500ms,false));
    // Two more samples without a gain should retire the extra worker.
    tick(800,800*1024);
    CHECK(plan.metrics().target==3);
    tick(1100,800*1024);
    CHECK(plan.metrics().target==2);
    tick(1400,850*1024);
    CHECK(plan.metrics().target==2);
    std::puts("OK  adaptive ceiling, throughput plateau and cooldown");
}

void fastRanges() {
    // Measure one completed response before increasing the range. Small files
    // and paced connections should retain fine-grained scheduling.
    for(i64 size:{64*MiB,1024*MiB}) {
        for(auto delay:{10ms,1200ms}) {
            Schedule plan(size,true,8,epoch);
            auto first=plan.claim(0,epoch,false).value();
            CHECK(first.end==4*MiB);
            plan.headers(0,epoch);
            plan.advance(0,unsigned(first.end));
            plan.finish(0,epoch+delay);
            auto next=plan.claim(0,epoch+delay,false).value();
            CHECK(next.begin==first.end);
            auto length=next.end-next.begin;
            if(size==1024*MiB&&delay==10ms) CHECK(length>8*MiB&&length<=32*MiB);
            else CHECK(length<=8*MiB);
            plan.headers(0,epoch+delay);
            plan.advance(0,unsigned(length));
            plan.finish(0,epoch+2*delay);
            auto capped=plan.claim(0,epoch+2*delay,true).value();
            CHECK(capped.begin==next.end&&capped.end-capped.begin<=8*MiB);
        }
    }
    std::puts("OK  bounded range growth on fast large downloads");
}

void failures() {
    Schedule plan(80*MiB,true,4,epoch);
    auto first=plan.claim(0,epoch,false).value();
    auto when=epoch;
    plan.advance(0,759);
    for(int i=0;i<3;++i) {
        auto wait=std::chrono::milliseconds(400<<i);
        CHECK(plan.retry(0,when,0)==wait.count());
        CHECK(plan.nextClaim(when,false)==when+wait);
        when+=wait;
        CHECK(!plan.claim(0,when-1ms,false));
        auto next=plan.claim(0,when,false).value();
        CHECK(next.begin==759&&next.end==first.end);
    }
    CHECK(plan.retry(0,when,0)<0);
    CHECK(plan.snapshot().positions=="v2:0-759");
    Schedule large(std::numeric_limits<i64>::max(),true,3,epoch);
    large.restore("v2:0-9223372036854775701",1,9223372036854775701LL);
    auto tail=large.claim(0,epoch,false).value();
    CHECK(tail.end-tail.begin==106);
    large.advance(0,106);
    large.finish(0,epoch+1s);
    CHECK(large.complete()&&large.snapshot().done==std::numeric_limits<i64>::max());
    std::puts("OK  bounded retries, partial retry, signed 64-bit endpoint");
}

void pendingWrite() {
    Schedule plan(12*MiB,true,16,epoch);
    CHECK(plan.claim(0,epoch,false)->end==4*MiB);
    plan.headers(0,epoch);
    plan.advance(0,256*1024);
    plan.sample(epoch+10ms,0);
    for(;;) {
        auto lease=plan.claim(1,epoch+10ms,false);
        if(!lease) break;
        plan.advance(1,unsigned(lease->end-lease->begin));
        plan.finish(1,epoch+10ms);
    }
    CHECK(plan.nextClaim(epoch+100ms,true)==Schedule::Time::max());
    CHECK(plan.nextClaim(epoch+100ms,false)==epoch+700ms);
    // A write has reserved bytes on disk, but has not returned yet. A split
    // cannot steal those bytes and an intervening checkpoint must exclude them.
    CHECK(plan.reserveWrite(0,2*MiB)==2*MiB);
    auto tail=plan.claim(1,epoch+700ms,false);
    CHECK(tail&&tail->begin>2*MiB+256*1024&&tail->end==4*MiB);
    auto before=plan.snapshot();
    CHECK(before.done==8*MiB+256*1024);
    CHECK(before.positions=="v2:0-262144,4194304-12582912");
    CHECK(plan.advance(0,2*MiB));
    auto suffix=plan.writable(0,2*MiB);
    CHECK(suffix==tail->begin-plan.offset(0));
    CHECK(!plan.advance(0,suffix));
    plan.finish(0,epoch+800ms);
    plan.advance(1,unsigned(tail->end-tail->begin));
    plan.finish(1,epoch+900ms);
    CHECK(plan.complete()&&plan.snapshot().done==12*MiB);
    std::puts("OK  pending positional write, safe checkpoint and tail deadline");
}

void limitDrop() {
    Schedule plan(12*MiB,true,4,epoch);
    auto first=plan.claim(0,epoch,false).value();
    plan.advance(0,256*1024);
    plan.sample(epoch+10ms,0);
    auto other=plan.claim(1,epoch+10ms,false).value();
    plan.advance(1,581);
    CHECK(!plan.reduceForLimit(0)&&!plan.reduceForLimit(2*MiB));
    CHECK(plan.metrics().target==2);
    CHECK(plan.reserveWrite(1,131057)==131057);
    const auto before=plan.snapshot();
    CHECK(plan.reduceForLimit(16*1024));
    CHECK(plan.metrics().target==1&&plan.metrics().active==2);
    bool refused=false;
    try { plan.returnRemainder(1); } catch(const std::runtime_error&) { refused=true; }
    CHECK(refused&&before.positions==plan.snapshot().positions);
    plan.advance(1,131057);
    const auto written=plan.snapshot();
    plan.returnRemainder(1);
    CHECK(plan.snapshot().positions==written.positions&&plan.metrics().active==1);
    CHECK(!plan.claim(1,epoch+20ms,true));
    CHECK(!plan.reduceForLimit(MiB));
    plan.advance(0,unsigned(first.end-plan.offset(0)));
    plan.finish(0,epoch+1s);
    auto takeRest=[&](Schedule& active) {
        i64 cursor=other.begin+581+131057;
        while(!active.complete()) {
            auto part=active.claim(0,epoch+2s,true).value();
            // A larger pending interval can be chosen first. The scheduler
            // still has to cover the exact missing suffix without overlap.
            CHECK(part.begin>=cursor&&part.end<=12*MiB);
            active.advance(0,unsigned(part.end-part.begin));
            active.finish(0,epoch+3s);
            active.snapshot();
        }
        CHECK(active.bytes()==12*MiB&&!active.metrics().backoffs);
    };
    auto saved=plan.snapshot();
    Schedule restored(12*MiB,true,4,epoch);
    restored.restore(saved.positions,4,other.begin+581+131057);
    takeRest(plan);
    takeRest(restored);

    // Giving work back must not refresh a failing request's retry budget.
    Schedule retry(12*MiB,true,4,epoch);
    CHECK(retry.claim(0,epoch,false));
    CHECK(retry.retry(0,epoch,0)==400);
    CHECK(retry.claim(0,epoch+400ms,false)->failures==1);
    retry.advance(0,123);
    retry.returnRemainder(0);
    auto suffix=retry.claim(0,epoch+500ms,true).value();
    CHECK(suffix.begin==123&&suffix.end==4*MiB&&suffix.failures==1);
    CHECK(retry.retry(0,epoch+500ms,0)==800);
    std::puts("OK  manual downshift preserves pending I/O, resume map and retry budget");
}

void interleave(unsigned seed) {
    std::mt19937 rng(seed);
    const int cap=1+int(rng()%6);
    const i64 size=2*MiB+rng()%(28*MiB);
    std::vector<std::pair<i64,i64>> writes;
    auto now=epoch;
    i64 done=0,high=0;
    std::string saved;
    for(int restart=0;restart<4;++restart) {
        Schedule plan(size,true,cap,now);
        plan.restore(saved,cap,high);
        CHECK(plan.snapshot().done==done);
        std::vector<std::optional<Interval>> leases(cap);
        for(int iteration=0;iteration<10000&&!plan.complete();++iteration) {
            now+=std::chrono::milliseconds(5+rng()%90);
            int i=int(rng()%cap);
            auto& lease=leases[i];
            if(!lease) {
                lease=plan.claim(i,now,false);
                if(lease) plan.headers(i,now);
                continue;
            }
            auto offset=plan.offset(i);
            unsigned packet=unsigned(std::min<i64>(lease->end-offset,1+rng()%(136*1024)));
            unsigned n=plan.writable(i,packet);
            CHECK(n>0&&n<=packet);
            bool more=plan.advance(i,n);
            writes.emplace_back(offset,offset+n);
            done+=n;
            high=std::max(high,offset+n);
            plan.sample(now,0);
            if(!more||offset+n==lease->end) {
                plan.finish(i,now);
                lease.reset();
            }
            if(iteration%17==0) CHECK(plan.snapshot().done==done);
            if(restart<3&&done>(restart+1)*size/4) break;
        }
        auto snap=plan.snapshot();
        saved=snap.positions;
        if(plan.complete()) break;
    }
    std::sort(writes.begin(),writes.end());
    i64 cursor=0;
    for(auto& range:writes) {
        CHECK(range.first==cursor&&range.second>cursor);
        cursor=range.second;
    }
    CHECK(done==size&&cursor==size);
}

int main() {
    plateau();
    fastRanges();
    failures();
    pendingWrite();
    limitDrop();
    for(unsigned seed=1;seed<=250;++seed) interleave(seed);
    std::puts("OK  250 seeded schedules with nonaligned writes and repeated restarts");
}
