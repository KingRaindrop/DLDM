#include "core.hpp"
#include <bcrypt.h>
#include <wincrypt.h>
#include <winhttp.h>
#include <algorithm>
#include <cctype>
#include <cwctype>
#include <memory>

namespace dldm {
void osError(const string& action,DWORD code) {
    throw Error(action+" (Windows "+std::to_string(code)+")");
}

string utf8(const wstring& s) {
    if (s.empty()) return {};
    auto n=WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,s.data(),int(s.size()),nullptr,0,nullptr,nullptr);
    if (!n) throw Error("Invalid Unicode");
    string out(n,0);
    WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,s.data(),int(s.size()),out.data(),n,nullptr,nullptr);
    return out;
}
wstring wide(const string& s) {
    if (s.empty()) return {};
    auto n=MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,s.data(),int(s.size()),nullptr,0);
    if (!n) throw Error("Invalid UTF-8");
    wstring out(n,0);
    MultiByteToWideChar(CP_UTF8,MB_ERR_INVALID_CHARS,s.data(),int(s.size()),out.data(),n);
    return out;
}

static const char hex[]="0123456789abcdef";
static string hexString(const BYTE* data,size_t n) {
    string out;
    for (size_t i=0;i<n;i++) { out+=hex[data[i]>>4]; out+=hex[data[i]&15]; }
    return out;
}
string quote(const string& s) {
    string out="\"";
    for (unsigned char ch:s) {
        if (ch<32) { out+="\\u00"; out+=hex[ch>>4]; out+=hex[ch&15]; }
        else { if(ch=='\\'||ch=='"') out+='\\'; out+=char(ch); }
    }
    return out+"\"";
}
string uuid() {
    BYTE bytes[16]{};
    if(BCryptGenRandom(nullptr,bytes,sizeof(bytes),BCRYPT_USE_SYSTEM_PREFERRED_RNG)!=0)
        throw Error("Cannot allocate task ID");
    bytes[6]=(bytes[6]&0x0f)|0x40;
    bytes[8]=(bytes[8]&0x3f)|0x80;
    auto s=hexString(bytes,sizeof(bytes));
    return s.substr(0,8)+"-"+s.substr(8,4)+"-"+s.substr(12,4)+"-"+s.substr(16,4)+"-"+s.substr(20);
}
bool validId(const string& s) {
    if(s.size()!=36) return false;
    for(size_t i=0;i<36;++i)
        if((i==8||i==13||i==18||i==23)?s[i]!='-':!std::isxdigit((unsigned char)s[i])) return false;
    return true;
}

