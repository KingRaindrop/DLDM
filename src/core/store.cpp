#include "core.hpp"
#include <algorithm>
#include <array>
#include <bitset>
#include <climits>
#include <cstdio>
#include <fcntl.h>
#include <io.h>
#include <memory>
#include <optional>

// WinSQLite exports this function even when the generic MinGW SQLite
// header omits the platform-specific declarations.
#ifndef SQLITE_WIN32_TEMP_DIRECTORY_TYPE
#define SQLITE_WIN32_TEMP_DIRECTORY_TYPE 2
extern "C" int sqlite3_win32_set_directory8(unsigned long,const char*);
#endif

namespace dldm {
Query::Query(sqlite3* conn,const char* sql):db(conn) {
    int rc=sqlite3_prepare_v2(db,sql,-1,&stmt,nullptr);
    if(rc!=SQLITE_OK) throw DbError(db,rc);
}
void Query::bind(const string& s) {
    if(sqlite3_bind_text(stmt,index++,s.c_str(),int(s.size()),SQLITE_TRANSIENT)!=SQLITE_OK)
        throw Error(sqlite3_errmsg(db));
}
void Query::bind(i64 v) {
    if(sqlite3_bind_int64(stmt,index++,v)!=SQLITE_OK) throw Error(sqlite3_errmsg(db));
}
bool Query::row() {
    int rc=sqlite3_step(stmt);
    if(rc==SQLITE_ROW) return true;
    if(rc!=SQLITE_DONE) throw DbError(db,rc);
    return false;
}
string Query::text(int col) const {
    auto p=sqlite3_column_text(stmt,col);
    return p?string(reinterpret_cast<const char*>(p),sqlite3_column_bytes(stmt,col)):string();
}

// First open of a legacy queue builds the indexes and counts in one transaction.
// Normal opens, including worker connections, don't contend for a migration lock.
static void migrateQueue(DB& db) {
    const char* installed="SELECT 1 FROM sqlite_master WHERE type='table' AND name='queue_catalog'";
    if(!db.scalar(installed).empty()) return;
    Tx tx(db);
    if(db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='queue_counts'").empty()) {
        db.exec("CREATE INDEX jobs_state ON jobs(state)");
        db.exec("CREATE INDEX jobs_cleanup ON jobs(state) WHERE state='canceled' AND filekey<>''");
        db.exec("CREATE INDEX jobs_destination ON jobs(path COLLATE NOCASE) WHERE state NOT IN ('completed','canceled')");
        db.exec("CREATE TABLE queue_counts(state TEXT PRIMARY KEY, n INTEGER NOT NULL, "
                "revision INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID");
        db.exec("INSERT INTO queue_counts(state,n) SELECT state,count(*) FROM jobs GROUP BY state");

        // Keep zero-count states so revisions never go backwards.
        const string add="INSERT OR IGNORE INTO queue_counts(state,n) VALUES(NEW.state,0); "
                         "UPDATE queue_counts SET n=n+1,revision=revision+1 WHERE state=NEW.state; ";
        const string remove="UPDATE queue_counts SET n=n-1,revision=revision+1 WHERE state=OLD.state; ";
        db.exec(("CREATE TRIGGER queue_insert AFTER INSERT ON jobs BEGIN "+add+"END").c_str());
        db.exec(("CREATE TRIGGER queue_delete AFTER DELETE ON jobs BEGIN "+remove+"END").c_str());
        db.exec(("CREATE TRIGGER queue_update AFTER UPDATE OF state,id,path,host,rowid ON jobs "
                 "WHEN NEW.state<>OLD.state OR NEW.id<>OLD.id OR NEW.path<>OLD.path OR NEW.host IS NOT OLD.host "
                 "OR NEW.rowid<>OLD.rowid BEGIN "+remove+add+"END").c_str());
    }
    if(db.scalar(installed).empty()) {
        // A state transition changes group membership, but usually leaves the
        // all-jobs search unchanged. Track it separately from static row edits.
        db.exec("CREATE TABLE queue_catalog(membership INTEGER NOT NULL,details INTEGER NOT NULL)");
        db.exec("INSERT INTO queue_catalog VALUES(0,0)");
        db.exec("CREATE TRIGGER catalog_insert AFTER INSERT ON jobs WHEN NEW.state<>'ready' "
                "BEGIN UPDATE queue_catalog SET membership=membership+1; END");
        db.exec("CREATE TRIGGER catalog_delete AFTER DELETE ON jobs WHEN OLD.state<>'ready' "
                "BEGIN UPDATE queue_catalog SET membership=membership+1; END");
        db.exec("CREATE TRIGGER catalog_update AFTER UPDATE OF state,id,path,host,rowid ON jobs "
                "WHEN (NEW.state='ready')<>(OLD.state='ready') OR NEW.id<>OLD.id OR NEW.path<>OLD.path "
                "OR NEW.host IS NOT OLD.host OR NEW.rowid<>OLD.rowid "
                "BEGIN UPDATE queue_catalog SET membership=membership+1; END");
        // Includes the final durable checkpoint after pause/requeue. Running
        // progress and transfer_stats writes never write any counter pages.
        db.exec("CREATE TRIGGER catalog_details AFTER UPDATE OF secret,rate,error,requested,size,"
                "done,speed,segments,resumable ON jobs WHEN NEW.state<>'running' AND NEW.state=OLD.state "
                "BEGIN UPDATE queue_catalog SET details=details+1; END");
    }
    tx.commit();
}
// Old builds and imports can still write rows without a filename key. Keep
// the index usable by stock SQLite and only convert missing names on demand.
static void migrateDestinations(DB& db) {
    constexpr auto installed="SELECT 1 FROM sqlite_master WHERE type='trigger' AND name='repair_leaf_update'";
    if(!db.scalar(installed).empty()) return;
    Tx tx(db);
    if(db.scalar("SELECT 1 FROM sqlite_master WHERE type='index' AND name='jobs_leaf'").empty()) {
        if(db.scalar("SELECT 1 FROM pragma_table_info('jobs') WHERE name='leafkey'").empty())
            db.exec("ALTER TABLE jobs ADD COLUMN leafkey TEXT");
        db.exec("CREATE INDEX jobs_leaf ON jobs(leafkey) WHERE state NOT IN ('completed','canceled')");
        db.exec("CREATE TRIGGER invalidate_leaf AFTER UPDATE OF path ON jobs "
                "WHEN NEW.path<>OLD.path AND OLD.leafkey IS NOT NULL AND NEW.leafkey IS OLD.leafkey "
                "BEGIN UPDATE jobs SET leafkey=NULL WHERE id=NEW.id; END");
    }
    if(db.scalar("SELECT 1 FROM sqlite_master WHERE type='trigger' AND name='job_attempt'").empty()) {
        if(db.scalar("SELECT 1 FROM pragma_table_info('jobs') WHERE name='attempt'").empty())
            db.exec("ALTER TABLE jobs ADD COLUMN attempt INTEGER NOT NULL DEFAULT 0");
        // Also covers a resume performed by an older client. A worker's
        // probing -> queued deferral stays in the same attempt.
        // Use simple comparisons. Windows SQLite can materialize an IN
        // list again on every trigger invocation during a bulk pause.
        db.exec("CREATE TRIGGER job_attempt AFTER UPDATE OF state ON jobs "
                "WHEN (OLD.state='failed' OR OLD.state='paused' OR OLD.state='completed' OR OLD.state='canceled') "
                "AND OLD.state<>NEW.state AND NEW.attempt=OLD.attempt "
                "BEGIN UPDATE jobs SET attempt=OLD.attempt+1 WHERE rowid=NEW.rowid; END");
    }
    if(db.scalar(installed).empty()) {
        // A previous writer may have indexed an imported forward-slash
        // path as the entire filename. Repair the active index once.
        db.exec("UPDATE jobs INDEXED BY jobs_leaf SET leafkey=NULL "
                "WHERE state NOT IN ('completed','canceled') AND instr(leafkey,'/')>0");
        // A slash cannot be a real leaf. Use it as a pending marker for
        // older writers so they won't endlessly reindex the same NULL keys.
        db.exec("CREATE TRIGGER repair_leaf_insert AFTER INSERT ON jobs "
                "WHEN instr(NEW.leafkey,'/')>0 AND NEW.leafkey<>'/' "
                "BEGIN UPDATE jobs SET leafkey='/' WHERE rowid=NEW.rowid; END");
        db.exec("CREATE TRIGGER repair_leaf_update AFTER UPDATE OF leafkey ON jobs "
                "WHEN instr(NEW.leafkey,'/')>0 AND NEW.leafkey<>'/' "
                "BEGIN UPDATE jobs SET leafkey='/' WHERE rowid=NEW.rowid; END");
    }
    tx.commit();
}

// Tag inserts only while clear-all snapshots are outstanding. This includes
// a restore that supplies an old row verbatim. Never trust an imported tag.
static constexpr auto importsInstalled=
    "SELECT 1 FROM sqlite_master WHERE type='trigger' AND name='job_birth'";

static void migrateImports(DB& db) {
    if(!db.scalar(importsInstalled).empty()) return;
    Tx tx(db);
    if(db.scalar(importsInstalled).empty()) {
        db.exec("ALTER TABLE queue_catalog ADD COLUMN clearing INTEGER NOT NULL DEFAULT 0");
        db.exec("ALTER TABLE queue_catalog ADD COLUMN cleared INTEGER NOT NULL DEFAULT 0");
        if(db.scalar("SELECT 1 FROM pragma_table_info('jobs') WHERE name='birth'").empty())
            db.exec("ALTER TABLE jobs ADD COLUMN birth INTEGER NOT NULL DEFAULT 0");
        else db.exec("UPDATE jobs SET birth=0 WHERE birth<>0");
        if(db.scalar("SELECT 1 FROM pragma_table_info('jobs') WHERE name='leaf_dirty'").empty())
            db.exec("ALTER TABLE jobs ADD COLUMN leaf_dirty INTEGER NOT NULL DEFAULT 1");
        else db.exec("UPDATE jobs SET leaf_dirty=1 WHERE leaf_dirty=0");
        db.exec("CREATE TRIGGER job_birth AFTER INSERT ON jobs "
                "WHEN NEW.birth<>0 OR (SELECT clearing>cleared FROM queue_catalog) "
                "BEGIN UPDATE jobs SET birth=(SELECT clearing FROM queue_catalog) WHERE rowid=NEW.rowid; END");
        // A stock SQLite client cannot reproduce Windows invariant Unicode
        // casing. Revalidate even plausible nonempty imports in choosePath.
        // Keep old writers' updates visible to them so their lazy indexing
        // loops can terminate. Only our indexer clears the dirty bit.
        db.exec("CREATE TRIGGER import_leaf AFTER INSERT ON jobs "
                "WHEN NEW.leafkey IS NOT NULL OR NEW.leaf_dirty<>1 "
                "BEGIN UPDATE jobs SET leafkey=NULL,leaf_dirty=1 WHERE rowid=NEW.rowid; END");
        db.exec("CREATE TRIGGER dirty_leaf AFTER UPDATE OF path,leafkey ON jobs "
                "WHEN NEW.leaf_dirty=0 AND (NEW.path<>OLD.path OR "
                "(OLD.leaf_dirty=0 AND NEW.leafkey IS NOT OLD.leafkey)) "
                "BEGIN UPDATE jobs SET leaf_dirty=1 WHERE rowid=NEW.rowid; END");
        // NULL keys are already covered by jobs_leaf. Keep just untrusted
        // non-NULL keys in this small secondary index.
        db.exec("CREATE INDEX jobs_dirty_leaf ON jobs(leaf_dirty) WHERE leaf_dirty=1 "
                "AND leafkey IS NOT NULL AND state NOT IN ('completed','canceled')");
    }
    tx.commit();
}

bool DB::migrationPending() {
    // A writer may upgrade the database while a long-lived view is open.
    if(pending&&!scalar(importsInstalled).empty()) pending=false;
    return pending;
}

DB::DB(Mode mode) {
    string dbPath=utf8(join(home(),L"queue.db"));
    try {
        if(sqlite3_open(dbPath.c_str(),&db)!=SQLITE_OK) throw Error("Cannot open queue database");
        sqlite3_busy_timeout(db,busyTimeoutMs);
        // A catalog-backed queue already supports list and view. Let the
        // next writer own the upgrade instead of racing it for a writer lock.
        // Empty and pre-catalog profiles still need their initial tables.
        if(mode==Inspect&&!scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='queue_catalog'").empty()) {
            pending=scalar(importsInstalled).empty();
            // The view can still recover an abandoned worker on this connection.
            exec("PRAGMA synchronous=FULL");
            return;
        }
        exec("PRAGMA journal_mode=WAL");
        exec("PRAGMA synchronous=FULL");
        exec(R"(CREATE TABLE IF NOT EXISTS jobs(
          id TEXT PRIMARY KEY, secret TEXT NOT NULL, path TEXT NOT NULL, host TEXT,
          automatic INTEGER, source INTEGER, requested INTEGER, rate INTEGER, sha TEXT,
          state TEXT NOT NULL, error TEXT DEFAULT '', done INTEGER DEFAULT 0,
          speed INTEGER DEFAULT 0, size INTEGER DEFAULT -1, etag TEXT DEFAULT '',
          resumable INTEGER DEFAULT 0, segments INTEGER DEFAULT 1, positions TEXT DEFAULT '',
          filekey TEXT DEFAULT '', effective TEXT DEFAULT '', publishing INTEGER DEFAULT 0,
          created INTEGER DEFAULT (strftime('%s','now'))
        ))");
        // A normal publish, crash recovery and cancellation all retire the
        // protected proxy in the same transaction as the terminal state.
        exec(R"(CREATE TRIGGER IF NOT EXISTS retire_socks5 AFTER UPDATE OF state ON jobs
          WHEN NEW.state IN ('completed','canceled') AND substr(OLD.secret,1,7)='socks5:'
          BEGIN UPDATE jobs SET secret='socks5:' WHERE id=NEW.id; END)");
        exec(R"(CREATE TABLE IF NOT EXISTS transfer_stats(
          id TEXT PRIMARY KEY, target INTEGER, active INTEGER, peak INTEGER,
          requests INTEGER, splits INTEGER, steals INTEGER, backoffs INTEGER, growths INTEGER
        ))");
        exec(R"(CREATE TABLE IF NOT EXISTS checkpoint_hashes(
          id TEXT NOT NULL, first INTEGER NOT NULL, stop INTEGER NOT NULL, sha TEXT NOT NULL,
          PRIMARY KEY(id,first)) WITHOUT ROWID)");
        exec(R"(CREATE TRIGGER IF NOT EXISTS retire_checkpoint AFTER UPDATE OF positions,state ON jobs
          WHEN OLD.positions<>'' AND (NEW.positions='' OR NEW.state='canceled')
          BEGIN DELETE FROM checkpoint_hashes WHERE id=OLD.id; END)");
        migrateQueue(*this);
        migrateDestinations(*this);
        // Migration traffic is not new download progress. Keep it separate
        // from the durable resume cursor and retire it even on an old client's
        // pause, cancellation or worker recovery.
        exec(R"(CREATE TABLE IF NOT EXISTS verification(
          id TEXT PRIMARY KEY, attempt INTEGER NOT NULL, checked INTEGER NOT NULL,
          total INTEGER NOT NULL) WITHOUT ROWID)");
        exec(R"(CREATE TRIGGER IF NOT EXISTS retire_verification AFTER UPDATE OF state ON jobs
          WHEN OLD.state='probing' AND NEW.state<>'probing'
          BEGIN DELETE FROM verification WHERE id=OLD.id; END)");
        migrateImports(*this);
    } catch(...) { if(db) sqlite3_close(db); throw; }
}

