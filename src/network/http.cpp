#include "http.hpp"
#include "socks.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <winhttp.h>

#include <algorithm>
#include <array>
#include <climits>
#include <iterator>
#include <list>
#include <memory>
#include <mutex>
#include <string_view>

// The bundled MinGW 8 headers predate Windows 8.1's automatic proxy mode.
#ifndef WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY
#define WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY 4
#endif
#ifndef WINHTTP_OPTION_DISABLE_GLOBAL_POOLING
#define WINHTTP_OPTION_DISABLE_GLOBAL_POOLING 195
#endif
#ifndef WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL
#define WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL 133
#define WINHTTP_PROTOCOL_FLAG_HTTP2 0x1
#endif

namespace dldm {
namespace {

using Text = std::wstring;
using View = std::wstring_view;

[[noreturn]] void failed(const char* action, DWORD code = GetLastError()) {
    const bool retry = code == ERROR_WINHTTP_TIMEOUT || code == ERROR_WINHTTP_CANNOT_CONNECT ||
                       code == ERROR_WINHTTP_NAME_NOT_RESOLVED || code == ERROR_WINHTTP_CONNECTION_ERROR ||
                       code == ERROR_WINHTTP_RESEND_REQUEST || code == ERROR_NETNAME_DELETED;
    throw HttpError(std::string(action) + " (WinHTTP " + std::to_string(code) + ")", retry);
}

Text lower(Text text) {
    for (auto& c : text)
        if (c >= L'A' && c <= L'Z') c = wchar_t(c + (L'a' - L'A'));
    return text;
}

Text trim(View text) {
    const auto first = text.find_first_not_of(L" \t");
    if (first == View::npos) return {};
    return Text(text.substr(first, text.find_last_not_of(L" \t") - first + 1));
}

// WinHTTP escapes a Unicode path but can write raw UTF-8 into the query.
// Percent-encode both consistently; leave existing escapes and '+' alone.
Text requestPath(View input) {
    if (std::all_of(input.begin(), input.end(), [](wchar_t c) { return c > 32 && c < 127; }))
        return Text(input);
    std::string utf8(input.size() * 3, '\0');
    const int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, input.data(), int(input.size()),
                                      utf8.data(), int(utf8.size()), nullptr, nullptr);
    if (!n) throw HttpError("Invalid Unicode URL");
    constexpr wchar_t hex[] = L"0123456789ABCDEF";
    Text escaped;
    for (int i = 0; i < n; ++i) {
        const unsigned char c = static_cast<unsigned char>(utf8[i]);
        if (c > 32 && c < 127) {
            escaped += wchar_t(c);
        } else {
            escaped += L'%';
            escaped += hex[c >> 4];
            escaped += hex[c & 15];
        }
    }
    return escaped;
}

// WinHTTP accepts HTTP and HTTPS only. Reject ambiguous authority strings
// before passing them to WinHttpCrackUrl, which is a parser, not a validator.
struct Target {
    Text url, host, path;
    INTERNET_PORT port;
    bool https;

