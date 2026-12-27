#pragma once
#include <windows.h>
#include <sqlite3.h>
#include <stdexcept>
#include <string>
#include <vector>
#include <utility>
#include "../network/http.hpp"
#include "../queue_events.h"

namespace dldm {
using std::string;
using std::wstring;
using i64 = long long;
using Error = std::runtime_error;
constexpr auto origin = L"chrome-extension://joklcacfcndbkoimedhlknndiochioog/";
constexpr auto invalid = "Invalid arguments. Run dldm help for usage.";
constexpr auto invalidProxy = "Invalid SOCKS5 proxy settings";
constexpr i64 KiB = 1024;
constexpr i64 MiB = KiB * KiB;
// Distinct from the worker's long-lived "control" notification event.
inline constexpr auto historyWriter=L"history-writer";
struct Handle {
    HANDLE value;
    explicit Handle(HANDLE h = INVALID_HANDLE_VALUE) : value(h) {}
    Handle(const Handle&) = delete;
    Handle& operator=(const Handle&) = delete;
    ~Handle() { close(); }
    void close() { if (*this) CloseHandle(value); value=INVALID_HANDLE_VALUE; }
    explicit operator bool() const { return value && value!=INVALID_HANDLE_VALUE; }
    operator HANDLE() const { return value; }
};
string utf8(const wstring& s);
wstring wide(const string& s);
string quote(const string& s);
inline string quote(const wstring& s) { return quote(utf8(s)); }
string uuid();
bool validId(const string&);
string seal(const wstring&);
wstring unseal(const string&);
wstring home();
void pinWorkerHome(Handle& directory);
wstring downloads();
wstring directory(const wstring&);
wstring safeName(const wstring&);
wstring join(const wstring&, const wstring&);
bool exists(const wstring&);
string fileId(HANDLE file);
string hashFile(HANDLE file,const std::function<void()>& check);
void markInternet(const wstring& path);
void validateUrl(const wstring& url);
string displayHost(const wstring& url);
bool registered(bool edge);
[[noreturn]] void osError(const string& action, DWORD code=GetLastError());

struct DbError : Error {
    int code;
    DbError(sqlite3* db,int rc):Error(sqlite3_errmsg(db)),code(rc&255) {}
};
class DB;
class Query {
    sqlite3_stmt* stmt=nullptr;
    sqlite3* db;
    int index=1;
    void bind(const string&);
    void bind(i64);
public:
    explicit Query(sqlite3*, const char* sql);
    Query(const Query&)=delete;
    ~Query() { sqlite3_finalize(stmt); }
    template<class... Args> void args(const Args&... a) { (bind(a),...); }
    // Reset after each use, including SELECT, so no read snapshot spans file
    // I/O. These statements always rebind all arguments before stepping.
    void reset() {
        if(sqlite3_reset(stmt)!=SQLITE_OK) throw Error(sqlite3_errmsg(db));
        index=1;
    }
    bool row();
    string text(int col) const;
    i64 num(int col) const { return sqlite3_column_int64(stmt,col); }
};
class DB {
    sqlite3* db=nullptr;
    bool pending=false;
public:
    static constexpr int busyTimeoutMs=5000;
    enum Mode { Write, Inspect };
    explicit DB(Mode mode=Write);
    bool migrationPending();
    ~DB() { sqlite3_close(db); }
    DB(const DB&)=delete;
    sqlite3* raw() const { return db; }
    template<class... Args> int exec(const char* sql,const Args&... a) {
        Query q(db,sql); q.args(a...); q.row(); return sqlite3_changes(db);
    }
    template<class... Args> string scalar(const char* sql,const Args&... a) {
        Query q(db,sql); q.args(a...); return q.row()?q.text(0):string();
    }
};
struct Tx {
    DB& db;
    bool active=true;
    enum Mode { Write, Read };
    explicit Tx(DB& d,Mode mode=Write):db(d) { db.exec(mode==Read?"BEGIN":"BEGIN IMMEDIATE"); }
    ~Tx() { if(active) sqlite3_exec(db.raw(),"ROLLBACK",nullptr,nullptr,nullptr); }
    void commit() { db.exec("COMMIT"); active=false; }
};
struct Input {
    string id;
    wstring url,dir,name;
    int segments=4;
    i64 limit=0;
    string sha;
    int source=0; // 0: desktop, 1: context menu, 2: verified browser download
    string socks5Json; // From stdin only. Never include in output or process arguments.
};
struct DownloadLink {
    wstring url;
    Socks5Proxy proxy;
};
string protectLink(DB&,const Input&);
DownloadLink readLink(DB&,const string& secret);
string enqueue(DB&,const Input&,const Remote* prepared=nullptr);
string leafKey(const wstring& path);
wstring choosePath(DB&,const wstring& dir,const wstring& name,const string& id,const wstring& fallback={});
void checkDestination(const wstring& path);
wstring partial(const wstring& path,const string& id,const string& expectedFileId={});
// A canceled transfer owns its partial until cleanup clears the file key.
// A failed job can still resume or explicitly retry from its partial.
inline const string clearable =
    "(state='completed' OR (state IN ('canceled','failed') AND filekey=''))";
void clearHistory(DB&,const std::vector<wstring>& args,int& committed);
int listing();
int view();
string browserRequest(DB&,const string&);
void checkBrowserPrepare(DB&,const string&);
int nativeHost();
string replaceLinkSecret(DB&,const string& secret,const wstring& url);
std::vector<std::pair<i64,i64>> savedRegions(const string&,i64 size,int count,i64 length);
// Relink and legacy hash upgrades have a total traffic budget. An old
// ambiguous request target needs a separate, full on-resume comparison.
constexpr i64 maxRecheck=4*MiB;
constexpr auto recheckTooLarge="Cannot verify this checkpoint within 4 MiB. Restart the download.";
// Bound each verification request, account for received bytes and optionally
// retry a throttled response before any of that window has been delivered.
class CheckPayload;
enum class CheckScope { bounded, migrateTarget };
void compareSaved(HANDLE,const Remote&,const std::vector<std::pair<i64,i64>>&,CheckPayload&,
                  CheckScope=CheckScope::bounded);
void relink(DB&,const string& id,const wstring& url);
void wakeTransfers();
void notifyWorker() noexcept;
void startWorker();
int worker();
} // namespace dldm
