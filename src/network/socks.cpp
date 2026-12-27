#include "socks.hpp"

#include <winsock2.h>
#include <windows.h>
#include <winhttp.h>
#include <curl/curl.h>

#include <algorithm>
#include <climits>
#include <exception>
#include <memory>
#include <mutex>
#include <string_view>

namespace dldm {
// A pool belongs to precisely one download. The coordinator releases the last
// handles before its thread exits, outside Windows TLS teardown/loader locks.
struct SocksPool {
    using Easy = std::unique_ptr<CURL, decltype(&curl_easy_cleanup)>;
    std::mutex mutex;
    std::vector<Easy> idle;

    Easy acquire() {
        std::lock_guard<std::mutex> guard(mutex);
        if (idle.empty()) return Easy(curl_easy_init(), curl_easy_cleanup);
        auto handle = std::move(idle.back());
        idle.pop_back();
        return handle;
    }
    void recycle(Easy handle) {
        curl_easy_reset(handle.get()); // Clear callback pointers, retain connections.
        std::lock_guard<std::mutex> guard(mutex);
        idle.push_back(std::move(handle));
    }
};

std::shared_ptr<SocksPool> newSocksPool() { return std::make_shared<SocksPool>(); }

namespace {
using std::string;
using std::wstring;
using View = std::string_view;

string encode(const wstring& input) {
    if (input.empty()) return {};
    string bytes(input.size() * 3, '\0');
    const int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, input.data(), int(input.size()),
                                      bytes.data(), int(bytes.size()), nullptr, nullptr);
    if (!n) throw HttpError("Invalid Unicode URL");
    bytes.resize(size_t(n));
    return bytes;
}

wstring decode(View input) {
    if (input.empty()) return {};
    wstring value(input.size(), L'\0');
    const int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, input.data(), int(input.size()),
                                      value.data(), int(value.size()));
    if (!n) return wstring(input.begin(), input.end()); // Legacy HTTP field octets.
    value.resize(size_t(n));
    return value;
}

void checked(CURLcode error) {
    if (error != CURLE_OK) throw HttpError("SOCKS5 request failed");
}

[[noreturn]] void networkError(CURL* handle, CURLcode error) {
    // Never attach an error buffer, URL or proxy credentials to a queue error.
    if (error == CURLE_PROXY) {
        long reason = 0;
        curl_easy_getinfo(handle, CURLINFO_PROXY_ERROR, &reason);
        if (reason == CURLPX_USER_REJECTED || reason == CURLPX_NO_AUTH ||
            reason == CURLPX_UNKNOWN_MODE)
            throw HttpError("SOCKS5 authentication failed");
        // An interrupted handshake (including EOF while awaiting the auth
        // reply) has no rejection verdict. Reuse the bounded probe/lane retry
        // budget only for transport errors, never for explicit proxy replies.
        const bool interrupted = reason == CURLPX_CLOSED ||
            reason == CURLPX_RECV_CONNECT || reason == CURLPX_SEND_CONNECT ||
            reason == CURLPX_RECV_AUTH || reason == CURLPX_SEND_AUTH ||
            reason == CURLPX_RECV_ADDRESS || reason == CURLPX_RECV_REQACK ||
            reason == CURLPX_SEND_REQUEST;
        throw HttpError("SOCKS5 connection failed", interrupted);
    }
    if (error == CURLE_PEER_FAILED_VERIFICATION || error == CURLE_SSL_CONNECT_ERROR ||
        error == CURLE_SSL_CERTPROBLEM || error == CURLE_SSL_ISSUER_ERROR)
        throw HttpError("SOCKS5 TLS verification failed");
    if (error == CURLE_COULDNT_CONNECT || error == CURLE_COULDNT_RESOLVE_PROXY ||
        error == CURLE_OPERATION_TIMEDOUT || error == CURLE_RECV_ERROR ||
        error == CURLE_SEND_ERROR || error == CURLE_PARTIAL_FILE || error == CURLE_GOT_NOTHING)
        throw HttpError("SOCKS5 connection failed", true);
    throw HttpError("SOCKS5 request failed");
}