    explicit Target(const Text& input) {
        if (input.empty() || input.size() > 32768 ||
            std::any_of(input.begin(), input.end(), [](wchar_t c) {
                return c < 32 || c == 127 || c == L'\\';
            }))
            throw HttpError("Invalid download URL");
        url = input.substr(0, input.find(L'#'));
        const auto sep = url.find(L"://");
        const Text scheme = lower(url.substr(0, sep));
        if (sep == Text::npos || (scheme != L"http" && scheme != L"https"))
            throw HttpError("Only HTTP and HTTPS URLs are supported");
        auto pathStart = url.find_first_of(L"/?", sep + 3);
        if (pathStart == Text::npos) pathStart = url.size();
        const auto authority = url.substr(sep + 3, pathStart - (sep + 3));
        if (authority.empty() || authority.find_first_of(L" @%") != Text::npos)
            throw HttpError("Missing host, invalid host or embedded URL credentials");
        const auto colon = authority.find_last_of(L':');
        if (colon != Text::npos && authority.back() != L']') {
            const auto value = authority.substr(colon + 1);
            if (value.empty() || value.size() > 5 ||
                value.find_first_not_of(L"0123456789") != Text::npos ||
                (value.size() == 5 && value > L"65535"))
                throw HttpError("Invalid HTTP port");
        }
        if (pathStart == url.size() || url[pathStart] == L'?') url.insert(pathStart, 1, L'/');
        URL_COMPONENTS parts{};
        parts.dwStructSize = sizeof(parts);
        parts.dwHostNameLength = DWORD(-1);
        if (!WinHttpCrackUrl(url.c_str(), DWORD(url.size()), 0, &parts) ||
            !parts.dwHostNameLength || !parts.nPort)
            throw HttpError("Invalid download URL");
        host = lower(Text(parts.lpszHostName, parts.dwHostNameLength));
        if (std::any_of(host.begin(), host.end(), [](wchar_t ch) { return ch > 127; })) {
            wchar_t ascii[256];
            const int count = IdnToAscii(IDN_USE_STD3_ASCII_RULES, host.data(), int(host.size()),
                                         ascii, int(std::size(ascii)));
            if (!count) throw HttpError("Invalid international host name");
            host = lower(Text(ascii, size_t(count)));
        }
        https = parts.nScheme == INTERNET_SCHEME_HTTPS;
        path = requestPath(View(url).substr(pathStart));
        port = parts.nPort;
    }
};

struct Close {
    void operator()(HINTERNET h) const noexcept { WinHttpCloseHandle(h); }
};
using Handle = std::unique_ptr<void, Close>;

void option(HINTERNET handle, DWORD name, DWORD value) {
    if (!WinHttpSetOption(handle, name, &value, sizeof(value)))
        failed("Could not configure WinHTTP");
}

HINTERNET session() {
    // Share the connection pool, never a request handle, between workers.
    static const Handle shared = [] {
        Handle h(WinHttpOpen(L"DLDM/0.2", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                             WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0));
        if (!h) failed("Could not open HTTP session");
        if (!WinHttpSetTimeouts(h.get(), 5000, 5000, 5000, 5000))
            failed("Could not configure HTTP timeouts");
        // Retain WinHTTP's built-in keep-alive and enable HTTP/2 negotiation.
        // Windows manages live sockets, validation and fallback to HTTP/1.1.
        option(h.get(), WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL, WINHTTP_PROTOCOL_FLAG_HTTP2);
        // Avoid sharing sockets with unrelated WinHTTP sessions. This flag
        // isn't available on every Windows build, so use it where supported.
        DWORD on = TRUE;
        WinHttpSetOption(h.get(), WINHTTP_OPTION_DISABLE_GLOBAL_POOLING, &on, sizeof(on));
        return h;
    }();
    return shared.get();
}

// Cache logical WinHttpConnect handles, not live requests. Eviction only drops
// the cache reference; a transfer in progress still owns its connection handle.
std::shared_ptr<void> connectTo(const Target& target) {
    struct Endpoint {
        Text host;
        INTERNET_PORT port;
        bool https;
        std::shared_ptr<void> handle;
    };
    const auto pool = session();  // Its lifetime must exceed the endpoint cache.
    static std::mutex mutex;
    static std::list<Endpoint> recent;
    std::lock_guard<std::mutex> lock(mutex);
    auto found = std::find_if(recent.begin(), recent.end(), [&](const auto& item) {
        return item.host == target.host && item.port == target.port && item.https == target.https;
    });
    if (found != recent.end()) {
        recent.splice(recent.begin(), recent, found);
    } else {
        Handle connection(WinHttpConnect(pool, target.host.c_str(), target.port, 0));
        if (!connection) failed("Could not open connection");
        recent.push_front({target.host, target.port, target.https, std::move(connection)});
        if (recent.size() > 16) recent.pop_back();
    }
    return recent.front().handle;
}

enum class RequestKind { discover, browser, transfer };

struct Response {
    std::shared_ptr<void> connection;
    Handle request;
    int status;
    const SocksReply* proxyReply = nullptr;

    explicit Response(const SocksReply& reply) : status(reply.status), proxyReply(&reply) {}

