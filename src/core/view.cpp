#include "core.hpp"
#include "worker_diagnostics.hpp"
#include <algorithm>
#include <array>
#include <cstdio>
#include <fcntl.h>
#include <io.h>
#include <limits>
#include <string_view>

namespace dldm {
namespace {
constexpr i64 pageSize=50;
constexpr auto unchanged=R"({"ok":true,"same":true})";
const string taskSelect=
    "SELECT jobs.id,path,host,state,error,size,done,speed,segments,resumable,rate,"
    "target,active,peak,requests,splits,steals,backoffs,growths,requested,"
    "CASE WHEN substr(secret,1,7)='socks5:' THEN 'socks5' ELSE 'system' END,jobs.rowid,"
    "CASE WHEN state='running' AND resumable=1 AND done>0 AND done<size THEN 1 "
    "WHEN state IN ('paused','failed') AND resumable=1 AND done>0 AND done<size "
    "AND positions NOT IN ('','v2:') AND filekey<>'' AND effective<>'' AND etag<>'' AND publishing=0 "
    "THEN 1 ELSE 0 END,"+clearable+","
    "(state='failed' AND publishing=1 AND done=size AND size>0 AND resumable=1 "
    "AND filekey<>'' AND etag<>'' AND effective<>'' AND positions NOT IN ('','v2:')) FROM jobs "
    "LEFT JOIN transfer_stats USING(id) WHERE state<>'ready' ";

string settings() {
    return "\"chrome\":"+string(registered(false)?"true":"false")+
        ",\"edge\":"+(registered(true)?"true":"false")+",\"directory\":"+quote(downloads());
}
string taskJson(DB& db,const Query& q) {
    auto path=q.text(1);
    const auto state=q.text(3);
    string verification;
    if(state=="probing"&&(!db.migrationPending()||
       !db.scalar("SELECT 1 FROM sqlite_master WHERE type='table' AND name='verification'").empty())) {
        // Avoid an extra join per history row. Both statements share the
        // reader's snapshot. Never show a previous attempt's verification.
        Query progress(db.raw(),"SELECT v.checked,v.total FROM verification v JOIN jobs j "
                                 "ON j.id=v.id AND j.attempt=v.attempt WHERE v.id=?");
        progress.args(q.text(0));
        if(progress.row()&&progress.num(1)>0)
            verification=",\"checked\":"+std::to_string(progress.num(0))+
                         ",\"checkTotal\":"+std::to_string(progress.num(1));
    }
    return "{\"id\":"+quote(q.text(0))+",\"path\":"+quote(path)+",\"name\":"+quote(path.substr(path.find_last_of("\\/")+1))+
        ",\"host\":"+quote(q.text(2))+",\"state\":"+quote(state)+verification+",\"error\":"+quote(q.text(4))+
        ",\"size\":"+std::to_string(q.num(5))+",\"done\":"+std::to_string(q.num(6))+
        ",\"speed\":"+std::to_string(q.num(7))+",\"segments\":"+std::to_string(q.num(8))+
        ",\"resumable\":"+(q.num(9)?"true":"false")+",\"limit\":"+std::to_string(q.num(10))+
        ",\"target\":"+std::to_string(q.num(11))+",\"active\":"+std::to_string(state=="running"?q.num(12):0)+
        ",\"peak\":"+std::to_string(q.num(13))+",\"requests\":"+std::to_string(q.num(14))+
        ",\"splits\":"+std::to_string(q.num(15))+",\"steals\":"+std::to_string(q.num(16))+
        ",\"backoffs\":"+std::to_string(q.num(17))+",\"growths\":"+std::to_string(q.num(18))+
        ",\"requested\":"+std::to_string(q.num(19))+",\"proxy\":"+quote(q.text(20))+
        ",\"hasCheckpoint\":"+(q.num(22)?"true":"false")+
        ",\"canClear\":"+(q.num(23)?"true":"false")+
        ",\"canRepublish\":"+(q.num(24)?"true":"false")+"}";
}

enum Group { All, Active, Paused, Done, Issues, GroupCount };
struct Request {
    Group group=All;
    i64 page=0;
    string search,focus;
    bool force=false;
};
Request parse(DB& db,const string& line) {
    if(line.empty()||line.find('\0')!=string::npos||db.scalar("SELECT json_type(?)",line)!="object")
        throw Error(invalid);
    Request r;
    Query q(db.raw(),"SELECT key,type,value FROM json_each(?)");
    q.args(line);
    while(q.row()) {
        auto key=q.text(0),type=q.text(1);
        if(key=="group"&&type=="text") {
            auto name=q.text(2);
            if(name=="all") r.group=All;
            else if(name=="active") r.group=Active;
            else if(name=="paused") r.group=Paused;
            else if(name=="done") r.group=Done;
            else if(name=="issues") r.group=Issues;
            else throw Error(invalid);
        } else if(key=="page"&&type=="integer") r.page=std::max<i64>(0,q.num(2));
        else if(key=="search"&&type=="text") r.search=q.text(2);
        else if(key=="focus"&&type=="text") r.focus=q.text(2);
        else if(key=="force"&&(type=="true"||type=="false")) r.force=type=="true";
        else throw Error(invalid);
    }
    return r;
}

struct Totals {
    std::array<i64,GroupCount> counts{},revision{};
    i64 membership=0,details=0,speed=0,nonResumable=0;
    explicit Totals(DB& db) {
        Query q(db.raw(),"SELECT state,n,revision,membership,details FROM queue_counts "
                         "CROSS JOIN queue_catalog WHERE state<>'ready'");
        while(q.row()) {
            membership=q.num(3);
            details=q.num(4);
            const auto state=q.text(0);
            counts[All]+=q.num(1);
            revision[All]+=q.num(2);
            Group group;
            if(state=="queued"||state=="running"||state=="probing") group=Active;
            else if(state=="paused") group=Paused;
            else if(state=="completed") group=Done;
            else if(state=="failed"||state=="canceled") group=Issues;
            else continue;
            counts[group]+=q.num(1);
            revision[group]+=q.num(2);
        }
        if(counts[Active]) {
            Query rates(db.raw(),"SELECT sum(speed),sum(resumable=0) FROM jobs WHERE state='running'");
            if(rates.row()) { speed=rates.num(0); nonResumable=rates.num(1); }
        }
    }
};

wstring lower(const string& s) {
    if(s.empty()) return {};
    const auto input=wide(s);
    wstring result(input.size(),L'\0');
    int n=LCMapStringEx(LOCALE_NAME_INVARIANT,LCMAP_LOWERCASE,input.data(),int(input.size()),
                        result.data(),int(result.size()),nullptr,nullptr,0);
    if(!n) osError("Cannot normalize search text");
    result.resize(n);
    return result;
}

// A full search visits every visible row. Avoid allocating a substring and
// two wide strings per field. Keep the original invariant mapping for mixed
// scripts and fall back to the dynamically sized conversion for long names.
bool containsFolded(std::string_view field,const wstring& needle) {
    if(field.empty()) return false;
    constexpr size_t capacity=256;
    if(field.size()>capacity) return lower(string(field)).find(needle)!=wstring::npos;
    wchar_t folded[capacity];
    size_t i=0;
    for(;i<field.size();++i) {
        auto c=static_cast<unsigned char>(field[i]);
        if(c>=128) break;
        folded[i]=c>='A'&&c<='Z'?c+('a'-'A'):c;
    }
    if(i!=field.size()) {
        wchar_t text[capacity];
        const auto chars=MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,field.data(),int(field.size()),text,capacity);
        if(!chars) throw Error("Invalid UTF-8");
        const auto n=LCMapStringEx(LOCALE_NAME_INVARIANT,LCMAP_LOWERCASE,text,chars,folded,chars,nullptr,nullptr,0);
        if(!n) osError("Cannot normalize search text");
        i=size_t(n);
    }
    return std::wstring_view(folded,i).find(needle)!=std::wstring_view::npos;
}

// Merge the small number of ordered jobs_state ranges instead of sorting all
// matching ids or scanning unrelated history for the active and issues tabs.
string selection(Group group,bool searching,bool reverse=false,bool seek=false) {
    const string select=searching?"SELECT rowid,path,host FROM jobs WHERE state":
                                  "SELECT rowid FROM jobs WHERE state";
    const string bound=!seek?"":reverse?" AND rowid>?1":
                       searching?" AND rowid<=?1":" AND rowid<?1";
    string sql;
    auto branch=[&](const char* predicate) {
        if(!sql.empty()) sql+=" UNION ALL ";
        sql+=select+predicate+bound;
    };
    switch(group) {
    case All: branch("<>'ready'"); break;
    case Active: branch("='queued'"); branch("='probing'"); branch("='running'"); break;
    case Paused: branch("='paused'"); break;
    case Done: branch("='completed'"); break;
    case Issues: branch("='failed'"); branch("='canceled'"); break;
    default: throw Error(invalid);
    }
    return sql+(reverse?" ORDER BY 1 ASC":" ORDER BY 1 DESC");
}

struct Page {
    i64 matched=0,number=0;
    std::vector<i64> ids;
    // One rowid per page of matches, thinned out at 16 KiB. Never cache
    // paths, hosts, or materialize a list of every matching task.
    std::vector<i64> anchors;
    i64 stride=1,prefix=0,newest=0,population=0;