wstring partial(const wstring& path,const string& id,const string& expectedFileId) {
    if(!validId(id)) throw Error("Invalid task ID");
    const auto start=path.find_last_of(L"\\/")+1;
    const auto leaf=L".dldm-"+wide(id)+L".part";
    auto current=path.substr(0,start)+leaf;
    if(expectedFileId.empty()||!start||path[start-1]!=L'/') return current;
    // Old writers used only the last backslash, possibly placing the file
    // in their working directory. Absence in ours proves nothing. Do not
    // forget a key or recreate a file unless we locate its original owner.
    // The caller must still recheck the handle used for the actual operation.
    auto matches=[&](const wstring& name) {
        Handle file(CreateFileW(name.c_str(),FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,nullptr,OPEN_EXISTING,
            FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
        if(!file) return false;
        try { return fileId(file)==expectedFileId; }
        catch(const Error&) { return false; }
    };
    if(matches(current)) return current;
    auto legacy=path.substr(0,path.find_last_of(L'\\')+1)+leaf;
    if(matches(legacy)) return legacy;
    throw Error("Cannot locate the original partial file");
}

// Keep internal names private to their own profile. Compare directory handles
// so a junction, short name or differently cased drive cannot bypass it.
static BY_HANDLE_FILE_INFORMATION directoryInfo(const wstring& dir) {
    Handle h(CreateFileW(dir.c_str(),FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,nullptr,OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,nullptr));
    BY_HANDLE_FILE_INFORMATION info{};
    if(!h||!GetFileInformationByHandle(h,&info)) osError("Check destination directory");
    return info;
}

void checkDestination(const wstring& path) {
    auto sep=path.find_last_of(L"\\/");
    const auto leaf=path.substr(sep+1);
    bool reserved=false;
    for(auto name:{L"theme.txt",L"accent.txt",L"language.txt",L"downloads.dat",
                   L"diagnostics.txt",L"desktop-crash.txt",L"worker-crash.txt",L"tray-crash.txt",
                   L"worker.lock",L"desktop.session",L"tray.session",L"queue.db",L"queue.db-wal",
                   L"queue.db-shm",L"queue.db-journal"}) {
        if(CompareStringOrdinal(leaf.c_str(),-1,name,-1,TRUE)==CSTR_EQUAL) {
            reserved=true;
            break;
        }
    }
    if(!reserved&&leaf.size()>4&&CompareStringOrdinal(leaf.c_str()+leaf.size()-4,-1,L".tmp",-1,TRUE)==CSTR_EQUAL) {
        for(auto prefix:{L"theme.txt.",L"accent.txt.",L"language.txt.",L"downloads.dat.",L"diagnostics."}) {
            const auto length=wcslen(prefix);
            if(leaf.size()>length+4&&CompareStringOrdinal(leaf.c_str(),int(length),prefix,-1,TRUE)==CSTR_EQUAL&&
               leaf.find_first_not_of(L"0123456789",length)==leaf.size()-4) {
                reserved=true;
                break;
            }
        }
    }
    if(!reserved) return;
    auto src=directoryInfo(home());
    auto dest=directoryInfo(path.substr(0,sep==2?3:sep));
    if(src.dwVolumeSerialNumber==dest.dwVolumeSerialNumber&&
       src.nFileIndexLow==dest.nFileIndexLow&&src.nFileIndexHigh==dest.nFileIndexHigh)
        throw Error("Reserved DLDM profile path. Choose another folder or filename.");
}

namespace {
// Older MinGW headers lack FileCaseSensitiveInfo (FILE_INFO_BY_HANDLE_CLASS 23).
// NTFS can enable it per directory. On an unsupported volume retain ordinary
// case-insensitive Windows semantics.
bool caseSensitive(const wstring& dir) {
    Handle folder(CreateFileW(dir.c_str(),FILE_READ_ATTRIBUTES,
        FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,nullptr,OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS,nullptr));
    DWORD flags=0;
    return folder&&GetFileInformationByHandleEx(folder,static_cast<FILE_INFO_BY_HANDLE_CLASS>(23),
                                                 &flags,sizeof(flags))&&(flags&1);
}
// Directory spelling is not identity (8.3 paths, junctions, drive aliases).
// Resolve only matching basenames, at the time the reservation is checked.
bool sameDirectory(const wstring& a,const wstring& b,std::optional<BY_HANDLE_FILE_INFORMATION>& current) {
    if(a==b) return true;
    try {
        if(!current) current=directoryInfo(a);
        const auto& x=*current;
        const auto y=directoryInfo(b);
        return x.dwVolumeSerialNumber==y.dwVolumeSerialNumber&&
               x.nFileIndexHigh==y.nFileIndexHigh&&x.nFileIndexLow==y.nFileIndexLow;
    } catch(const Error&) {
        // A disconnected destination must not block unrelated directories.
        return CompareStringOrdinal(a.c_str(),-1,b.c_str(),-1,TRUE)==CSTR_EQUAL;
    }
}

// For a popular leaf in many sibling folders, one NTFS enumeration gives
// both the long and 8.3 names of all possible aliases. Never cache this
// across reservations. Junctions, matching file IDs and inconclusive
// listings still go through the handle comparison above.
struct SiblingGroup {
    wstring parent;
    unsigned seen=0;
    bool complete=false;
    std::vector<wstring> possible;

    bool scan(const BY_HANDLE_FILE_INFORMATION& target) {
        Handle folder(CreateFileW(parent.c_str(),FILE_LIST_DIRECTORY|FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,nullptr,OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS,nullptr));
        wchar_t fs[32]{};
        if(!folder||!GetVolumeInformationByHandleW(folder,nullptr,0,nullptr,nullptr,nullptr,fs,32)
           ||wcscmp(fs,L"NTFS")!=0) return false;
        std::vector<unsigned long long> buffer(8192);
        int remaining=16384;
        while(GetFileInformationByHandleEx(folder,FileIdBothDirectoryInfo,buffer.data(),
                                            DWORD(buffer.size()*sizeof(buffer[0])))) {
            auto data=reinterpret_cast<const BYTE*>(buffer.data());
            for(;;) {
                const auto& entry=*reinterpret_cast<const FILE_ID_BOTH_DIR_INFO*>(data);
                if(--remaining<0||possible.size()>64||entry.ShortNameLength<0||
                   size_t(entry.ShortNameLength)>sizeof(entry.ShortName)) return false;
                if((entry.FileAttributes&FILE_ATTRIBUTE_REPARSE_POINT)||!entry.FileId.QuadPart||
                   (entry.FileId.LowPart==target.nFileIndexLow&&DWORD(entry.FileId.HighPart)==target.nFileIndexHigh)) {
                    possible.emplace_back(entry.FileName,entry.FileNameLength/sizeof(wchar_t));
                    if(entry.ShortNameLength)
                        possible.emplace_back(entry.ShortName,entry.ShortNameLength/sizeof(wchar_t));
                }
                if(!entry.NextEntryOffset) break;
                data+=entry.NextEntryOffset;
            }
        }
        return GetLastError()==ERROR_NO_MORE_FILES;
    }
};

// A reservation can contain several interleaved groups. Keep the frequent
// parents, but bound the number of full enumerations and their lifetime.
class SiblingIndex {
    std::array<SiblingGroup,4> groups;
public:
    bool distinct(const wstring& dir,const std::optional<BY_HANDLE_FILE_INFORMATION>& current) {
        if(!current||dir.size()<=3||dir.back()!=L'\\') return false;
        auto start=dir.find_last_of(L'\\',dir.size()-2)+1;
        if(start<3||start>=dir.size()-1||dir[dir.size()-2]==L'.'||dir[dir.size()-2]==L' '||
           dir.find_first_of(L":/",start)!=wstring::npos) return false;
        // Even a few reservations may share a parent with thousands of
        // unrelated files. Only enumerate after enough matching siblings.
        constexpr unsigned threshold=64;
        auto found=std::find_if(groups.begin(),groups.end(),[&](const auto& g) {
            return start==g.parent.size() && dir.compare(0,start,g.parent)==0;
        });
        if(found==groups.end()) {
            found=std::min_element(groups.begin(),groups.end(),[](const auto& a,const auto& b) {
                return a.seen<b.seen;
            });
            if(found->seen>=threshold) return false;
            found->parent=dir.substr(0,start);
            found->seen=0;
        }
        if(found->seen<threshold&&++found->seen==threshold) found->complete=found->scan(*current);
        if(!found->complete) return false;
        for(const auto& name:found->possible) {
            int order=CompareStringOrdinal(dir.data()+start,int(dir.size()-start-1),name.c_str(),-1,TRUE);
            if(!order||order==CSTR_EQUAL) return false;
        }
        return true;
    }
};

constexpr unsigned nameLimit=10000;

// Only record positive, exact matches for the numbered names we generate.
// Other spellings (case, Unicode, 8.3) and all gaps still require an OS
// lookup. The bitmap belongs to this reservation, never to a later add.
static void numberedFiles(std::bitset<nameLimit>& occupied,const wstring& prefix,
                          const wstring& name,size_t dot) {
    WIN32_FIND_DATAW data{};
    HANDLE search=FindFirstFileExW((prefix+L"*").c_str(),FindExInfoBasic,&data,
                                    FindExSearchNameMatch,nullptr,FIND_FIRST_EX_LARGE_FETCH);
    if(search==INVALID_HANDLE_VALUE) return;
    unsigned remaining=16384;
    do {
        const auto p=data.cFileName;
        auto length=wcslen(p);
        if(length<name.size()+4||length>name.size()+7||wcsncmp(p,name.c_str(),dot)||
           p[dot]!=L' '||p[dot+1]!=L'('||p[dot+2]<L'1'||p[dot+2]>L'9') continue;
        const auto end=length-(name.size()-dot)-1;
        if(p[end]!=L')'||wcscmp(p+end+1,name.c_str()+dot)) continue;
        unsigned number=0;
        for(size_t i=dot+2;i<end;++i) {
            if(p[i]<L'0'||p[i]>L'9') { number=0; break; }
            number=number*10+(p[i]-L'0');
        }
        if(number&&number<nameLimit) occupied[number]=true;
    } while(--remaining&&FindNextFileW(search,&data));
    FindClose(search);
}

struct NameUnavailable : Error { using Error::Error; };

void indexLegacyNames(DB& db) {
    Query missing(db.raw(),"SELECT rowid,path FROM jobs INDEXED BY jobs_leaf WHERE leafkey IS NULL "
                           "AND state NOT IN ('completed','canceled') UNION ALL "
                           "SELECT rowid,path FROM jobs INDEXED BY jobs_dirty_leaf WHERE leaf_dirty=1 AND leafkey IS NOT NULL "
                           "AND state NOT IN ('completed','canceled') LIMIT 256");
    Query save(db.raw(),"UPDATE jobs SET leafkey=?,leaf_dirty=0 WHERE rowid=?");
    std::vector<std::pair<i64,string>> batch;
    do {
        batch.clear();
        while(missing.row()) batch.emplace_back(missing.num(0),leafKey(wide(missing.text(1))));
        missing.reset();
        for(const auto& [row,key]:batch) {
            save.args(key,row);
            save.row();
            save.reset();
        }
    } while(batch.size()==256);
}
}

string leafKey(const wstring& path) {
    const auto name=path.substr(path.find_last_of(L"\\/")+1);
    if(name.empty()) return {};
    wstring key(name.size(),L'\0');
    const int n=LCMapStringEx(LOCALE_NAME_INVARIANT,LCMAP_UPPERCASE,name.data(),int(name.size()),
                              key.data(),int(key.size()),nullptr,nullptr,0);
    if(!n) osError("Cannot normalize destination name");
    key.resize(n);
    return utf8(key);
}

wstring choosePath(DB& db,const wstring& dir,const wstring& name,const string& id,const wstring& fallback) {
    safeName(name);
    checkDestination(join(dir,name));
    auto dot=name.find_last_of(L'.');
    if(dot==wstring::npos||dot==0) dot=name.size();
    indexLegacyNames(db);
    const bool sensitive=caseSensitive(dir);
    const auto prefix=join(dir,L"");
    std::optional<BY_HANDLE_FILE_INFORMATION> current;
    SiblingIndex siblings;
    wstring lastOther;
    // Test the previous collision's source first. Runs of reserved names
    // skip disk I/O, and runs of existing files skip the index lookup.
    bool diskFirst=false;
    unsigned diskHits=0;
    const bool partialTooLong=partial(prefix,id).size()+17>=MAX_PATH;
    std::bitset<nameLimit> occupied;
    Query paths(db.raw(),"SELECT path FROM jobs INDEXED BY jobs_leaf WHERE leafkey=? "
                         "AND state NOT IN ('completed','canceled') AND id<>?");
    for(unsigned i=0;i<nameLimit;++i) {
        if(occupied[i]) continue;
        auto leaf=i?name.substr(0,dot)+L" ("+std::to_wstring(i)+L")"+name.substr(dot):name;
        auto path=prefix+leaf;
        if(path.size()>=MAX_PATH||partialTooLong) {
            if(!fallback.empty()) return fallback;
            throw NameUnavailable("Destination path too long");
        }
        if(diskFirst&&exists(path)) {
            if(++diskHits==64) numberedFiles(occupied,prefix,name,dot);
            continue;
        }
        paths.args(leafKey(leaf),id);
        bool taken=false;
        while(paths.row()) {
            auto other=wide(paths.text(0));
            const auto offset=other.find_last_of(L"\\/")+1;
            if(CompareStringOrdinal(other.c_str()+offset,-1,leaf.c_str(),-1,!sensitive)!=CSTR_EQUAL)
                continue;
            other.resize(offset);
            std::replace(other.begin(),other.end(),L'/',L'\\');
            if(other==lastOther) continue;
            if(prefix==other||(!siblings.distinct(other,current)&&sameDirectory(prefix,other,current))) {
                taken=true;
                break;
            }
            lastOther=std::move(other);
        }
        if(!taken&&(diskFirst||!exists(path))) return path;
        diskFirst=!taken;
        paths.reset();
    }
    if(!fallback.empty()) return fallback;
    throw NameUnavailable("No free filename available");
}
static wstring suggestName(const wstring& url,const Remote* r,const wstring& dir) {
    if(r&&!r->filename.empty()&&join(dir,r->filename).size()<MAX_PATH) {
        try { return safeName(r->filename); } catch(const Error&) {}
    }
    auto base=url.substr(0,url.find_first_of(L"?#"));
    auto pos=base.find_last_of(L'/');
    if(pos!=wstring::npos&&pos>base.find(L"://")+2&&pos+1<base.size()) {
        auto leaf=base.substr(pos+1);
        if(join(dir,leaf).size()<MAX_PATH) {
            try { return safeName(leaf); } catch(const Error&) {}
        }
    }
    return L"download.bin";
}
string enqueue(DB& db,const Input& in,const Remote* prepared) {
    validateUrl(in.url);
    if(!validId(in.id)) throw Error("Invalid task ID");
    auto dir=directory(in.dir.empty()?downloads():in.dir);
    string secret=protectLink(db,in);
    auto name=in.name.empty()?suggestName(in.url,prepared,dir):in.name;
    Tx tx(db);
    // Serialize the final cancellation check and ready insert with abort.
    // A delayed network response must never reclaim a released destination.
    if(prepared) checkBrowserPrepare(db,in.id);
    wstring path;
    try { path=choosePath(db,dir,name,in.id); }
    catch(const NameUnavailable&) {
        // The native host may already have a server suggestion at enqueue.
        // Allow a shorter automatic name, never change an explicit one.
        if(!in.name.empty()) throw;
        const auto original=suggestName(in.url,nullptr,dir);
        path=choosePath(db,dir,original==name?L"download.bin":original,in.id);
    }
    if(prepared) {
        // Verify that a new file is writable before the extension cancels its copy.
        Handle check(CreateFileW(partial(path,in.id).c_str(),GENERIC_WRITE|DELETE,0,nullptr,CREATE_NEW,
            FILE_FLAG_DELETE_ON_CLOSE|FILE_ATTRIBUTE_TEMPORARY,nullptr));
        if(!check) osError("Cannot create a file in Downloads");
        ULARGE_INTEGER available{};
        if(prepared->size>0&&GetDiskFreeSpaceExW(dir.c_str(),&available,nullptr,nullptr)&&
           i64(available.QuadPart)<prepared->size) throw Error("Not enough free space");
    }
    db.exec("INSERT INTO jobs(id,secret,path,host,automatic,source,requested,rate,sha,state,size,etag,resumable) "
            "VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)",
            in.id,secret,utf8(path),displayHost(in.url),in.name.empty()&&!prepared,in.source,in.segments,
            in.limit,in.sha,string(prepared?"ready":"queued"),prepared?prepared->size:-1,
            prepared?utf8(prepared->etag):string(),prepared&&prepared->ranges);
    tx.commit();
    return in.id;
}

namespace {
bool historyTempDirectory(const wstring& profile) {
    // The generated SQLite temp name needs more room than "queue.db-wal".
    // Prefer the profile (even if TEMP is not writable), then its short alias.
    constexpr unsigned reserve=32;
    wstring dir=profile;
    if(dir.size()+reserve>=MAX_PATH) {
        wchar_t alias[MAX_PATH];
        DWORD n=GetShortPathNameW(profile.c_str(),alias,MAX_PATH);
        if(n&&n<MAX_PATH-reserve) dir.assign(alias,n);
        else {
            // GetTempPath can return a missing folder, an ordinary file, or
            // a directory for which the account has no create/delete access.
            wchar_t temp[MAX_PATH];
            n=GetTempPathW(MAX_PATH,temp);
            if(!n||n>=MAX_PATH-reserve) return false;
            dir.assign(temp,n);
            Handle probe(CreateFileW(join(dir,wide(uuid().substr(0,23))).c_str(),
                GENERIC_READ|GENERIC_WRITE|DELETE,0,nullptr,CREATE_NEW,
                FILE_ATTRIBUTE_TEMPORARY|FILE_FLAG_DELETE_ON_CLOSE,nullptr));
            if(!probe) return false;
        }
    }
    if(sqlite3_win32_set_directory8(SQLITE_WIN32_TEMP_DIRECTORY_TYPE,utf8(dir).c_str())!=SQLITE_OK)
        throw Error("Cannot select temporary storage for history cleanup");
    return true;
}

struct Candidate { string id; i64 rid,attempt; bool removed; };

// Multi-level paths made of short components can have no shorter alias.
// If TEMP is also unusable, stream the frozen identities to a private file
// no longer than queue.db. An exclusive delete-on-close handle also cleans
// it up after termination. Memory stays bounded independently of row count.
class HistorySpool {
    std::unique_ptr<FILE,decltype(&std::fclose)> file{nullptr,&std::fclose};
public:
    explicit HistorySpool(const wstring& profile) {
        Handle h;
        for(int i=0;i<8&&!h;++i) {
            const auto path=join(profile,L"~"+wide(uuid().substr(0,7)));
            h.value=CreateFileW(path.c_str(),GENERIC_READ|GENERIC_WRITE|DELETE,0,nullptr,CREATE_NEW,
                FILE_ATTRIBUTE_TEMPORARY|FILE_FLAG_SEQUENTIAL_SCAN|FILE_FLAG_DELETE_ON_CLOSE,nullptr);
            if(!h&&GetLastError()!=ERROR_FILE_EXISTS) break;
        }
        if(!h) osError("Cannot create temporary storage for history cleanup");
        int fd=_open_osfhandle(reinterpret_cast<intptr_t>(h.value),_O_BINARY|_O_RDWR);
        if(fd<0) throw Error("Cannot open temporary storage for history cleanup");
        h.value=INVALID_HANDLE_VALUE; // The descriptor now owns the HANDLE.
        file.reset(_fdopen(fd,"w+b"));
        if(!file) {
            _close(fd);
            throw Error("Cannot open temporary storage for history cleanup");
        }
    }
    i64 freeze(DB& db) {
        Query rows(db.raw(),("SELECT rowid,id,attempt FROM jobs NOT INDEXED WHERE "+clearable+
                             " ORDER BY rowid").c_str());
        i64 total=0;
        while(rows.row()) {
            const auto id=rows.text(1);
            const i64 header[]={rows.num(0),rows.num(2),i64(id.size())};
            if(std::fwrite(header,sizeof(header),1,file.get())!=1||
               std::fwrite(id.data(),1,id.size(),file.get())!=id.size())
                throw Error("Cannot write temporary storage for history cleanup");
            ++total;
        }
        if(std::fflush(file.get())||std::fseek(file.get(),0,SEEK_SET))
            throw Error("Cannot rewind temporary storage for history cleanup");
        return total;
    }
    Candidate next() {
        i64 header[3];
        if(std::fread(header,sizeof(header),1,file.get())!=1||header[2]<0||header[2]>INT_MAX)
            throw Error("Cannot read temporary storage for history cleanup");
        string id(size_t(header[2]),'\0');
        if(std::fread(id.data(),1,id.size(),file.get())!=id.size())
            throw Error("Cannot read temporary storage for history cleanup");
        return {std::move(id),header[0],header[1],false};
    }
};

struct ClearPlan {
    int rows;
    int cacheKiB;
    bool orderById;
    int walPages;
};

// Sampling only influences locality. Every selected row is still checked
// against the live queue under the writer lock, even when this guess misses.
bool ascendingIds(DB& db,i64 total) {
    Query q(db.raw(),"SELECT id FROM temp.clearing WHERE rowid>=? ORDER BY rowid LIMIT 32");
    string previous;
    for(auto start:std::array<i64,3>{1,total/2,total-31}) {
        q.args(start);
        while(q.row()) {
            auto id=q.text(0);
            if(id<previous) return false;
            previous=std::move(id);
        }
        q.reset();
    }
    return true;
}

ClearPlan historyPlan(DB& db,i64 candidates) {
    // Use an upper estimate including indexes and non-candidates. Sorting
    // narrow batches by UUID visits each random index leaf together. For
    // wide or sparse rows that can evict the table pages, so keep row order.
    if(candidates>=8192) {
        const i64 pages=std::stoll(db.scalar("PRAGMA main.page_count"))-
                        std::stoll(db.scalar("PRAGMA main.freelist_count"));
        const i64 bytes=pages*std::stoll(db.scalar("PRAGMA main.page_size"));
        // Leave room below the WAL pressure check for the final commit
        // crossing the threshold. Wider rows need more cache and headroom.
        if(bytes<=360*candidates) {
            if(ascendingIds(db,candidates))
                return candidates<16384?ClearPlan{8192,2048,false,3584}:ClearPlan{8704,3072,false,3584};
            return {8192,2560,true,3584};
        }
        if(bytes<=768*candidates) return {8192,5120,true,2688};
    }
    return {4096,8192,false,4096};
}

// Never wait with the writer lock held. If a reader prevents recycling,
// allow a brief grace period once per clear, longer only under disk pressure.
// PASSIVE never forces other connections to release their snapshots.
void checkHistoryWal(DB& db,const wstring& profile,bool& waited) {
    WIN32_FILE_ATTRIBUTE_DATA info{};
    if(!GetFileAttributesExW(join(profile,L"queue.db-wal").c_str(),GetFileExInfoStandard,&info)||
       (!info.nFileSizeHigh&&info.nFileSizeLow<24*MiB)) return;
    auto blocked=[&] {
        Query q(db.raw(),"PRAGMA main.wal_checkpoint(PASSIVE)");
        // A competing checkpoint may return (busy, -1, -1). Unknown
        // progress does not prove that readers released the WAL.
        return !q.row()||q.num(0)!=0||q.num(1)<0||q.num(2)<0||q.num(1)>q.num(2);
    };
    if(!blocked()) return;
    if(!waited) {
        waited=true;
        Sleep(40);
        if(!blocked()) return;
    }
    ULARGE_INTEGER space{};
    if(GetDiskFreeSpaceExW(profile.c_str(),&space,nullptr,nullptr)&&space.QuadPart<16*MiB) {
        for(int i=0;i<10;++i) {
            Sleep(50);
            if(!blocked()) return;
        }
        throw Error("Not enough free space to continue history cleanup. Close other readers and retry.");
    }
}
}

// Explicit selections are atomic and limited to one page. Clear-all commits
// independent batches. Neither operation deletes any download files.
void clearHistory(DB& db,const std::vector<wstring>& args,int& committed) {
    const bool all=args.front()==L"clear-all";
    if(all?args.size()!=1:(args.size()<2||args.size()>51)) throw Error(invalid);
    int count=0;
    if(all) {
        // Freeze only the identity of eligible attempts. A temp table can
        // spill to disk and releases the main database snapshot before the
        // first batch commits, allowing WAL checkpoints between batches.
        const auto profile=home();
        std::optional<HistorySpool> spool;
        std::optional<Query> rows;
        // Reserve a generation before freezing either kind of snapshot. The
        // short write never spans the scan. A killed clear just leaves insert
        // tagging on until the next successful clear, even across restarts.
        i64 generation;
        {
            Tx tx(db);
            db.exec("UPDATE queue_catalog SET clearing=clearing+1");
            generation=std::stoll(db.scalar("SELECT clearing FROM queue_catalog"));
            tx.commit();
        }
        auto finish=[&] {
            db.exec("UPDATE queue_catalog SET cleared=max(cleared,?)",generation);
        };
        i64 total;
        if(historyTempDirectory(profile)) {
            db.exec("PRAGMA temp.cache_size=-512");
            db.exec(("CREATE TEMP TABLE clearing AS SELECT rowid AS rid,id,attempt "
                     "FROM jobs NOT INDEXED WHERE "+clearable+" ORDER BY rowid").c_str());
            total=std::stoll(db.scalar("SELECT coalesce(max(rowid),0) FROM temp.clearing"));
            rows.emplace(db.raw(),"SELECT rowid,rid,id,attempt FROM temp.clearing WHERE rowid>? ORDER BY rowid LIMIT ?");
        } else {
            total=spool.emplace(profile).freeze(db);
        }
        if(!total) { finish(); return; }
        auto plan=spool?ClearPlan{4096,3072,false,3584}:historyPlan(db,total);
        // Keep the original writer window when other tasks can still need
        // prompt control, even if their clients do not send a priority hint.
        if(plan.rows>4096&&!db.scalar("SELECT 1 FROM queue_counts WHERE n>0 AND "
                "state NOT IN ('completed','canceled') LIMIT 1").empty()) plan.rows=4096;
        db.exec(("PRAGMA main.cache_size=-"+std::to_string(plan.cacheKiB)).c_str());
        db.exec(("PRAGMA wal_autocheckpoint="+std::to_string(plan.walPages)).c_str());
        Query remove(db.raw(),("DELETE FROM jobs WHERE rowid=? AND id=? AND attempt=? AND birth<"+
                               std::to_string(generation)+" AND "+clearable).c_str());
        Query stats(db.raw(),"DELETE FROM transfer_stats WHERE id=?");
        std::vector<Candidate> batch;
        if(spool||plan.orderById) batch.reserve(plan.rows);
        auto eraseJob=[&](Candidate& job) {
            remove.args(job.rid,job.id,job.attempt);
            remove.row();
            job.removed=sqlite3_changes(db.raw())!=0;
            remove.reset();
        };
        auto eraseStats=[&](const Candidate& job) {
            if(!job.removed) return;
            stats.args(job.id);
            stats.row();
            stats.reset();
            ++count;
        };
        i64 cursor=0;
        bool waited=false;
        const auto control=queueEventName(historyWriter);
        while(cursor<total) {
            if(rows) rows->args(cursor,plan.rows);
            if(spool||plan.orderById) {
                // Sort the frozen candidates before acquiring the writer.
                // Bound unusual imported IDs as well as the number of rows.
                batch.clear();
                size_t bytes=0;
                while(cursor<total&&batch.size()<size_t(plan.rows)) {
                    if(spool) {
                        batch.push_back(spool->next());
                        ++cursor;
                    } else {
                        if(!rows->row()) throw Error("Incomplete history snapshot");
                        cursor=rows->num(0);
                        batch.push_back({rows->text(2),rows->num(1),rows->num(3),false});
                    }
                    bytes+=batch.back().id.size();
                    if(bytes>=512*KiB) break;
                }
                if(rows) rows->reset();
                if(plan.orderById)
                    std::sort(batch.begin(),batch.end(),[](const auto& a,const auto& b){return a.id<b.id;});
            }
            Tx tx(db);
            // A later clear can finish first and switch off insertion tags.
            // It has already processed the newer snapshot. Never apply our
            // older one to untagged rows that may now reuse the same IDs.
            if(!db.scalar("SELECT 1 FROM queue_catalog WHERE cleared>=?",generation).empty()) return;
            if(spool||plan.orderById) {
                // Separate the two random index walks in the same transaction
                // to avoid repeatedly evicting dirty pages from each other.
                for(auto& job:batch) eraseJob(job);
                for(const auto& job:batch) eraseStats(job);
            } else {
                while(rows->row()) {
                    cursor=rows->num(0);
                    Candidate job{rows->text(2),rows->num(1),rows->num(3),false};
                    eraseJob(job);
                    eraseStats(job);
                }
                rows->reset();
            }
            if(cursor==total) finish();
            tx.commit();
            committed=count;
            if(cursor==total) break;
            checkHistoryWal(db,profile,waited);
            // A fixed short yield can miss every SQLite busy-handler retry.
            // Give pending controls up to one backoff interval, outside the
            // transaction. Drop our probe handle before sleeping so we do
            // not keep the indicator alive after the last caller exits.
            Sleep(2);
            const auto until=GetTickCount64()+110;
            while(GetTickCount64()<until) {
                Handle pending(OpenEventW(SYNCHRONIZE,FALSE,control.c_str()));
                if(!pending) break;
                pending.close();
                Sleep(3);
            }
        }
    } else {
        Tx tx(db);
        const auto sql="DELETE FROM jobs WHERE id=? AND "+clearable;
        for(size_t i=1;i<args.size();++i) {
            auto id=utf8(args[i]);
            if(!validId(id)) throw Error("Invalid ID");
            if(!db.exec(sql.c_str(),id))
                throw Error("Task not found or action unavailable in its current state");
            db.exec("DELETE FROM transfer_stats WHERE id=?",id);
            ++count;
        }
        tx.commit();
        committed=count;
    }
}
} // namespace dldm