    Response(const Target& target, const Text& extra, RequestKind kind) : connection(connectTo(target)) {
        const DWORD flags = target.https ? WINHTTP_FLAG_SECURE : 0;
        const wchar_t* types[] = {L"*/*", nullptr};
        request.reset(WinHttpOpenRequest(connection.get(), L"GET", target.path.c_str(), nullptr,
                                         WINHTTP_NO_REFERER, types, flags));
        if (!request) failed("Could not open request");
        const auto h = request.get();
        if (kind == RequestKind::browser && !WinHttpSetTimeouts(h, 2000, 2500, 2000, 3000))
            failed("Could not configure browser handoff timeouts");
        // The probe explicitly admits each redirect target before connecting.
        option(h, WINHTTP_OPTION_DISABLE_FEATURE, WINHTTP_DISABLE_COOKIES |
               WINHTTP_DISABLE_AUTHENTICATION | WINHTTP_DISABLE_REDIRECTS);
        option(h, WINHTTP_OPTION_AUTOLOGON_POLICY, WINHTTP_AUTOLOGON_SECURITY_LEVEL_HIGH);
        option(h, WINHTTP_OPTION_REDIRECT_POLICY, WINHTTP_OPTION_REDIRECT_POLICY_NEVER);
        const Text headers = L"Accept-Encoding: identity\r\n" + extra;
        if (!WinHttpSendRequest(h, headers.c_str(), DWORD(headers.size()),
                                WINHTTP_NO_REQUEST_DATA, 0, 0, 0))
            failed("HTTP request failed");
        if (!WinHttpReceiveResponse(h, nullptr)) failed("Could not receive HTTP headers");
        DWORD result = 0, bytes = sizeof(result);
        if (!WinHttpQueryHeaders(h, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                                 nullptr, &result, &bytes, nullptr))
            failed("Missing HTTP status");
        status = int(result);
    }

    Text effective_url() const {
        Text url(32769, L'\0');
        DWORD bytes = DWORD(url.size() * sizeof(wchar_t));
        if (!WinHttpQueryOption(request.get(), WINHTTP_OPTION_URL, url.data(), &bytes))
            failed("Could not get effective URL");
        url.resize(url.find(L'\0'));
        return url;
    }

    Text header(DWORD field) const {
        if (proxyReply) return proxyReply->header(field);
        // Most per-range fields (length, ETag, Content-Range) fit inline.
        // Avoid a sizing call and temporary allocation on every response.
        wchar_t small[128];
        wchar_t* value = small;
        Text large;
        DWORD bytes = sizeof(small), index = 0;
        if (!WinHttpQueryHeaders(request.get(), field, nullptr, value, &bytes, &index)) {
            const auto error = GetLastError();
            if (error == ERROR_WINHTTP_HEADER_NOT_FOUND) return {};
            if (error != ERROR_INSUFFICIENT_BUFFER) failed("HTTP header lookup failed", error);
            if (bytes < sizeof(wchar_t) || bytes > 65536 || bytes % sizeof(wchar_t))
                throw HttpError("Invalid HTTP header length");
            large.resize(bytes / sizeof(wchar_t));
            value = large.data();
            index = 0;
            if (!WinHttpQueryHeaders(request.get(), field, nullptr, value, &bytes, &index))
                failed("HTTP header lookup failed");
        }
        const View result(value, bytes / sizeof(wchar_t));
        // All fields requested by this client are singletons for our subset
        // of HTTP. In particular, never select one of two competing ETags.
        bytes = 0;
        if (WinHttpQueryHeaders(request.get(), field, nullptr, nullptr, &bytes, &index) ||
            GetLastError() != ERROR_WINHTTP_HEADER_NOT_FOUND)
            throw HttpError("Duplicate or ambiguous HTTP header");
        return trim(result);
    }

    int retryAfter() const {
        if (status != 429 && status != 503) return 0;
        Text seconds;
        try {
            seconds = header(WINHTTP_QUERY_RETRY_AFTER);
        } catch (const HttpError&) {
            return 0; // A malformed optional hint must not conceal server throttling.
        }
        // WinHTTP accepts incomplete dates as well. Require a round trip of
        // the HTTP wire format so malformed hints keep the normal backoff.
        if (seconds.size() == 29 && seconds[3] == L',') {
            SYSTEMTIME parsed{}, normalized{};
            FILETIME target{}, now{};
            wchar_t canonical[WINHTTP_TIME_FORMAT_BUFSIZE]{};
            if (!WinHttpTimeToSystemTime(seconds.c_str(), &parsed) ||
                !SystemTimeToFileTime(&parsed, &target) ||
                !FileTimeToSystemTime(&target, &normalized) ||
                !WinHttpTimeFromSystemTime(&normalized, canonical) || seconds != canonical) return 0;
            GetSystemTimeAsFileTime(&now);
            const auto ticks = [](FILETIME t) {
                return (static_cast<unsigned long long>(t.dwHighDateTime) << 32) | t.dwLowDateTime;
            };
            if (ticks(target) <= ticks(now)) return 0;
            // Never retry before the advertised second. The caller still
            // rejects delays over 120 seconds, including very distant dates.
            const auto delay = (ticks(target) - ticks(now) + 9999999) / 10000000;
            return delay > INT_MAX ? INT_MAX : int(delay);
        }
        int delay = 0;
        for (auto c : seconds) {
            if (c < L'0' || c > L'9') return 0;
            const int digit = c - L'0';
            delay = delay > (INT_MAX - digit) / 10 ? INT_MAX : delay * 10 + digit;
        }
        return delay;
    }

