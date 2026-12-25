#include <winsock2.h>
#include <ws2tcpip.h>
#include "defaults.hpp"
#include <set>

namespace dldm {
namespace {
constexpr char prefix[]="socks5:";

bool validHost(const string& host) {
    if(host.empty()||host.size()>253||host.find('\0')!=string::npos) return false;
    if(host.find(':')!=string::npos) {
        IN6_ADDR address{};
        return InetPtonA(AF_INET6,host.c_str(),&address)==1;
    }
    if(host.find_first_not_of("0123456789.")==string::npos) {
        IN_ADDR address{};
        return InetPtonA(AF_INET,host.c_str(),&address)==1;
    }
    // An ASCII DNS hostname, never a URI, userinfo, authority or proxy list.
    size_t length=0;
    char previous=0;
    for(char c:host) {
        if(c=='.') {
            if(!length||previous=='-') return false;
            length=0;
        } else {
            if(!((c>='a'&&c<='z')||(c>='A'&&c<='Z')||(c>='0'&&c<='9')||(c=='-'&&length)))
                return false;
            if(++length>63) return false;
        }
        previous=c;
    }
    return length&&previous!='-';
}

Socks5Proxy parseProxy(DB& db,const string& json) {
    if(json.empty()||json.size()>8192||json.find('\0')!=string::npos) throw Error(invalidProxy);
    // Older SQLite JSON decoders can truncate text at an escaped NUL.
    // Skip escaped backslashes so a literal "\u0000" password stays valid.
    for(size_t i=0;i<json.size();++i) {
        if(json[i]!='\\') continue;
        if(json.compare(i,6,"\\u0000")==0) throw Error(invalidProxy);
        ++i;
    }
    if(db.scalar("SELECT json_valid(?)",json)!="1"||
       db.scalar("SELECT json_type(?)",json)!="object") throw Error(invalidProxy);
    Query q(db.raw(),"SELECT key,type,value FROM json_each(?)");
    q.args(json);
    std::set<string> keys;
    Socks5Proxy proxy;
    while(q.row()) {
        const auto key=q.text(0),type=q.text(1);
        if(!keys.insert(key).second) throw Error(invalidProxy);
        if(key=="port") {
            if(type!="integer"||q.num(2)<1||q.num(2)>65535) throw Error(invalidProxy);
            proxy.port=int(q.num(2));
        } else {
            if(type!="text") throw Error(invalidProxy);
            const auto value=q.text(2);
            if(value.size()>255||value.find('\0')!=string::npos) throw Error(invalidProxy);
            if(key=="host"&&validHost(value)) proxy.host=wide(value);
            else if(key=="username") proxy.username=wide(value);
            else if(key=="password") proxy.password=wide(value);
            else throw Error(invalidProxy);
        }
    }
    if(!proxy.port||proxy.host.empty()||proxy.username.empty()!=proxy.password.empty())
        throw Error(invalidProxy);
    return proxy;
}
} // namespace

Socks5Proxy parseSavedProxy(DB& db,const string& json) {
    return parseProxy(db,json);
}

string protectLink(DB& db,const Input& in) {
    if(in.socks5Json.empty()) return seal(in.url);
    // Keep URL and proxy in one DPAPI record. Legacy secrets are plain hex.
    // A newline cannot occur in a valid URL, so even losing the mode prefix
    // cannot turn this payload into a valid unproxied download.
    wstring settings;
    try {
        settings=wide(in.socks5Json);
        parseProxy(db,in.socks5Json);
    } catch(const std::exception&) {
        throw Error(invalidProxy);
    }
    return prefix+seal(in.url+L"\n"+settings);
}

// Preserve the authenticated proxy verbatim when rotating a signed URL.
string replaceLinkSecret(DB& db,const string& secret,const wstring& url) {
    constexpr auto n=sizeof(prefix)-1;
    if(secret.compare(0,n,prefix)!=0) return seal(url);
    const auto payload=unseal(secret.substr(n));
    const auto split=payload.find(L'\n');
    if(split==wstring::npos||!split) throw Error(invalidProxy);
    parseProxy(db,utf8(payload.substr(split+1)));
    return prefix+seal(url+payload.substr(split));
}

DownloadLink readLink(DB& db,const string& secret) {
    constexpr auto n=sizeof(prefix)-1;
    if(secret.compare(0,n,prefix)!=0) return {unseal(secret),{}};
    constexpr auto error="Cannot read saved SOCKS5 proxy settings";
    try {
        const auto payload=unseal(secret.substr(n));
        const auto split=payload.find(L'\n');
        if(split==wstring::npos||!split) throw Error(error);
        return {payload.substr(0,split),parseProxy(db,utf8(payload.substr(split+1)))};
    } catch(const std::exception&) {
        // An unavailable or malformed proxy must never silently use the system route.
        throw Error(error);
    }
}
} // namespace dldm
