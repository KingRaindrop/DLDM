#pragma once

#include <windows.h>
#include <wincrypt.h>

#include <cstdint>
#include <stdexcept>
#include <vector>

namespace dldm {

// Shared between the MSVC runner and MinGW browser host. The DPAPI entropy
// separates this settings format from links and other per-user DPAPI data.
using SettingsBytes = std::vector<std::uint8_t>;
inline SettingsBytes transformDefaults(const SettingsBytes& input, bool protect) {
    if(input.empty() || input.size()>16384) throw std::runtime_error("Invalid defaults");
    BYTE context[]="DLDM.DownloadDefaults.v1";
    DATA_BLOB entropy{sizeof(context), context};
    DATA_BLOB source{static_cast<DWORD>(input.size()), const_cast<BYTE*>(input.data())};
    DATA_BLOB result{};
    const BOOL ok=protect
        ? CryptProtectData(&source,L"DLDM",&entropy,nullptr,nullptr,CRYPTPROTECT_UI_FORBIDDEN,&result)
        : CryptUnprotectData(&source,nullptr,&entropy,nullptr,nullptr,CRYPTPROTECT_UI_FORBIDDEN,&result);
    if(!ok) throw std::runtime_error("Cannot access protected download defaults");
    struct Cleanup {
        DATA_BLOB& data;
        ~Cleanup() { SecureZeroMemory(data.pbData,data.cbData); LocalFree(data.pbData); }
    } cleanup{result};
    return {result.pbData,result.pbData+result.cbData};
}

} // namespace dldm