    [[noreturn]] void unexpected() const {
        const bool retry = status == 408 || status == 425 || status == 429 ||
                           (status >= 500 && status <= 599 && status != 501 && status != 505);
        throw HttpError("Unexpected HTTP status " + std::to_string(status), retry, status, retryAfter());
    }

    void stream(long long expected, const Chunk& consume, const NextBuffer& next = {}) const {
        std::array<char, 16 * 1024> fallback;
        long long total = 0;
        for (;;) {
            const auto block = next ? next() : ReadBuffer{fallback.data(), unsigned(fallback.size())};
            if (!block.data || !block.capacity) throw HttpError("Invalid receive buffer");
            DWORD got = 0;
            if (!WinHttpReadData(request.get(), block.data, block.capacity, &got))
                failed("HTTP body read failed");
            if (!got) break;
            const auto limit = expected < 0 ? LLONG_MAX : expected;
            if (got > limit - total) throw HttpError("HTTP body longer than requested");
            total += got;
            if (total == expected) {
                // The writer may checkpoint a span as soon as its last byte is
                // delivered. Verify EOF first, including for chunked responses.
                char extra;
                DWORD tail = 0;
                if (!WinHttpReadData(request.get(), &extra, 1, &tail))
                    failed("HTTP response did not terminate cleanly");
                if (tail) throw HttpError("HTTP body longer than requested");
                consume(block.data, got);
                return;
            }
            if (!consume(block.data, got)) return;
        }
        if (expected >= 0 && total != expected) throw HttpError("Incomplete HTTP body", true);
    }
};

// No signs, partial parses or integer overflow in server-supplied offsets.
long long decimal(View number) {
    if (number.empty()) throw HttpError("Missing HTTP length");
    long long value = 0;
    for (wchar_t ch : number) {
        if (ch < L'0' || ch > L'9' || value > (LLONG_MAX - (ch - L'0')) / 10)
            throw HttpError("Invalid HTTP length or offset");
        value = value * 10 + (ch - L'0');
    }
    return value;
}

bool strong(const Text& tag) {
    // Restrict If-Range/If-Match to a single printable, quoted entity tag.
    return tag.size() >= 2 && tag.front() == L'"' && tag.back() == L'"' &&
           std::all_of(tag.begin() + 1, tag.end() - 1, [](wchar_t ch) {
               return ch > 32 && ch < 127 && ch != L'"';
           });
}

struct Metadata {
    Text tag, mime;
    long long size = -1;

    Metadata(const Response& response, long long first, long long last) {
        const auto encoding = lower(response.header(WINHTTP_QUERY_CONTENT_ENCODING));
        if (!encoding.empty() && encoding != L"identity")
            throw HttpError("Server ignored the identity content encoding");
        const auto contentType = response.header(WINHTTP_QUERY_CONTENT_TYPE);
        mime = lower(trim(contentType.substr(0, contentType.find(L';'))));
        if (mime == L"multipart/byteranges") throw HttpError("Unexpected multipart range");
        auto etag = response.header(WINHTTP_QUERY_ETAG);
        if (strong(etag)) tag = std::move(etag);
        const auto length = response.header(WINHTTP_QUERY_CONTENT_LENGTH);
        const auto transfer = lower(response.header(WINHTTP_QUERY_TRANSFER_ENCODING));
        if (!transfer.empty() && (transfer != L"chunked" || !length.empty()))
            throw HttpError("Ambiguous HTTP body framing");
        const long long bodyBytes = length.empty() ? -1 : decimal(length);
        const auto range = response.header(WINHTTP_QUERY_CONTENT_RANGE);
        if (response.status == 200) {
            if (!range.empty()) throw HttpError("Unexpected Content-Range in a full response");
            size = bodyBytes;
            return;
        }
        const auto dash = range.find(L'-', 6);
        const auto slash = range.find(L'/', 6);
        if (lower(range.substr(0, 6)) != L"bytes " || dash == Text::npos ||
            slash == Text::npos || dash >= slash ||
            decimal(View(range).substr(6, dash - 6)) != first ||
            decimal(View(range).substr(dash + 1, slash - dash - 1)) != last ||
            (bodyBytes >= 0 && bodyBytes != last - first + 1))
            throw HttpError("Mismatched HTTP range", false, response.status);
        const auto total = View(range).substr(slash + 1);
        if (total != L"*") {
            size = decimal(total);
            if (size <= last) throw HttpError("Range exceeds the advertised file size");
        }
    }
};

// Decode filename*=UTF-8'language'value and URL path components. A plus sign
// stays literal in a filename (it is not an HTML form field).
Text decode(View input) {
    auto digit = [](wchar_t ch) {
        if (ch >= L'0' && ch <= L'9') return int(ch - L'0');
        if (ch >= L'a' && ch <= L'f') return int(ch - L'a') + 10;
        if (ch >= L'A' && ch <= L'F') return int(ch - L'A') + 10;
        return -1;
    };
    std::string bytes;
    for (size_t i = 0; i < input.size(); ++i) {
        if (input[i] == L'%' && i + 2 < input.size()) {
            int a = digit(input[i + 1]), b = digit(input[i + 2]);
            if (a >= 0 && b >= 0) {
                bytes.push_back(char(a * 16 + b));
                i += 2;
                continue;
            }
        }
        if (input[i] > 127) return Text(input);
        bytes.push_back(char(input[i]));
    }
    if (bytes.empty()) return {};
    Text result(bytes.size(), L'\0');
    int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes.data(), int(bytes.size()),
                                result.data(), int(result.size()));
    if (!n) return {};
    result.resize(size_t(n));
    return result;
}