struct Headers {
    curl_slist* list = nullptr;
    ~Headers() { curl_slist_free_all(list); }
    void add(const string& line) {
        auto next = curl_slist_append(list, line.c_str());
        if (!next) throw HttpError("SOCKS5 request failed");
        list = next;
    }
};

void initializeCurl() {
    static const auto initialized = curl_global_init(CURL_GLOBAL_DEFAULT);
    checked(initialized);
}

// Resolve literal "." and ".." segments on the validated absolute path.
// Encoded dots are data in a signed request. Do not collapse empty segments
// or touch the authority, query or fragment.
string removeDotSegments(const string& url) {
    const auto start = url.find_first_of("/?#", url.find("://") + 3);
    if (start == string::npos || url[start] != '/') return url;
    const auto end = std::min(url.find_first_of("?#", start), url.size());
    if (url.find("/.", start) >= end) return url;
    string result = url.substr(0, start);
    for (size_t pos = start; pos < end;) {
        const auto next = std::min(url.find('/', pos + 1), end);
        const View segment(url.data() + pos + 1, next - pos - 1);
        if (segment == "." || segment == "..") {
            if (segment == ".." && result.size() > start) result.resize(result.rfind('/'));
            if (next == end) result += '/';
        } else {
            result.append(url, pos, next - pos);
        }
        pos = next;
    }
    return result.append(url, end, string::npos);
}

// Resolve a relative Location without implicitly allowing a scheme downgrade,
// credentials, or a non-HTTP protocol at any step in the redirect chain.
string redirected(const string& url, const wstring& location) {
    if (location.empty() || location.size() > 32768 ||
        std::any_of(location.begin(), location.end(), [](wchar_t c) {
            return c < 32 || c == 127 || c == L'\\';
        }))
        throw HttpError("Invalid HTTP redirect");

    // curl_url_set(base, relative) re-encodes the Location, even changing
    // the case of existing %xx escapes in signed paths and queries. Join the
    // raw reference to wireUrl's canonical origin/path first. CURLU validates
    // the absolute URL but its dot removal would also interpret %2e as ".".
    string absolute = encode(location);
    const auto scheme = url.find("://");
    const auto path = url.find('/', scheme + 3);
    if (scheme == string::npos || path == string::npos) throw HttpError("Invalid HTTP redirect");
    const auto delimiter = absolute.find_first_of(":/?#");
    if (delimiter != string::npos && absolute[delimiter] == ':') {
        if (absolute.compare(delimiter, 3, "://")) throw HttpError("Invalid HTTP redirect");
    } else if (absolute.compare(0, 2, "//") == 0) {
        if (absolute.size() < 3 || absolute[2] == '/') throw HttpError("Invalid HTTP redirect");
        absolute.insert(0, url, 0, scheme + 1);
    } else {
        const auto query = url.find('?', path);
        const auto keep = absolute[0] == '/' ? path : absolute[0] == '#' ? url.size() :
                          absolute[0] == '?' ? query : url.rfind('/', query) + 1;
        absolute.insert(0, url, 0, keep);
    }
    std::unique_ptr<CURLU, decltype(&curl_url_cleanup)> parsed(curl_url(), curl_url_cleanup);
    if (!parsed || curl_url_set(parsed.get(), CURLUPART_URL, absolute.c_str(),
                                 CURLU_DISALLOW_USER | CURLU_ALLOW_SPACE | CURLU_PATH_AS_IS))
        throw HttpError("Invalid HTTP redirect");
    char* raw = nullptr;
    if (curl_url_get(parsed.get(), CURLUPART_URL, &raw, CURLU_GET_EMPTY))
        throw HttpError("Invalid HTTP redirect");
    std::unique_ptr<char, decltype(&curl_free)> cleanup(raw, curl_free);
    string next(raw);
    if (next.size() > 32768 || (next.compare(0, 8, "https://") &&
        (next.compare(0, 7, "http://") || url.compare(0, 8, "https://") == 0)))
        throw HttpError("Invalid HTTP redirect");
    return removeDotSegments(next);
}