    void compact() {
        if(anchors.size()==2048) {
            for(size_t i=0;i<1024;++i) anchors[i]=anchors[2*i];
            anchors.resize(1024);
            stride*=2;
        }
    }

    static bool matches(const Query& q,const wstring& needle) {
        auto path=q.text(1);
        const auto name=std::string_view(path).substr(path.find_last_of("\\/")+1);
        return containsFolded(name,needle)||containsFolded(q.text(2),needle);
    }

    // Each edit can increase the population by at most one. Equal growth
    // and edit counts exclude renames, deletions and moves out of the group.
    // Verify that none of the additions was an older hidden/other-state row.
    bool extend(DB& db,const Request& r,const wstring& needle,i64 growth) {
        // When the first page stays open, merge new hits with the previous
        // page. A sparse query's older hits may be millions of rows away.
        const bool first=number==0&&r.page==0;
        std::array<i64,pageSize> hits;
        size_t added=0;
        Query q(db.raw(),selection(r.group,true,true,true).c_str());
        q.args(newest);
        while(q.row()) {
            --growth;
            newest=q.num(0);
            if(!matches(q,needle)) continue;
            if(first) hits[added++%pageSize]=newest;
            ++matched;
            // Existing anchors move one place down the ordered results.
            // Add a new one at the front only when a whole gap fills.
            if(++prefix==stride*pageSize) {
                compact();
                if(prefix==stride*pageSize) {
                    anchors.insert(anchors.begin(),newest);
                    prefix=0;
                }
            }
        }
        if(growth) return false;
        if(added) {
            const auto count=std::min(added,hits.size());
            ids.resize(std::min(ids.size(),hits.size()-count));
            ids.insert(ids.begin(),count,0);
            for(size_t i=0;i<count;++i) ids[i]=hits[(added-i-1)%hits.size()];
        }
        return true;
    }