Text filename(const Text& disposition, const Text& path) {
    Text name;
    for (size_t i = disposition.find(L';'); i != Text::npos;) {
        // A quoted filename may contain semicolons. A quoted-pair inside the
        // string cannot end that string and introduce another parameter.
        bool quoted = false;
        size_t next = i + 1;
        for (; next < disposition.size(); ++next) {
            const auto c = disposition[next];
            if (quoted && c == L'\\' && next + 1 < disposition.size()) ++next;
            else if (c == L'"') quoted = !quoted;
            else if (!quoted && c == L';') break;
        }
        if (quoted) break;
        const Text part = trim(View(disposition).substr(i + 1, next - i - 1));
        i = next == disposition.size() ? Text::npos : next;
        const auto eq = part.find(L'=');
        if (eq == Text::npos) continue;
        const auto key = lower(trim(part.substr(0, eq)));
        auto value = trim(part.substr(eq + 1));
        if (value.size() >= 2 && value.front() == L'"' && value.back() == L'"')
            value = value.substr(1, value.size() - 2);
        if (key == L"filename") name = value;
        if (key == L"filename*" && lower(value.substr(0, 6)) == L"utf-8'") {
            const auto lang = value.find(L'\'', 6);
            if (lang != Text::npos) {
                const Text utf8 = decode(View(value).substr(lang + 1));
                if (!utf8.empty()) { name = utf8; break; }
            }
        }
    }
    // This layer extracts a basename only. The destination owner applies
    // Windows device, length and profile rules before accepting the suggestion.
    auto leaf = [](const Text& value) {
        auto result = trim(value.substr(value.find_last_of(L"/\\") + 1));
        if (result == L"." || result == L".." || result.find_first_of(L"<>:\"|?*") != Text::npos ||
            std::any_of(result.begin(), result.end(), [](wchar_t c) { return c < 32 || c == 127; }))
            result.clear();
        return result;
    };
    name = leaf(name);
    if (!name.empty()) return name;
    const auto clean = path.substr(0, path.find(L'?'));
    name = leaf(decode(View(clean).substr(clean.find_last_of(L'/') + 1)));
    if (name.empty()) return L"download.bin";
    return name;
}

bool rejectsRange(int status) { return status == 416 || status == 400 || status == 501; }

Remote describe(const Response& response, const Target& finalTarget, bool browser) {
    if (response.status != 206 && response.status != 200) response.unexpected();
    const Metadata meta(response, 0, 0);
    if (browser && (meta.size <= 0 || meta.mime == L"text/html" || meta.mime == L"application/xhtml+xml"))
        throw HttpError("Could not verify browser download");
    const bool partial = response.status == 206;
    Remote result;
    result.url = finalTarget.url;
    result.host = finalTarget.host;
    result.etag = meta.tag;
    result.mime = meta.mime;
    result.filename = filename(response.header(WINHTTP_QUERY_CONTENT_DISPOSITION), finalTarget.path);
    result.size = meta.size;
    result.ranges = partial && meta.size > 0 && !meta.tag.empty();
    return result;
}

