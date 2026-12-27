#include "core.hpp"
#include "defaults.hpp"
#include <cstdio>
#include <fcntl.h>
#include <io.h>
#include <cstdint>

namespace dldm {
namespace {
string ack(const string& id,const string& state) {
    return "{\"ok\":true,\"id\":"+quote(id)+",\"state\":"+quote(state)+"}";
}
string handleRequest(DB& db,const string& message) {
    // SQLite JSON functions parse the untrusted framing payload. All data is
    // parameter-bound, not interpolated into SQL, commands, or filenames.
    if(message.find('\0')!=string::npos||message.find("\\u0000")!=string::npos||
       db.scalar("SELECT json_valid(?)",message)!="1") throw Error("Invalid message");
    string action,id,url,name,mime,mode;
    i64 bytes;
    {
        Query q(db.raw(),"SELECT json_extract(?1,'$.action'),json_extract(?1,'$.id'),json_extract(?1,'$.url'),"
                "json_extract(?1,'$.filename'),json_extract(?1,'$.mime'),json_extract(?1,'$.size'),"
                "json_type(?1,'$.manual') WHERE json_type(?1)='object'");
        q.args(message);
        if(!q.row()) throw Error("Expected JSON object");
        action=q.text(0); id=q.text(1); url=q.text(2); name=q.text(3);
        mime=q.text(4); bytes=q.num(5); mode=q.text(6);
    }
    if(action=="ping") return ack("","online");
    if(!validId(id)) throw Error("Invalid transaction ID");
    if(action=="abort") {
        // prepare can still be probing in another native-host process. Record
        // the decision even when there is no ready row to delete. No URL, path
        // or download credentials belong in this short-lived cancellation log.
        Tx tx(db);
        db.exec("CREATE TABLE IF NOT EXISTS browser_abort(id TEXT PRIMARY KEY, "
                "created INTEGER NOT NULL DEFAULT (strftime('%s','now'))) WITHOUT ROWID");
        db.exec("DELETE FROM browser_abort WHERE created<strftime('%s','now')-86400");
        db.exec("INSERT OR REPLACE INTO browser_abort(id) VALUES(?)",id);
        db.exec("DELETE FROM jobs WHERE id=? AND source>0 AND state='ready'",id);
        tx.commit();
        return ack(id,"aborted");
    }
    if(action=="commit") {
        db.exec("UPDATE jobs SET state='queued' WHERE id=? AND state='ready' AND source>0",id);
        auto state=db.scalar("SELECT state FROM jobs WHERE id=? AND source>0",id);
        // A missing prepared job cannot be recreated by retrying commit.
        if(state.empty())
            return R"({"ok":false,"code":"unknown_transaction","error":"Unknown transaction"})";
        if(state=="queued"||state=="running"||state=="probing") { startWorker(); notifyViews(); }
        return ack(id,state);
    }
    if(action!="prepare"||(mode!="true"&&mode!="false")) throw Error("Unknown message type");
    const bool manual=mode=="true";
    Input in;
    in.id=id;
    in.source=manual?1:2;
    in.url=wide(url);
    validateUrl(in.url);
    if(!name.empty()) in.name=safeName(wide(name));
    if(!manual&&(bytes<=0||name.empty()||url.find_first_of("?#")!=string::npos))
        throw Error("Cannot verify link");
    checkBrowserPrepare(db,id);
    const auto proxy=applyDefaults(db,in);
    auto r=probe(in.url,!manual,proxy);
    if(!manual&&(r.size!=bytes||(!mime.empty()&&mime!=utf8(r.mime))))
        throw Error("Browser metadata did not match");
    enqueue(db,in,&r);
    return ack(id,"ready");
}
} // namespace

void checkBrowserPrepare(DB& db,const string& id) {
    if(db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='browser_abort'").empty()) return;
    if(!db.scalar("SELECT 1 FROM browser_abort WHERE id=?",id).empty())
        throw Error("Browser transaction was canceled");
}

string browserRequest(DB& db,const string& message) {
    try { return handleRequest(db,message); }
    catch(const std::exception& e) { return "{\"ok\":false,\"error\":"+quote(e.what())+"}"; }
}
int nativeHost() {
    _setmode(_fileno(stdin),_O_BINARY);
    _setmode(_fileno(stdout),_O_BINARY);
    try {
        DB db;
        uint32_t n;
        while(std::fread(&n,sizeof(n),1,stdin)==1) {
            if(!n||n>64*1024) return 1;
            string msg(n,0);
            if(std::fread(msg.data(),1,n,stdin)!=n) return 1;
            string result=browserRequest(db,msg);
            n=uint32_t(result.size());
            if(std::fwrite(&n,sizeof(n),1,stdout)!=1||std::fwrite(result.data(),1,n,stdout)!=n||
               std::fflush(stdout)!=0) return 1;
        }
        return 0;
    } catch(...) { return 1; }
}
} // namespace dldm