string seal(const wstring& url) {
    auto bytes=utf8(url);
    DATA_BLOB in{DWORD(bytes.size()),(BYTE*)bytes.data()},out{};
    if(!CryptProtectData(&in,L"DLDM",nullptr,nullptr,nullptr,CRYPTPROTECT_UI_FORBIDDEN,&out))
        osError("Unable to protect download URL with Windows DPAPI");
    auto result=hexString(out.pbData,out.cbData);
    LocalFree(out.pbData);
    return result;
}
wstring unseal(const string& encoded) {
    if(encoded.size()%2||encoded.empty()) throw Error("Invalid URL data");
    std::vector<BYTE> bytes;
    for(size_t i=0;i<encoded.size();i+=2)
        bytes.push_back(BYTE(std::stoi(encoded.substr(i,2),nullptr,16)));
    DATA_BLOB in{DWORD(bytes.size()),bytes.data()},out{};
    if(!CryptUnprotectData(&in,nullptr,nullptr,nullptr,nullptr,CRYPTPROTECT_UI_FORBIDDEN,&out))
        osError("Cannot read download URL under this Windows account");
    string result((char*)out.pbData,out.cbData);
    SecureZeroMemory(out.pbData,out.cbData);
    LocalFree(out.pbData);
    return wide(result);
}
wstring join(const wstring& dir,const wstring& name) {
    return dir+(dir.back()==L'\\'?L"":L"\\")+name;
}
bool exists(const wstring& p) {
    return GetFileAttributesW(p.c_str())!=INVALID_FILE_ATTRIBUTES;
}
wstring directory(const wstring& path) {
    if (path.empty()) throw Error("Empty destination directory");
    wchar_t buf[MAX_PATH]{};
    DWORD n=GetFullPathNameW(path.c_str(),MAX_PATH,buf,nullptr);
    if(!n||n>=MAX_PATH||buf[1]!=L':'||buf[2]!=L'\\') throw Error("Use a local drive and a shorter directory path");
    DWORD attr=GetFileAttributesW(buf);
    if(attr==INVALID_FILE_ATTRIBUTES||!(attr&FILE_ATTRIBUTE_DIRECTORY)) throw Error("Destination directory does not exist");
    wstring result(buf);
    while(result.size()>3&&result.back()==L'\\') result.pop_back();
    return result;
}
static wstring environment(const wchar_t* name) {
    wchar_t buf[MAX_PATH]{};
    DWORD n=GetEnvironmentVariableW(name,buf,MAX_PATH);
    if(n>=MAX_PATH) throw Error("Directory override too long");
    return buf;
}
// Set once before starting worker threads. Resolve directory junctions before
// opening the lock or SQLite, including connections opened by later jobs.
static wstring workerHome;
wstring home() {
    if(!workerHome.empty()) return workerHome;
    auto base=environment(L"DLDM_HOME");
    auto path=join(directory(base.empty()?environment(L"LOCALAPPDATA"):base),L"DLDM");
    if(!CreateDirectoryW(path.c_str(),nullptr)&&GetLastError()!=ERROR_ALREADY_EXISTS) osError("Create queue directory");
    return path;
}
void pinWorkerHome(Handle& directory) {
    directory.value=CreateFileW(home().c_str(),FILE_READ_ATTRIBUTES,FILE_SHARE_READ|FILE_SHARE_WRITE,
        nullptr,OPEN_EXISTING,FILE_FLAG_BACKUP_SEMANTICS,nullptr);
    if(!directory) osError("Open queue directory");
    wchar_t path[MAX_PATH+4]{};
    auto n=GetFinalPathNameByHandleW(directory,path,MAX_PATH+4,FILE_NAME_NORMALIZED|VOLUME_NAME_DOS);
    if(!n) osError("Resolve queue directory");
    if(n>=MAX_PATH+4||n<7||wcsncmp(path,L"\\\\?\\",4)||path[5]!=L':'||path[6]!=L'\\')
        throw Error("Use a local drive and a shorter directory path");
    workerHome.assign(path+4,n-4);
    queue_events::workerKey=queue_events::directoryKey(workerHome);
}
wstring downloads() {
    auto dir=environment(L"DLDM_DOWNLOADS");
    if(!dir.empty()) return directory(dir);
    // Respect a relocated Downloads folder without initializing a Shell apartment.
    wchar_t buf[MAX_PATH]{}; DWORD bytes=sizeof(buf);
    if(RegGetValueW(HKEY_CURRENT_USER,L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\User Shell Folders",
        L"{374DE290-123F-4565-9164-39C4925E467B}",RRF_RT_REG_SZ,nullptr,buf,&bytes)==ERROR_SUCCESS&&*buf)
        return buf;
    return join(directory(environment(L"USERPROFILE")),L"Downloads");
}

wstring safeName(const wstring& name) {
    if(name.empty()||name.size()>200||name.back()==L'.'||name.back()==L' '||
       name.find_first_of(L"\\/:*?\"<>|")!=wstring::npos) throw Error("Invalid Windows filename");
    for(auto c:name)
        if(c<32||(c>=0x202a&&c<=0x202e)||(c>=0x2066&&c<=0x2069))
            throw Error("Unsafe filename characters");
    auto base=name.substr(0,name.find(L'.'));
    while(!base.empty()&&base.back()==L' ') base.pop_back();
    for(auto& c:base) c=wchar_t(std::towupper(c));
    if(base==L"CON"||base==L"PRN"||base==L"AUX"||base==L"NUL"||base==L"CONIN$"||base==L"CONOUT$"||
       (base.size()==4&&(base.substr(0,3)==L"LPT"||base.substr(0,3)==L"COM")&&
        wstring(L"0123456789\u00b9\u00b2\u00b3").find(base[3])!=wstring::npos))
        throw Error("Reserved device name");
    return name;
}