Text wireUrl(const Target& target) {
    auto host = target.host;
    if (host.find(L':') != Text::npos && host.front() != L'[') host = L"[" + host + L"]";
    if (target.port != (target.https ? 443 : 80)) host += L":" + std::to_wstring(target.port);
    return (target.https ? L"https://" : L"http://") + host + target.path;
}
} // namespace

Remote probe(const std::wstring& url, bool browser, const Socks5Proxy& proxy, const AdmitProbe& admit) {
    const Target original(url);
    Target target = original;
    Text range = L"Range: bytes=0-0\r\n";
    const Chunk discard = [](const void*, unsigned) { return true; };
    auto pool = proxy.port ? newSocksPool() : nullptr;
    const auto kind = browser ? RequestKind::browser : RequestKind::discover;
    int hops = 0;
    for (;;) {
        if (admit) admit(target.host);
        Remote result;
        std::optional<Target> next;
        auto prepare = [&](const Response& response) -> std::optional<long long> {
            const int status = response.status;
            if (!browser && (status == 301 || status == 302 || status == 303 || status == 307 || status == 308)) {
                if (++hops > 8) throw HttpError("Too many HTTP redirects");
                next.emplace(resolveRedirect(wireUrl(target), response.header(WINHTTP_QUERY_LOCATION)));
                return std::nullopt;
            }
            if (!range.empty() && rejectsRange(status)) {
                range.clear();
                hops = 0;
                next = original;
                return std::nullopt;
            }
            if (range.empty() && status != 200) response.unexpected();
            result = describe(response, Target(pool ? wireUrl(target) : response.effective_url()), browser);
            result.proxy = proxy;
            result.pool = pool;
            result.redirected = hops != 0;
            if (status == 206) return 1;
            return std::nullopt; // The server ignored Range. Don't download the body twice.
        };
        try {
            if (pool) {
                socksGet(*pool, proxy, wireUrl(target), range,
                         [&](const SocksReply& reply) { return prepare(Response(reply)); }, discard);
            } else {
                Response response(target, range, kind);
                if (auto bytes = prepare(response)) response.stream(*bytes, discard);
            }
        } catch (HttpError& error) {
            error.host = target.host;
            throw;
        }
        if (!next) return result;
        target = std::move(*next);
    }
}

void receive(const Remote& remote, long long start, long long end, const Chunk& on_chunk,
             const std::function<void()>& on_headers, const NextBuffer& next) {
    const bool partial = end != -1;
    if (!on_chunk || start < 0 || (!partial && start != 0) ||
        (partial && (!remote.ranges || !strong(remote.etag) || end < start || end >= remote.size)) ||
        (!remote.etag.empty() && !strong(remote.etag)))
        throw HttpError("Invalid transfer interval or validator");

    Text headers;
    if (partial) {
        headers = L"Range: bytes=" + std::to_wstring(start) + L"-" + std::to_wstring(end) +
                  L"\r\nIf-Range: " + remote.etag + L"\r\n";
    } else if (!remote.etag.empty()) {
        headers = L"If-Match: " + remote.etag + L"\r\n";
    }
    auto validate = [&](const Response& response) {
        if (partial && response.status == 200)
            throw HttpError("Resource changed or range ignored. Restart the download", false, 200);
        if (response.status != (partial ? 206 : 200)) response.unexpected();
        const Metadata meta(response, start, end);
        if ((!remote.etag.empty() && meta.tag != remote.etag) ||
            (remote.size >= 0 && (partial || meta.size >= 0) && remote.size != meta.size) ||
            (!remote.mime.empty() && !meta.mime.empty() && remote.mime != meta.mime))
            throw HttpError("Resource changed. Restart the download", false, response.status);
        if (on_headers) on_headers();
        return partial ? end - start + 1 : (remote.size >= 0 ? remote.size : meta.size);
    };
    const Target target(remote.url);
    if (remote.proxy.port) {
        if (!remote.pool) throw HttpError("SOCKS5 connection failed");
        socksGet(*remote.pool, remote.proxy, wireUrl(target), headers,
                 [&](const SocksReply& reply) { return validate(Response(reply)); }, on_chunk);
        return;
    }
    const Response response(target, headers, RequestKind::transfer);
    response.stream(validate(response), on_chunk, next);
}

} // namespace dldm
