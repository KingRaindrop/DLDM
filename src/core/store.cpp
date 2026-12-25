#include "core.hpp"
#include <algorithm>

namespace dldm {
Query::Query(sqlite3* conn,const char* sql):db(conn) {
    if(sqlite3_prepare_v2(db,sql,-1,&stmt,nullptr)!=SQLITE_OK) throw Error(sqlite3_errmsg(db));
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
    if(rc!=SQLITE_DONE) throw Error(sqlite3_errmsg(db));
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
DB::DB() {
    string dbPath=utf8(join(home(),L"queue.db"));
    try {
        if(sqlite3_open(dbPath.c_str(),&db)!=SQLITE_OK) throw Error("Cannot open queue database");
        sqlite3_busy_timeout(db,5000);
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
    } catch(...) { if(db) sqlite3_close(db); throw; }
}

wstring partial(const wstring& path,const string& id) {
    if(!validId(id)) throw Error("Invalid task ID");
    return path.substr(0,path.find_last_of(L'\\')+1)+L".dldm-"+wide(id)+L".part";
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
    auto sep=path.find_last_of(L'\\');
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

wstring choosePath(DB& db,const wstring& dir,const wstring& name,const string& id) {
    safeName(name);
    checkDestination(join(dir,name));
    auto dot=name.find_last_of(L'.');
    if(dot==wstring::npos||dot==0) dot=name.size();
    for(int i=0;i<10000;++i) {
        auto leaf=i?name.substr(0,dot)+L" ("+std::to_wstring(i)+L")"+name.substr(dot):name;
        auto path=join(dir,leaf);
        if(path.size()>=MAX_PATH||partial(path,id).size()+17>=MAX_PATH) throw Error("Destination path too long");
        if(!exists(path)&&db.scalar("SELECT 1 FROM jobs WHERE path=? COLLATE NOCASE AND id<>? "
            "AND state NOT IN ('completed','canceled')",utf8(path),id).empty()) return path;
    }
    throw Error("No free filename available");
}
static wstring suggestName(const wstring& url,const Remote* r) {
    if(r&&!r->filename.empty()) return r->filename;
    auto base=url.substr(0,url.find_first_of(L"?#"));
    auto pos=base.find_last_of(L'/');
    if(pos!=wstring::npos&&pos>base.find(L"://")+2&&pos+1<base.size()) {
        try { return safeName(base.substr(pos+1)); } catch(const Error&) {}
    }
    return L"download.bin";
}
string enqueue(DB& db,const Input& in,const Remote* prepared) {
    validateUrl(in.url);
    if(!validId(in.id)) throw Error("Invalid task ID");
    auto dir=directory(in.dir.empty()?downloads():in.dir);
    string secret=protectLink(db,in);
    auto name=in.name.empty()?suggestName(in.url,prepared):in.name;
    Tx tx(db);
    // Serialize the final cancellation check and ready insert with abort.
    // A delayed network response must never reclaim a released destination.
    if(prepared) checkBrowserPrepare(db,in.id);
    auto path=choosePath(db,dir,name,in.id);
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

// Limit explicit selections to one page. A stale selection aborts the whole
// batch. No paths are read and no filesystem operation is performed here.
int clearHistory(DB& db,const std::vector<wstring>& args) {
    const bool all=args.front()==L"clear-all";
    if(all?args.size()!=1:(args.size()<2||args.size()>51)) throw Error(invalid);
    if(all) db.exec("PRAGMA temp_store=MEMORY");
    Tx tx(db);
    int count=0;
    if(all) {
        // Bound the statement journal and the temporary set of IDs, even on
        // systems where WinSQLite cannot create a temporary database file.
        const auto eligible="rowid BETWEEN ? AND ? AND "+clearable;
        const auto stats="DELETE FROM transfer_stats WHERE id IN (SELECT id FROM jobs WHERE "+eligible+")";
        const auto jobs="DELETE FROM jobs WHERE "+eligible;
        i64 low=0,high=0;
        for(;;) {
            {
                Query q(db.raw(),"SELECT min(rowid),max(rowid),count(*) FROM (SELECT rowid FROM jobs "
                                 "WHERE rowid>? ORDER BY rowid LIMIT 512)");
                q.args(high);
                if(!q.row()||!q.num(2)) break;
                low=q.num(0);
                high=q.num(1);
            }
            db.exec(stats.c_str(),low,high);
            count+=db.exec(jobs.c_str(),low,high);
        }
    } else {
        const auto sql="DELETE FROM jobs WHERE id=? AND "+clearable;
        for(size_t i=1;i<args.size();++i) {
            auto id=utf8(args[i]);
            if(!validId(id)) throw Error("Invalid ID");
            if(!db.exec(sql.c_str(),id))
                throw Error("Task not found or action unavailable in its current state");
            db.exec("DELETE FROM transfer_stats WHERE id=?",id);
            ++count;
        }
    }
    tx.commit();
    return count;
}
} // namespace dldm