struct Transfer {
    CURL* handle;
    const PrepareBody& prepare;
    const Chunk& consume;
    SocksReply reply;
    long long expected = -1, total = 0;
    bool ready = false, stopped = false;
    std::exception_ptr failure;
    string last;

    Transfer(CURL* h, const PrepareBody& p, const Chunk& c)
        : handle(h), prepare(p), consume(c) {}

    bool header(View line) {
        if (ready) return true; // Trailers cannot override the validated headers.
        if (line.size() > 65536 || line.find('\0') != View::npos)
            throw HttpError("Invalid HTTP header length");
        if (line.substr(0, 5) == "HTTP/") {
            reply.fields.clear();
            return true;
        }
        if (line == "\r\n" || line == "\n") {
            long status = 0;
            checked(curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &status));
            if (status < 200) return true;
            reply.status = int(status);
            ready = true;
            const auto size = prepare(reply);
            if (!size) return false;
            expected = *size;
            return true;
        }
        const auto colon = line.find(':');
        if (colon == View::npos || !colon || line.front() == ' ' || line.front() == '\t')
            throw HttpError("Invalid HTTP header");
        static const std::map<string, unsigned> keys{
            {"content-length", WINHTTP_QUERY_CONTENT_LENGTH}, {"content-range", WINHTTP_QUERY_CONTENT_RANGE},
            {"transfer-encoding", WINHTTP_QUERY_TRANSFER_ENCODING}, {"content-type", WINHTTP_QUERY_CONTENT_TYPE},
            {"etag", WINHTTP_QUERY_ETAG}, {"content-encoding", WINHTTP_QUERY_CONTENT_ENCODING},
            {"content-disposition", WINHTTP_QUERY_CONTENT_DISPOSITION},
            {"retry-after", WINHTTP_QUERY_RETRY_AFTER}, {"location", WINHTTP_QUERY_LOCATION}};
        string name(line.substr(0, colon));
        for (auto& c : name) if (c >= 'A' && c <= 'Z') c = char(c + ('a' - 'A'));
        const auto key = keys.find(name);
        if (key == keys.end()) return true;
        line.remove_prefix(colon + 1);
        while (!line.empty() && (line.front() == ' ' || line.front() == '\t')) line.remove_prefix(1);
        line = line.substr(0, line.find_last_not_of(" \t\r\n") + 1);
        reply.fields[key->second].push_back(decode(line));
        return true;
    }

    bool body(View bytes) {
        if (!ready) throw HttpError("Missing HTTP status");
        const auto limit = expected < 0 ? LLONG_MAX : expected;
        if (bytes.size() > static_cast<unsigned long long>(limit - total))
            throw HttpError("HTTP body longer than requested");
        total += static_cast<long long>(bytes.size());
        if (total == expected) {
            // A checkpoint may commit this block. Wait for clean EOF first.
            last.assign(bytes.data(), bytes.size());
            return true;
        }
        return consume(bytes.data(), unsigned(bytes.size()));
    }

    template<bool isHeader>
    static size_t write(char* data, size_t size, size_t count, void* user) noexcept {
        auto& request = *static_cast<Transfer*>(user);
        try {
            const View bytes(data, size * count);
            if (isHeader ? request.header(bytes) : request.body(bytes)) return bytes.size();
            request.stopped = true;
        } catch (...) {
            request.failure = std::current_exception();
        }
        return CURL_WRITEFUNC_ERROR;
    }
};
} // namespace