    void load(DB& db,const Request& r,const Totals& totals,bool rebuild,i64 edits) {
        const auto count=totals.counts[r.group];
        const auto growth=count-population;
        population=count;
        const auto target=count?std::min(r.page,(count-1)/pageSize):0;
        if(r.search.empty()) {
            const bool next=!rebuild&&!ids.empty()&&target==number+1;
            const bool prev=!rebuild&&!ids.empty()&&target==number-1;
            const auto cursor=next?ids.back():prev?ids.front():0;
            number=target;
            ids.clear();
            matched=count;
            if(!count) return;
            // Seek from the current page for adjacent navigation. Only
            // arbitrary jumps need an offset from the nearer end.
            const auto offset=number*pageSize,limit=std::min(pageSize,count-offset);
            const auto tail=count-offset-limit;
            const bool reverse=prev||(!next&&tail<offset);
            const auto sql=selection(r.group,false,reverse,next||prev)+
                           (next||prev?" LIMIT ?":" LIMIT ? OFFSET ?");
            Query q(db.raw(),sql.c_str());
            if(next||prev) q.args(cursor,limit);
            else q.args(limit,reverse?tail:offset);
            while(q.row()) ids.push_back(q.num(0));
            if(reverse) std::reverse(ids.begin(),ids.end());
            return;
        }
        const auto needle=lower(r.search);
        if(rebuild&&growth>0&&growth==edits) {
            const auto before=matched;
            if(extend(db,r,needle,growth)) {
                rebuild=false;
                if(r.page==number&&(matched==before||number==0)) return;
            }
        }
        ids.clear();
        number=target;
        if(rebuild) {
            anchors.clear();
            stride=1;
            prefix=matched=newest=0;
        }
        if(!count) return;
        Query q(db.raw(),selection(r.group,true,false,!rebuild).c_str());
        i64 index=0;
        if(!rebuild) {
            number=matched?std::min(number,(matched-1)/pageSize):0;
            if(!matched) return;
            if(number*pageSize<prefix) q.args(std::numeric_limits<i64>::max());
            else {
                const auto gap=stride*pageSize;
                const auto anchor=(number*pageSize-prefix)/gap;
                index=prefix+anchor*gap;
                q.args(anchors.at(size_t(anchor)));
            }
        }
        while(q.row()) {
            if(rebuild&&!newest) newest=q.num(0);
            if(!matches(q,needle)) continue;
            if(rebuild&&index%(pageSize*stride)==0) {
                compact();
                anchors.push_back(q.num(0));
            }
            if(index/pageSize<=number) {
                if(index%pageSize==0) ids.clear();
                ids.push_back(q.num(0));
            }
            ++index;
            if(!rebuild&&index==std::min(matched,(number+1)*pageSize)) break;
        }
        if(rebuild) matched=index;
        number=matched?std::min(number,(matched-1)/pageSize):0;
    }
};

struct Row {
    string id,json;
    bool changing=false;
};

string focusedTask(DB& db,const string& id) {
    if(id.empty()) return "null";
    Query q(db.raw(),(taskSelect+"AND jobs.id=?").c_str());
    q.args(id);
    if(!q.row()) return "null";
    auto json=taskJson(db,q);
    const auto size=q.num(5);
    if(size<=0||!q.num(9)||q.text(3)=="completed") return json;
    // Only the open inspector needs a range map. Do not read it for history.
    auto saved=db.scalar("SELECT positions FROM jobs WHERE id=?",id);
    if(saved.empty()||saved.size()>64*KiB) return json;
    try {
        auto regions=savedRegions(saved,size,int(q.num(8)),size);
        if(regions.empty()) return json;
        if(regions.front().first!=0) regions.insert(regions.begin(),{0,0});
        if(regions.size()>256) return json;
        json.pop_back();
        json+=",\"ranges\":[";
        for(size_t i=0;i<regions.size();++i) {
            auto [begin,done]=regions[i];
            auto end=i+1<regions.size()?regions[i+1].first:size;
            if(i) json+=',';
            json+="["+std::to_string(begin)+","+std::to_string(done)+","+std::to_string(end)+"]";
        }
        json+="]}";
    } catch(const Error&) { /* Never render unverified checkpoint offsets. */ }
    return json;
}

struct View {
    string lastLine,version,summary;
    Request previous;
    bool checkWorker=true;
    i64 revision=-1,membership=-1,details=-1;
    Page page;
    std::vector<Row> rows;

