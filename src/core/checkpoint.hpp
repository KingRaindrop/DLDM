#pragma once
#include "core.hpp"
#include <array>
#include <bcrypt.h>
#include <algorithm>
#include <shared_mutex>

namespace dldm {

// Only positive evidence of an invalid checkpoint consumes a failed
// publication marker. Transient file and network errors leave it intact.
struct InvalidCheckpoint : Error { using Error::Error; };

// Hash from the lane's write buffer, never reread a growing partial at every
// flush. A lane extends its last digest while its writes remain contiguous.
// Only a true seek starts another record. Rows are retired with the checkpoint.
class CheckpointIntegrity {
public:
    static constexpr auto invalidData="Saved data changed or incomplete. Retry from the start.";
private:
    struct Provider {
        BCRYPT_ALG_HANDLE handle=nullptr;
        Provider() {
            if(BCryptOpenAlgorithmProvider(&handle,BCRYPT_SHA256_ALGORITHM,nullptr,BCRYPT_HASH_REUSABLE_FLAG)<0)
                throw Error("Initialize checkpoint SHA-256");
        }
        ~Provider() { BCryptCloseAlgorithmProvider(handle,0); }
    };
    struct Hash {
        BCRYPT_HASH_HANDLE value=nullptr;
        Hash()=default;
        Hash(const Hash&)=delete;
        ~Hash() { clear(); }
        void clear() {
            if(value) BCryptDestroyHash(value);
            value=nullptr;
        }
        void add(const void* data,DWORD n) {
            static const Provider provider;
            if(!value&&BCryptCreateHash(provider.handle,&value,nullptr,0,nullptr,0,BCRYPT_HASH_REUSABLE_FLAG)<0)
                throw Error("Create checkpoint SHA-256");
            if(BCryptHashData(value,(PUCHAR)data,n,0)<0) throw Error("Update checkpoint SHA-256");
        }
        // Finish resets a reusable CNG hash. Only an unfinished extent at an
        // intermediate checkpoint needs a copy of the hash state.
        string finish() {
            UCHAR bytes[32];
            if(BCryptFinishHash(value,bytes,sizeof(bytes),0)<0) throw Error("Finalize checkpoint SHA-256");
            constexpr char hex[]="0123456789abcdef";
            string result(64,'0');
            unsigned i=0;
            for(auto b:bytes) { result[i++]=hex[b>>4]; result[i++]=hex[b&15]; }
            return result;
        }
        string snapshot() const {
            Hash copy;
            if(BCryptDuplicateHash(value,&copy.value,nullptr,0,0)<0)
                throw Error("Copy checkpoint SHA-256");
            return copy.finish();
        }
    };
    struct Record { i64 begin,end; string digest; };
    struct Stream {
        Hash hash;
        i64 begin=0,end=0;
        bool dirty=false;
        std::vector<Record> sealed;
        void append(i64 pos,const void* data,DWORD n) {
            if(pos!=end) {
                if(dirty) sealed.push_back({begin,end,hash.finish()});
                else hash.clear(); // the previous snapshot already persisted this extent
                begin=end=pos;
            }
            hash.add(data,n);
            end+=n;
            dirty=true;
        }
    };
    std::array<Stream,16> streams;
    std::vector<Record> pending;
public:
    // The coordinator holds this exclusively ONLY to copy a durable snapshot.
    // Lanes hash in parallel. Never hold this across file or database I/O.
    // MinGW winpthreads shared_mutex left two semaphore handles per job
    // on this target. An SRW lock is in-place and needs no kernel handles.
    class Gate {
        SRWLOCK lock_=SRWLOCK_INIT;
    public:
        Gate()=default;
        Gate(const Gate&)=delete;
        Gate& operator=(const Gate&)=delete;
        void lock() noexcept { AcquireSRWLockExclusive(&lock_); }
        void unlock() noexcept { ReleaseSRWLockExclusive(&lock_); }
        void lock_shared() noexcept { AcquireSRWLockShared(&lock_); }
        void unlock_shared() noexcept { ReleaseSRWLockShared(&lock_); }
    } gate;
    void append(int lane,i64 pos,const void* data,DWORD n) {
        streams.at(lane).append(pos,data,n);
    }
    void capture(bool final=false) {
        for(auto& s:streams) {
            for(auto& row:s.sealed) pending.push_back(std::move(row));
            s.sealed.clear();
            if(s.dirty) {
                pending.push_back({s.begin,s.end,final?s.hash.finish():s.hash.snapshot()});
                s.dirty=false;
            }
        }
    }
    // Same transaction as jobs.positions, after FlushFileBuffers.
    void save(DB& db,const string& id) {
        if(pending.empty()) return;
        Query q(db.raw(),"INSERT OR REPLACE INTO checkpoint_hashes(id,first,stop,sha) VALUES(?,?,?,?)");
        for(const auto& p:pending) {
            q.args(id,p.begin,p.end,p.digest);
            q.row();
            q.reset();
        }
    }
    void committed() { pending.clear(); }

    // Verify exactly the union of durable ranges, ignoring stale bytes in
    // holes after a crash. Do not pin a SQLite read snapshot for slow disks.
    // Return true when the entire remote comparison was already performed.
    template<typename Check> bool verify(DB& db,const string& id,HANDLE file,const Remote& remote,
                                         const std::vector<std::pair<i64,i64>>& regions,Check check,
                                         CheckPayload& rechecking,bool compareTarget=false) {
        if(regions.empty()) return false;
        const bool legacy=db.scalar("SELECT 1 FROM checkpoint_hashes WHERE id=? LIMIT 1",id).empty();
        if(legacy)
            compareSaved(file,remote,regions,rechecking,compareTarget?CheckScope::migrateTarget:CheckScope::bounded);
        Query q(db.raw(),"SELECT stop,sha FROM checkpoint_hashes WHERE id=? AND first=?");
        Hash hash;
        std::vector<BYTE> buffer(256*KiB);
        i64 nextCheck=0;
        for(auto [begin,end]:regions) {
            LARGE_INTEGER pos{};
            pos.QuadPart=begin;
            if(!SetFilePointerEx(file,pos,nullptr,FILE_BEGIN)) osError("Seek partial for verification");
            while(begin<end) {
                i64 stop=end;
                string expected;
                if(!legacy) {
                    q.args(id,begin);
                    if(!q.row()||q.num(0)<=begin||q.num(0)>end) throw InvalidCheckpoint(invalidData);
                    stop=q.num(0);
                    expected=q.text(1);
                    q.reset();
                }
                for(i64 off=begin;off<stop;) {
                    if(nextCheck<=0) { check(); nextCheck=16*MiB; }
                    DWORD n=0,amount=DWORD(std::min<i64>(buffer.size(),stop-off));
                    if(!ReadFile(file,buffer.data(),amount,&n,nullptr)) osError("Verify partial data");
                    if(n!=amount) throw InvalidCheckpoint(invalidData);
                    hash.add(buffer.data(),n);
                    off+=n;
                    nextCheck-=n;
                }
                if(legacy) pending.push_back({begin,stop,hash.finish()});
                else if(expected!=hash.finish()) throw InvalidCheckpoint(invalidData);
                begin=stop;
            }
        }
        // Reject invalid local digests before downloading an entire old
        // checkpoint again. A valid digest alone never proves target identity.
        if(!legacy&&compareTarget)
            compareSaved(file,remote,regions,rechecking,CheckScope::migrateTarget);
        return legacy||compareTarget;
    }
};
} // namespace dldm
