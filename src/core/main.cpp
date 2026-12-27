#include "core.hpp"
#include "../product_name.h"
#include "../portable.h"
#include <algorithm>
#include <cctype>
#include <cstdio>
#include <fcntl.h>
#include <io.h>

namespace dldm {
namespace {
#ifndef DLDM_VERSION
#define DLDM_VERSION dev
#endif
#define DLDM_STR_IMPL(x) #x
#define DLDM_STR(x) DLDM_STR_IMPL(x)
const char* usage=DLDM_PRODUCT_NAME " (DLDM) " DLDM_STR(DLDM_VERSION) R"( Standard | Windows x64
  dldm add URL|--url-stdin [--dir DIRECTORY] [--name FILENAME] [--segments 1..16]
               [--limit KiB/s] [--sha256 HEX] [--socks5-stdin]
  dldm list
  dldm view                           (one UTF-8 JSON query/reply per line)
  dldm clear ID [ID ...]             (1..50 history records, keep files)
  dldm clear-all                      (eligible history only, all pages)
  dldm pause|resume|retry|cancel ID
  dldm pause-all|resume-all           (active jobs / paused jobs only)
  dldm relink ID --url-stdin        (verify one UTF-8 link and resume)
  dldm limit ID KiB/s [--if-rate previous-KiB/s] (0 = unlimited)
  dldm start                          (recover interrupted queue)
  dldm worker                         (foreground queue runner)
--segments sets an adaptive upper bound (default 4, up to 16 per host).
--url-stdin reads the URL from the first UTF-8 line instead of the command line.
--socks5-stdin reads one UTF-8 JSON line (after the URL if both, max 8192 bytes):
  {"host":"127.0.0.1","port":7890}  Optional: both username and password.
Resume uses verified ranges if available. Retry explicitly restarts at zero.
Downloads run in the background. Use 'list' to check completion.
)";
i64 number(const wstring& arg,i64 low,i64 high) {
    if(arg.empty()||arg.size()>10||arg.find_first_not_of(L"0123456789")!=wstring::npos) throw Error(invalid);
    i64 n=std::stoll(arg);
    if(n<low||n>high) throw Error(invalid);
    return n;
}
string success(const string& id) { return "{\"ok\":true,\"id\":"+quote(id)+"}"; }
// The desktop's last page can predate a probe completing. Check inside the
// same write transaction as the actual pause, including off-page jobs. Never
// hold the transaction open during a dialog. Only the displayed set of
// non-resumable IDs is authorized if the command is retried after confirmation.
string guardedPause(DB& db,const std::vector<wstring>& args,size_t flag) {
    const bool all=flag==1;
    const auto id=all?string():utf8(args[1]);
    if((!all&&!validId(id))||args.size()>flag+51) throw Error(invalid);
    std::vector<string> approved;
    for(size_t i=flag+1;i<args.size();++i) {
        auto value=utf8(args[i]);
        if(!validId(value)) throw Error(invalid);
        approved.push_back(value);
    }
    Tx tx(db);
    std::vector<string> unsafe;
    {
        Query q(db.raw(),all?
            "SELECT id FROM jobs WHERE state='running' AND resumable=0 ORDER BY id":
            "SELECT id FROM jobs WHERE state='running' AND resumable=0 AND id=?");
        if(!all) q.args(id);
        while(q.row()) unsafe.push_back(q.text(0));
    }
    if(!unsafe.empty()&&approved!=unsafe) {
        string result="{\"ok\":true,\"changed\":0,\"confirmPause\":[";
        for(size_t i=0;i<unsafe.size();++i) {
            if(i) result+=',';
            result+=quote(unsafe[i]);
        }
        tx.commit();
        return result+"]}";
    }
    const auto changed=all?
        db.exec("UPDATE jobs SET state='paused',speed=0,"
                "error=CASE WHEN error='Waiting for a download slot' THEN '' ELSE error END WHERE state IN ('queued','probing','running')"):
        db.exec("UPDATE jobs SET state='paused',speed=0,"
                "error=CASE WHEN error='Waiting for a download slot' THEN '' ELSE error END WHERE id=? AND state IN ('queued','probing','running','paused')",id);
    if(!all&&!changed) throw Error("Task not found or action unavailable in its current state");
    tx.commit();
    if(changed) { notifyWorker(); notifyViews(); }
    return "{\"ok\":true,\"changed\":"+std::to_string(changed)+"}";
}
string readLine(size_t maximum,const char* error) {
    const int fd=_fileno(stdin);
    if(fd<0||_setmode(fd,_O_BINARY)==-1) throw Error(error);
    string line;
    line.reserve(1024);
    for(int c;(c=std::fgetc(stdin))!=EOF&&c!='\n';) {
        if(!c||line.size()>=maximum) throw Error(error);
        line.push_back(char(c));
    }
    if(!line.empty()&&line.back()=='\r') line.pop_back();
    if(line.empty()||std::ferror(stdin)) throw Error(error);
    return line;
}
string command(const std::vector<wstring>& args,int& cleared) {
    const auto& cmd=args.front();
    // A kernel object exists only for the lifetime of a short write command.
    // This is a scheduling hint, never a lock. It disappears on process exit,
    // and commands on separate queues do not wait for each other.
    Handle control;
    if(cmd==L"limit"||cmd==L"pause"||cmd==L"pause-all"||cmd==L"resume"||
       cmd==L"resume-all"||cmd==L"retry"||cmd==L"cancel"||cmd==L"clear")
        control.value=CreateEventW(nullptr,FALSE,FALSE,queueEventName(historyWriter).c_str());
    DB db;
    if(cmd==L"pause-all"&&args.size()>=2&&args[1]==L"--guarded") return guardedPause(db,args,1);
    if(cmd==L"pause"&&args.size()>=3&&args[2]==L"--guarded") return guardedPause(db,args,2);
    if(cmd==L"clear"||cmd==L"clear-all") {
        clearHistory(db,args,cleared);
        if(cleared) notifyViews();
        return "{\"ok\":true,\"changed\":"+std::to_string(cleared)+"}";
    }
    if((cmd==L"pause-all"||cmd==L"resume-all")&&args.size()==1) {
        const bool resume=cmd==L"resume-all";
        int changed=resume
            ?db.exec("UPDATE jobs SET state='queued',error='',attempt=attempt+1 WHERE state='paused'")
            :db.exec("UPDATE jobs SET state='paused',speed=0,"
                "error=CASE WHEN error='Waiting for a download slot' THEN '' ELSE error END WHERE state IN ('queued','probing','running')");
        if(changed) {
            if(resume) startWorker(); else notifyWorker();
            notifyViews();
        }
        return "{\"ok\":true,\"changed\":"+std::to_string(changed)+"}";
    }
    if(cmd==L"start"&&args.size()==1) {
        // Opening an empty, clean queue (including a tray restore) does not
        // require a transient worker. Keep stale lock and cleanup recovery.
        if(exists(join(home(),L"worker.lock"))||
           !db.scalar("SELECT 1 FROM jobs WHERE state IN ('queued','running','probing') LIMIT 1").empty()||
           !db.scalar("SELECT 1 FROM jobs INDEXED BY jobs_cleanup WHERE state='canceled' AND filekey<>'' LIMIT 1").empty()||
           !db.scalar("SELECT 1 FROM jobs WHERE state='ready' AND created<strftime('%s','now')-86400 LIMIT 1").empty())
            startWorker();
        return "{\"ok\":true}";
    }
    if(args.size()<2) throw Error(invalid);
    if(cmd==L"add") {
        Input task;
        const bool urlStdin=args[1]==L"--url-stdin";
        task.id=uuid();
        bool useProxy=false;
        for(size_t i=2;i<args.size();) {
            const auto& key=args[i++];
            if(key==L"--socks5-stdin") {
                if(useProxy) throw Error(invalid);
                useProxy=true;
                continue;
            }
            if(i==args.size()) throw Error(invalid);
            const auto& value=args[i++];
            if(key==L"--dir") task.dir=value;
            else if(key==L"--name") task.name=safeName(value);
            else if(key==L"--segments") task.segments=int(number(value,1,16));
            else if(key==L"--limit") task.limit=number(value,0,100000000)*KiB;
            else if(key==L"--sha256") {
                task.sha=utf8(value);
                if(task.sha.size()!=64) throw Error("Expected 64 hexadecimal SHA-256 digits");
                for(char& c:task.sha) {
                    if(!std::isxdigit((unsigned char)c)) throw Error("Invalid SHA-256");
                    c=char(std::tolower((unsigned char)c));
                }
            } else throw Error(invalid);
        }
        task.url=urlStdin?wide(readLine(64*1024,invalid)):args[1];
        if(useProxy) task.socks5Json=readLine(8192,invalidProxy);
        // Keep stdout machine-readable and never repeat signed URLs in diagnostics.
        if (_wcsnicmp(task.url.c_str(), L"http://", 7) == 0)
            std::fputs("Warning: HTTP is unencrypted. The link and file can be read or altered in transit. Prefer HTTPS.\n", stderr);
        enqueue(db,task);
        if(useProxy) SecureZeroMemory(task.socks5Json.data(),task.socks5Json.size());
        startWorker();
        notifyViews();
        return success(task.id);
    }
    string id=utf8(args[1]);
    if(!validId(id)) throw Error("Invalid ID");
    if(cmd==L"relink"&&args.size()==3&&args[2]==L"--url-stdin") {
        auto url=wide(readLine(64*1024,invalid));
        if(_wcsnicmp(url.c_str(),L"http://",7)==0)
            std::fputs("Warning: HTTP is unencrypted. Prefer HTTPS.\n",stderr);
        relink(db,id,url);
        startWorker();
        notifyViews();
        return success(id);
    }
    int n=0;
    bool wake=false;
    if(cmd==L"limit"&&(args.size()==3||(args.size()==5&&args[3]==L"--if-rate"))) {
        const auto rate=number(args[2],0,100000000)*KiB;
        const auto expected=args.size()==5?number(args[4],0,100000000)*KiB:-1;
        n=db.exec("UPDATE jobs SET rate=? WHERE id=? AND state NOT IN ('ready','completed','canceled') "
                  "AND (?3=-1 OR coalesce(rate,0)=?3)",rate,id,expected);
        if(!n&&expected>=0&&!db.scalar("SELECT 1 FROM jobs WHERE id=? AND state NOT IN ('ready','completed','canceled')",id).empty())
            throw Error("Rate changed. Refresh and try again.");
    }
    else if(args.size()!=2) throw Error(invalid);
    else if(cmd==L"pause")
        n=db.exec("UPDATE jobs SET state='paused',speed=0,"
                "error=CASE WHEN error='Waiting for a download slot' THEN '' ELSE error END WHERE id=? AND state IN ('queued','probing','running','paused')",id);
    else if(cmd==L"resume") {
        n=db.exec("UPDATE jobs SET state='queued',error='' WHERE id=? AND state IN ('paused','failed')",id);
        wake=true;
    } else if(cmd==L"retry") {
        n=db.exec("UPDATE jobs SET state='queued',positions='',done=0,speed=0,error='',publishing=0 "
                  "WHERE id=? AND state IN ('failed','paused')",id);
        wake=true;
    } else if(cmd==L"cancel") {
        n=db.exec("UPDATE jobs SET state='canceled',speed=0,error='',secret='',effective='' WHERE id=? "
                  "AND state IN ('queued','probing','running','paused','failed')",id);
        wake=true;
    } else throw Error(invalid);
    if(!n) throw Error("Task not found or action unavailable in its current state");
    if(wake) startWorker(); else notifyWorker();
    notifyViews();
    return success(id);
}
} // namespace
} // namespace dldm

int wmain(int argc,wchar_t** argv) {
    using namespace dldm;
    selectPortableHome();
    if(argc>=2&&wstring(argv[1])==origin) return nativeHost();
    if(argc==1||wstring(argv[1])==L"help"||wstring(argv[1])==L"--help") {
        std::fputs(usage,stdout); return 0;
    }
    int cleared=0;
    try {
        if(wstring(argv[1])==L"worker"&&argc==2) return worker();
        if(wstring(argv[1])==L"list"&&argc==2) return listing();
        if(wstring(argv[1])==L"view"&&argc==2) return view();
        auto result=command(std::vector<wstring>(argv+1,argv+argc),cleared);
        std::puts(result.c_str());
        return 0;
    } catch(const std::exception& ex) {
        // A later clear-all batch can fail after earlier commits are visible.
        if(cleared) notifyViews();
        const auto partial=cleared?",\"changed\":"+std::to_string(cleared):string();
        std::puts(("{\"ok\":false,\"error\":"+quote(ex.what())+partial+"}").c_str());
        return 1;
    }
}
