#include "defaults.hpp"
#include "../download_defaults.h"

namespace dldm {
Socks5Proxy applyDefaults(DB& db,Input& input) {
    // The desktop writes a replacement file and renames it atomically.
    // Only a missing file means "no preferences"; fail closed on read errors.
    const auto path=join(home(),L"downloads.dat");
    Handle file(CreateFileW(path.c_str(),GENERIC_READ,FILE_SHARE_READ|FILE_SHARE_DELETE,
                           nullptr,OPEN_EXISTING,FILE_ATTRIBUTE_NORMAL,nullptr));
    if(!file && GetLastError()==ERROR_FILE_NOT_FOUND) return {};
    constexpr auto error="Cannot read saved download defaults";
    LARGE_INTEGER size{};
    if(!file||!GetFileSizeEx(file,&size)||size.QuadPart<=0||size.QuadPart>16384)
        throw Error(error);
    SettingsBytes data(static_cast<size_t>(size.QuadPart));
    DWORD n{};
    if(!ReadFile(file,data.data(),static_cast<DWORD>(data.size()),&n,nullptr)||n!=data.size())
        throw Error(error);
    auto bytes=transformDefaults(data,false);
    const string settings(bytes.begin(),bytes.end());
    SecureZeroMemory(bytes.data(),bytes.size());
    Query q(db.raw(),"SELECT json_extract(?1,'$.directory'),json_extract(?1,'$.segments'),"
        "json_type(?1,'$.proxy'),json_extract(?1,'$.proxy')"
        " WHERE json_type(?1,'$.version')='integer' AND json_extract(?1,'$.version')=1"
        " AND json_type(?1,'$.directory')='text' AND json_type(?1,'$.segments')='integer'");
    q.args(settings);
    if(!q.row()) throw Error(error);
    const i64 count=q.num(1);
    if(count!=1&&count!=2&&count!=4&&count!=8&&count!=16) throw Error(error);
    input.segments=static_cast<int>(count);
    if(!q.text(0).empty()) input.dir=directory(wide(q.text(0)));
    if(q.text(2)=="null") return {};
    if(q.text(2)!="object") throw Error(error);
    input.socks5Json=q.text(3);
    return parseSavedProxy(db,input.socks5Json);
}
} // namespace dldm