    // Only rowids from the current snapshot enter this query. Between state
    // changes and explicit edits, only downloads and probes can progress.
    string updateRows(DB& db,bool reload,bool& full) {
        if(rows.size()!=page.ids.size()) full=true;
        rows.resize(page.ids.size());
        std::vector<size_t> pending;
        string ids;
        for(size_t i=0;i<rows.size();++i) {
            if(!reload&&!rows[i].changing) continue;
            if(!ids.empty()) ids+=',';
            ids+=std::to_string(page.ids[i]);
            pending.push_back(i);
        }
        if(ids.empty()) return {};
        Query q(db.raw(),(taskSelect+"AND jobs.rowid IN ("+ids+") ORDER BY jobs.rowid DESC").c_str());
        string updates;
        for(auto i:pending) {
            if(!q.row()) throw Error("Queue changed unexpectedly");
            auto& row=rows[i];
            auto id=q.text(0),state=q.text(3),json=taskJson(db,q);
            if(row.id!=id) full=true;
            if(!full&&json!=row.json) {
                if(!updates.empty()) updates+=',';
                updates+=json;
            }
            row={std::move(id),std::move(json),state=="running"||state=="probing"};
        }
        return updates;
    }

    string reply(DB& db,const string& line) {
        // Check before opening the snapshot. A racing commit can cost one
        // redundant check next time, never a missed update.
        // A recovery writes on this same connection. PRAGMA data_version
        // only tracks other connections, so invalidate both fast paths.
        if(checkWorker) {
            // Only the optional recovery write gets a short wait. Do not
            // block the first frame on a live writer during an upgrade.
            sqlite3_busy_timeout(db.raw(),25);
            const bool recovered=checkWorkerExit(db);
            sqlite3_busy_timeout(db.raw(),DB::busyTimeoutMs);
            if(recovered) version.clear();
        }
        auto stamp=db.scalar("PRAGMA data_version");
        const bool repeat=!lastLine.empty()&&lastLine==line;
        if(repeat&&!previous.force&&stamp==version) return unchanged;
        auto r=repeat?previous:parse(db,line);
        const bool filter=version.empty()||r.group!=previous.group||
                          r.search!=previous.search;
        const bool refocus=r.focus!=previous.focus;
        const bool turn=r.page!=previous.page;
        bool full=filter||r.force||turn;
        lastLine=line;
        if(!full&&!refocus&&stamp==version) {
            previous=std::move(r);
            return unchanged;
        }

        Tx tx(db,Tx::Read);
        Totals totals(db);
        checkWorker=totals.counts[Active]>0;
        const bool regroup=revision!=totals.revision[r.group];
        const auto edits=r.group==All?totals.membership-membership:totals.revision[r.group]-revision;
        const bool refresh=filter||r.force||edits!=0;
        if(refresh||turn) page.load(db,r,totals,refresh,filter||r.force?0:edits);
        auto changes=updateRows(db,refresh||turn||regroup||details!=totals.details,full);
        revision=totals.revision[r.group];
        membership=totals.membership;
        details=totals.details;
        auto focus=focusedTask(db,r.focus);
        tx.commit();

        version=std::move(stamp);
        previous=std::move(r);
        string info="{\"ok\":true,";
        if(db.migrationPending()) info+="\"migrationPending\":true,";
        info+="\"counts\":[";
        for(auto n:totals.counts) {
            if(info.back()!='[') info+=',';
            info+=std::to_string(n);
        }
        info+="],\"nonResumable\":"+std::to_string(totals.nonResumable)+
              ",\"speed\":"+std::to_string(totals.speed)+",\"matched\":"+std::to_string(page.matched)+
              ",\"page\":"+std::to_string(page.number)+",\"focus\":"+focus;
        if(!full&&!refocus&&changes.empty()&&info==summary) return unchanged;
        summary=std::move(info);
        if(!full) return summary+",\"updates\":["+changes+"]}";
        string out=summary+","+settings()+",\"tasks\":[";
        for(auto& row:rows) {
            if(out.back()!='[') out+=',';
            out+=row.json;
        }
        return out+"]}";
    }
};
} // namespace

