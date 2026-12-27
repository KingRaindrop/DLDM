#pragma once

#include <functional>
#include <memory>
#include <stdexcept>
#include <string>

namespace dldm {
struct SocksPool;

struct Socks5Proxy {
    std::wstring host, username, password;
    int port = 0;           // Zero means use the system's proxy settings.
};

struct Remote {
    std::wstring url;       // Effective URL after redirects. May contain a signed query.
    std::wstring host;
    std::wstring etag;      // Strong, quoted validator only. Empty when unavailable.
    std::wstring mime;      // Lowercase media type without parameters.
    std::wstring filename;  // Suggested basename. The caller chooses the final path.
    long long size = -1;
    bool ranges = false;
    Socks5Proxy proxy;
    std::shared_ptr<SocksPool> pool;
    bool redirected = false; // The successful probe followed a Location.
};

struct HttpError : std::runtime_error {
    bool retryable;
    int status;
    int retryAfterSeconds;  // Delta-seconds or remaining time to HTTP-date, 0 if unusable.
    std::wstring host;      // Probe response host, never the URL or its signed query.
    explicit HttpError(const std::string& reason, bool retry = false, int code = 0, int delay = 0)
        : std::runtime_error(reason), retryable(retry), status(code), retryAfterSeconds(delay) {}
};

// Browser handoffs must supply the final URL and cannot follow additional
// redirects. Authentication and cookies are disabled for every request.
// admit runs before each request, including redirects and the non-range fallback.
using AdmitProbe = std::function<void(const std::wstring&)>;
Remote probe(const std::wstring& url, bool browser = false, const Socks5Proxy& proxy = {},
             const AdmitProbe& admit = {});

using Chunk = std::function<bool(const void*, unsigned)>;
// Optional WinHTTP destination owned by the caller. The storage must remain
// valid through the corresponding on_chunk callback. Other transports may
// still supply a separate block.
struct ReadBuffer { char* data; unsigned capacity; };
using NextBuffer = std::function<ReadBuffer()>;

// Transfer [start, end] inclusive, or (0, -1) for a complete GET. on_headers
// runs once after successful validation, before reading the body. on_chunk
// owns no buffer and returns false to stop without an additional network read.
void receive(const Remote& remote, long long start, long long end, const Chunk& on_chunk,
             const std::function<void()>& on_headers = {}, const NextBuffer& next = {});

} // namespace dldm
