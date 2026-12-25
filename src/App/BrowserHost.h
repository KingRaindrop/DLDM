#pragma once
#include "CliProcess.h"
#include <winrt/Windows.Data.Json.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>

#pragma comment(lib, "Advapi32.lib")

namespace desktop
{
    struct BrowserHostResult
    {
        const char* key = nullptr;
        const wchar_t* winuiMessage = L"";
    };

    // Called only for an explicit user action. The extension controls its own
    // permissions and takeover policy independently of host registration.
    inline BrowserHostResult updateBrowserHost(bool edge, bool enable)
    try
    {
        using namespace winrt::Windows::Data::Json;
        auto exe = cliPath();
        auto file = exe.substr(0, exe.find_last_of(L'\\') + 1) +
            (edge ? L"com.dldm.bridge.Edge.json" : L"com.dldm.bridge.Chrome.json");
        // The CLI's registered() reads the default value into a MAX_PATH buffer.
        if (file.size() >= MAX_PATH)
            return {"nativeHostPathTooLong", L"应用目录路径过长，请将 DLDM 移到更短的路径。"};
        auto key = edge ? L"Software\\Microsoft\\Edge\\NativeMessagingHosts\\com.dldm.bridge"
                        : L"Software\\Google\\Chrome\\NativeMessagingHosts\\com.dldm.bridge";
        auto bytes = static_cast<DWORD>((file.size() + 1) * sizeof(wchar_t));
        auto ownership = [&]() {
            wchar_t path[MAX_PATH]{};
            DWORD size = sizeof(path);
            auto status = RegGetValueW(HKEY_CURRENT_USER, key, nullptr, RRF_RT_REG_SZ | RRF_NOEXPAND,
                                       nullptr, path, &size);
            if (status == ERROR_SUCCESS && (size != bytes ||
                CompareStringOrdinal(path, -1, file.c_str(), -1, TRUE) != CSTR_EQUAL))
                return ERROR_ALREADY_EXISTS;
            return status;
        };
        auto status = ownership();
        if (status != ERROR_SUCCESS && status != ERROR_FILE_NOT_FOUND)
        {
            if (status == ERROR_ALREADY_EXISTS || status == ERROR_MORE_DATA)
                return {"nativeHostConflict", L"此浏览器已注册其他位置的 DLDM，请先在原位置注销宿主。"};
            return {"nativeHostVerificationError", L"无法确认当前用户的宿主注册信息，未做更改。"};
        }
        if (!enable)
        {
            if (status == ERROR_FILE_NOT_FOUND) return {};
            // Only the default value belongs to DLDM. Leave any unrelated
            // values and subkeys intact, as well as the local manifest.
            if (RegDeleteKeyValueW(HKEY_CURRENT_USER, key, nullptr) != ERROR_SUCCESS)
                return {"nativeHostUnregisterError", L"无法注销宿主，请检查当前用户的注册表权限。"};
            DWORD values{}, children{};
            HKEY handle{};
            if (RegOpenKeyExW(HKEY_CURRENT_USER, key, 0, KEY_QUERY_VALUE, &handle) == ERROR_SUCCESS)
            {
                auto query = RegQueryInfoKeyW(handle, nullptr, nullptr, nullptr, &children, nullptr,
                                              nullptr, &values, nullptr, nullptr, nullptr, nullptr);
                RegCloseKey(handle);
                if (query == ERROR_SUCCESS && !children && !values) RegDeleteKeyW(HKEY_CURRENT_USER, key);
            }
            return {};
        }

        auto attributes = GetFileAttributesW(exe.c_str());
        if (attributes == INVALID_FILE_ATTRIBUTES || (attributes & FILE_ATTRIBUTE_DIRECTORY))
            return {"nativeHostMissingExe", L"应用目录中缺少 dldm.exe，请检查安装文件。"};
        auto manifest = JsonObject::Parse(LR"({
            "name":"com.dldm.bridge",
            "description":"Direct Link Download Manager (DLDM) native download bridge",
            "type":"stdio",
            "allowed_origins":["chrome-extension://joklcacfcndbkoimedhlknndiochioog/"]
        })");
        manifest.SetNamedValue(L"path", JsonValue::CreateStringValue(exe));
        auto json = winrt::to_string(manifest.Stringify());
        // Publish a complete UTF-8 manifest, without truncating an existing file
        // or following a previously placed link if the write fails.
        auto temp = file + L"." + std::to_wstring(GetCurrentProcessId()) + L".tmp";
        auto out = CreateFileW(temp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
        if (out == INVALID_HANDLE_VALUE)
            return {"nativeHostCreateError", L"无法创建宿主清单，请确认当前用户可写入应用目录。"};
        DWORD written{};
        bool saved = WriteFile(out, json.data(), static_cast<DWORD>(json.size()), &written, nullptr) &&
                     written == json.size();
        CloseHandle(out);
        if (!saved || !MoveFileExW(temp.c_str(), file.c_str(), MOVEFILE_REPLACE_EXISTING))
        {
            DeleteFileW(temp.c_str());
            return {"nativeHostSaveError", L"无法保存宿主清单，请检查应用目录的写入权限。"};
        }
        if (ownership() != status)
            return {"nativeHostChanged", L"宿主注册信息已改变，请刷新后重试。"};
        if (status == ERROR_FILE_NOT_FOUND &&
            RegSetKeyValueW(HKEY_CURRENT_USER, key, nullptr, REG_SZ, file.c_str(), bytes) != ERROR_SUCCESS)
            return {"nativeHostRegisterError", L"无法注册宿主，请检查当前用户的注册表权限。"};
        return {};
    }
    catch (...)
    {
        return {"nativeHostUpdateError", L"无法更新浏览器宿主，请检查应用目录并重试。"};
    }

    // The original WinUI frontend accepts an empty string on success.
    inline std::wstring setBrowserHost(bool edge, bool enable)
    {
        return updateBrowserHost(edge, enable).winuiMessage;
    }
}
