#pragma once
#include <windows.h>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace desktop
{
    using Command = std::vector<std::wstring>;
    struct Response { DWORD code; std::string text; };

    // Windows native argv quoting, including trailing slashes. No shell handles URLs.
    inline std::wstring quote(std::wstring const& word)
    {
        std::wstring value = L"\"";
        size_t slashes = 0;
        for (auto c : word)
        {
            if (c == L'\\') { ++slashes; continue; }
            value.append(c == L'"' ? slashes * 2 + 1 : slashes, L'\\');
            slashes = 0;
            value += c;
        }
        value.append(slashes * 2, L'\\');
        return value + L'"';
    }

    inline std::wstring cliPath()
    {
        std::wstring path(32768, L'\0');
        auto n = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
        if (!n || n >= path.size()) throw std::runtime_error("module path");
        path.resize(n);
        return path.substr(0, path.find_last_of(L'\\') + 1) + L"dldm.exe";
    }

    inline Response execute(Command const& args)
    {
        struct Closer { void operator()(HANDLE h) const { if (h != INVALID_HANDLE_VALUE) CloseHandle(h); } };
        using Handle = std::unique_ptr<void, Closer>;
        auto exe = cliPath();
        std::wstring cmd = quote(exe);
        for (auto const& word : args) cmd += L" " + quote(word);
        if (cmd.size() > 32766) throw std::length_error("command");

        SECURITY_ATTRIBUTES sa{sizeof(sa), nullptr, TRUE};
        HANDLE out{}, writer{};
        if (!CreatePipe(&out, &writer, &sa, 0)) throw std::runtime_error("pipe");
        Handle read(out), write(writer);
        Handle nullFile(CreateFileW(L"NUL", GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                    &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr));
        if (nullFile.get() == INVALID_HANDLE_VALUE || !SetHandleInformation(out, HANDLE_FLAG_INHERIT, 0))
            throw std::runtime_error("stdio");

        // Only the two redirected handles can be inherited by the CLI.
        SIZE_T bytes = 0;
        InitializeProcThreadAttributeList(nullptr, 1, 0, &bytes);
        std::vector<unsigned char> buffer(bytes);
        auto list = reinterpret_cast<LPPROC_THREAD_ATTRIBUTE_LIST>(buffer.data());
        if (!InitializeProcThreadAttributeList(list, 1, 0, &bytes)) throw std::runtime_error("attribute list");
        struct AttributeCleanup
        {
            LPPROC_THREAD_ATTRIBUTE_LIST list;
            ~AttributeCleanup() { DeleteProcThreadAttributeList(list); }
        } cleanup{list};
        HANDLE allowed[] = { writer, nullFile.get() };
        if (!UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, allowed, sizeof(allowed), nullptr, nullptr))
            throw std::runtime_error("handle list");
        STARTUPINFOEXW si{};
        si.StartupInfo.cb = sizeof(si);
        si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
        si.StartupInfo.hStdOutput = writer;
        si.StartupInfo.hStdInput = si.StartupInfo.hStdError = nullFile.get();
        si.lpAttributeList = list;
        PROCESS_INFORMATION pi{};
        if (!CreateProcessW(exe.c_str(), cmd.data(), nullptr, nullptr, TRUE,
                            CREATE_NO_WINDOW | EXTENDED_STARTUPINFO_PRESENT, nullptr, nullptr, &si.StartupInfo, &pi))
            throw std::runtime_error("start CLI");
        Handle process(pi.hProcess), thread(pi.hThread);
        write.reset();
        Response result{};
        ULONGLONG start = GetTickCount64();
        bool exited = false;
        for (;;)
        {
            if (GetTickCount64() - start > 20000) throw std::runtime_error("CLI timeout");
            DWORD available = 0;
            if (!PeekNamedPipe(out, nullptr, 0, nullptr, &available, nullptr) && GetLastError() != ERROR_BROKEN_PIPE)
                throw std::runtime_error("peek pipe");
            if (available)
            {
                char chunk[16384];
                DWORD count = 0;
                if (!ReadFile(out, chunk, sizeof(chunk), &count, nullptr)) throw std::runtime_error("read pipe");
                result.text.append(chunk, count);
                if (result.text.size() > 16 * 1024 * 1024) throw std::length_error("output");
                continue;
            }
            if (exited) break;
            DWORD status = WaitForSingleObject(process.get(), 10);
            if (status == WAIT_FAILED) throw std::runtime_error("wait CLI");
            exited = status == WAIT_OBJECT_0;
        }
        if (!GetExitCodeProcess(process.get(), &result.code)) throw std::runtime_error("exit code");
        return result;
    }
}