std::wstring SocksReply::header(unsigned field) const {
    auto it = fields.find(field);
    if (it == fields.end()) return {};
    if (it->second.size() != 1) throw HttpError("Duplicate or ambiguous HTTP header");
    return it->second.front();
}

std::wstring resolveRedirect(const wstring& url, const wstring& location) {
    initializeCurl();
    return decode(redirected(encode(url), location));
}

void socksGet(SocksPool& pool, const Socks5Proxy& proxy, const wstring& address, const wstring& extra,
              const PrepareBody& prepare, const Chunk& consume) {
    initializeCurl();
    auto easy = pool.acquire();
    auto* h = easy.get();
    if (!h) throw HttpError("SOCKS5 request failed");
    const auto host = proxy.host.find(L':') == wstring::npos ? proxy.host : L"[" + proxy.host + L"]";
    const string server = "socks5h://" + encode(host) + ":" + std::to_string(proxy.port);
    checked(curl_easy_setopt(h, CURLOPT_PROXY, server.c_str()));
    checked(curl_easy_setopt(h, CURLOPT_NOPROXY, "")); // Also override NO_PROXY for explicit selections.
    checked(curl_easy_setopt(h, CURLOPT_SOCKS5_AUTH, long(CURLAUTH_BASIC)));
    if (!proxy.username.empty()) {
        checked(curl_easy_setopt(h, CURLOPT_PROXYUSERNAME, encode(proxy.username).c_str()));
        checked(curl_easy_setopt(h, CURLOPT_PROXYPASSWORD, encode(proxy.password).c_str()));
    }
    checked(curl_easy_setopt(h, CURLOPT_PROTOCOLS_STR, "http,https"));
    checked(curl_easy_setopt(h, CURLOPT_DISALLOW_USERNAME_IN_URL, 1L));
    checked(curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT, 10L));
    checked(curl_easy_setopt(h, CURLOPT_LOW_SPEED_LIMIT, 1L));
    checked(curl_easy_setopt(h, CURLOPT_LOW_SPEED_TIME, 15L));
    checked(curl_easy_setopt(h, CURLOPT_USERAGENT, "DLDM/0.2"));
    checked(curl_easy_setopt(h, CURLOPT_HEADERFUNCTION, Transfer::write<true>));
    checked(curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, Transfer::write<false>));
    Headers headers;
    headers.add("Accept-Encoding: identity");
    for (size_t start = 0; start < extra.size();) {
        auto end = extra.find(L"\r\n", start);
        headers.add(encode(extra.substr(start, end - start)));
        if (end == wstring::npos) break;
        start = end + 2;
    }
    checked(curl_easy_setopt(h, CURLOPT_HTTPHEADER, headers.list));
    Transfer request(h, prepare, consume);
    const auto wire = encode(address);
    checked(curl_easy_setopt(h, CURLOPT_URL, wire.c_str()));
    // curl_easy_perform encodes the path a second time even with an absolute
    // URL. Supply the exact origin-form target already validated and escaped
    // by Target. The URL still selects the origin and TLS peer.
    const auto path = wire.find('/', wire.find("://") + 3);
    if (path == string::npos) throw HttpError("Invalid HTTP request target");
    checked(curl_easy_setopt(h, CURLOPT_REQUEST_TARGET, wire.c_str() + path));
    checked(curl_easy_setopt(h, CURLOPT_HEADERDATA, &request));
    checked(curl_easy_setopt(h, CURLOPT_WRITEDATA, &request));
    const auto result = curl_easy_perform(h);
    if (request.failure) std::rethrow_exception(request.failure);
    if (request.stopped && result == CURLE_WRITE_ERROR) return;
    if (result != CURLE_OK) networkError(h, result);
    if (!request.ready || (request.expected >= 0 && request.total != request.expected))
        throw HttpError("Incomplete HTTP body", true);
    if (!request.last.empty()) consume(request.last.data(), unsigned(request.last.size()));
    pool.recycle(std::move(easy));
}
} // namespace dldm