int listing() {
    DB db(DB::Inspect);
    string out="{";
    if(db.migrationPending()) out+="\"migrationPending\":true,";
    out+=settings()+",\"tasks\":[";
    bool sent=false;
    i64 cursor=0;
    try {
        for(;;) {
            bool more=false;
            {
                // Resume below the last emitted row. Finalize each read before
                // writing to a potentially slow pipe so it cannot pin the WAL.
                const auto sql=taskSelect+(sent?"AND jobs.rowid<? ":"")+"ORDER BY jobs.rowid DESC";
                Query q(db.raw(),sql.c_str());
                if(sent) q.args(cursor);
                while(q.row()) {
                    if(sent||out.back()!='[') out+=',';
                    out+=taskJson(db,q);
                    if(out.size()>=64*KiB) {
                        cursor=q.num(21);
                        more=true;
                        break;
                    }
                }
            }
            if(!more) break;
            if(std::fwrite(out.data(),1,out.size(),stdout)!=out.size()) return 1;
            sent=true;
            out.clear();
        }
    } catch(const std::exception& ex) {
        if(!sent) throw;
        // Only complete rows have been emitted. End the same JSON object
        // with a failure status, discarding the unfinished batch.
        std::puts(("],\"ok\":false,\"error\":"+quote(ex.what())+"}").c_str());
        return 1;
    }
    out+="],\"ok\":true}";
    return std::puts(out.c_str())<0||std::fflush(stdout)?1:0;
}

int view() {
    if(_setmode(_fileno(stdin),_O_BINARY)==-1||_setmode(_fileno(stdout),_O_BINARY)==-1)
        throw Error("Cannot open queue pipes");
    DB db(DB::Inspect);
    View state;
    for(;;) {
        string line,response;
        int c;
        while((c=std::fgetc(stdin))!=EOF&&c!='\n') {
            if(line.size()<=64*KiB) line+=char(c);
        }
        if(c==EOF&&line.empty()) return std::ferror(stdin)?1:0;
        try {
            if(line.size()>64*KiB) throw Error(invalid);
            response=state.reply(db,line);
        } catch(const std::exception& ex) {
            state=View{};
            response="{\"ok\":false,\"error\":"+quote(ex.what())+"}";
        }
        if(std::puts(response.c_str())<0||std::fflush(stdout)) return 1;
    }
}
} // namespace dldm