void validateUrl(const wstring& url) {
    if(url.empty()||url.size()>16000||url.find(L'\\')!=wstring::npos||
       std::any_of(url.begin(),url.end(),[](wchar_t c){return c<=32||c==127;}))
        throw Error("Invalid download URL");
    URL_COMPONENTS u{};
    u.dwStructSize=sizeof(u);
    u.dwHostNameLength=u.dwUserNameLength=u.dwPasswordLength=DWORD(-1);
    if(!WinHttpCrackUrl(url.c_str(),DWORD(url.size()),0,&u)||
       (u.nScheme!=INTERNET_SCHEME_HTTPS&&u.nScheme!=INTERNET_SCHEME_HTTP)||
       !u.dwHostNameLength||u.dwUserNameLength||u.dwPasswordLength)
        throw Error("Use an HTTP(S) URL without embedded credentials");
}
string displayHost(const wstring& url) {
    validateUrl(url);
    URL_COMPONENTS u{};
    u.dwStructSize=sizeof(u); u.dwHostNameLength=DWORD(-1);
    if(!WinHttpCrackUrl(url.c_str(),0,0,&u)) throw Error("Invalid URL");
    auto host=wstring(u.lpszHostName,u.dwHostNameLength);
    return utf8(host.substr(0,host.find_first_of(L"?#")));
}
string fileId(HANDLE file) {
    BY_HANDLE_FILE_INFORMATION info{};
    if(!GetFileInformationByHandle(file,&info)||info.nNumberOfLinks!=1||
       (info.dwFileAttributes&(FILE_ATTRIBUTE_DIRECTORY|FILE_ATTRIBUTE_REPARSE_POINT)))
        throw Error("Unsafe or inaccessible partial file");
    return std::to_string(info.dwVolumeSerialNumber)+"-"+std::to_string(info.nFileIndexHigh)+"-"+std::to_string(info.nFileIndexLow);
}
string hashFile(HANDLE f,const std::function<void()>& check) {
    struct Context {
        HCRYPTPROV provider=0;
        HCRYPTHASH hash=0;
        ~Context() { if(hash) CryptDestroyHash(hash); if(provider) CryptReleaseContext(provider,0); }
    } ctx;
    LARGE_INTEGER zero{};
    if(!SetFilePointerEx(f,zero,nullptr,FILE_BEGIN)||
       !CryptAcquireContextW(&ctx.provider,nullptr,nullptr,PROV_RSA_AES,CRYPT_VERIFYCONTEXT)||
       !CryptCreateHash(ctx.provider,CALG_SHA_256,0,0,&ctx.hash)) osError("Initialize SHA-256");
    std::vector<BYTE> buffer(MiB);
    DWORD n;
    auto nextCheck=GetTickCount64();
    while(true) {
        // Poll only while hashing. A slow drive must not force a canceled
        // task to read the entire file, nor cause a DB lookup on each block.
        const auto now=GetTickCount64();
        if(now>=nextCheck) {
            check();
            nextCheck=now+100;
        }
        if(!ReadFile(f,buffer.data(),DWORD(buffer.size()),&n,nullptr)) osError("Read file for SHA-256");
        if(!n) break;
        if(!CryptHashData(ctx.hash,buffer.data(),n,0)) osError("Calculate SHA-256");
    }
    BYTE digest[32]; n=sizeof(digest);
    if(!CryptGetHashParam(ctx.hash,HP_HASHVAL,digest,&n,0)) osError("Finalize SHA-256");
    return hexString(digest,n);
}
void markInternet(const wstring& path) {
    Handle stream(CreateFileW((path+L":Zone.Identifier").c_str(),GENERIC_WRITE,FILE_SHARE_READ|FILE_SHARE_WRITE,nullptr,
                               CREATE_ALWAYS,FILE_ATTRIBUTE_NORMAL,nullptr));
    constexpr char data[]="[ZoneTransfer]\r\nZoneId=3\r\n";
    DWORD n=0;
    if(!stream||!WriteFile(stream,data,sizeof(data)-1,&n,nullptr)||n!=sizeof(data)-1)
        throw Error("Cannot save the Internet zone marker. Use an NTFS destination.");
}
bool registered(bool edge) {
    const wstring key=wstring(L"Software\\")+(edge?L"Microsoft\\Edge":L"Google\\Chrome")+L"\\NativeMessagingHosts\\com.dldm.bridge";
    wchar_t path[MAX_PATH]{}; DWORD n=sizeof(path);
    return RegGetValueW(HKEY_CURRENT_USER,key.c_str(),nullptr,RRF_RT_REG_SZ,nullptr,path,&n)==ERROR_SUCCESS&&exists(path);
}
} // namespace dldm
