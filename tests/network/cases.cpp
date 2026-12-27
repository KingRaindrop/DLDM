#include "http.hpp"
#include "socks.hpp"

#include <array>
#include <climits>
#include <future>
#include <iostream>
#include <stdexcept>

using namespace dldm;

namespace {
int checks = 0;

void check(bool ok, const char* name) {
    if (!ok) throw std::runtime_error(name);
    ++checks;
}

template<class F>
void rejected(const char* name, F action, int status = -1, bool retryable = false, int retryAfter = 0) {
    try {
        action();
    } catch (const HttpError& e) {
        check((status < 0 || e.status == status) && e.retryable == retryable &&
              e.retryAfterSeconds == retryAfter, name);
        return;
    }
    throw std::runtime_error(name);
}

std::string get(const Remote& file, long long first = 0, long long last = -1) {
    std::string result;
    int headers = 0;
    receive(file, first, last, [&](const void* data, unsigned n) {
        if (headers != 1) throw std::runtime_error("Body delivered before headers");
        result.append(static_cast<const char*>(data), n);
        return true;
    }, [&] { ++headers; });
    if (headers != 1) throw std::runtime_error("Missing or repeated header callback");
    return result;
}

void reuse(const std::string& url) {
    const std::wstring base(url.begin(), url.end());
    const auto file = probe(base + L"/serial");
    for (int i = 0; i < 16; ++i)
        check(get(file, 1, 3) == "bcd", "Keep-alive range content");
    Remote parallel = file;
    parallel.url = base + L"/parallel";
    for (int round = 0; round < 3; ++round) {
        std::array<std::future<std::string>, 4> workers;
        for (auto& task : workers) task = std::async(std::launch::async, get, parallel, 2, 4);
        for (auto& task : workers) check(task.get() == "cde", "Concurrent keep-alive content");
    }
    const auto closeEach = probe(base + L"/retire");
    for (int i = 0; i < 3; ++i)
        check(get(closeEach, 1, 3) == "bcd", "Connection: close must allow a fresh request");
}
} // namespace

int main(int argc, char** argv) try {
    if (argc != 3) throw std::runtime_error("Use python tests/network/run.py");
    const std::string ascii = argv[1];
    const std::wstring root(ascii.begin(), ascii.end());
    const auto file = probe(root + L"/move#fragment");
    check(file.url == root + L"/ok?x=a%2Bb+c%26d", "Redirect changed the query");
    const auto signedFile = probe(root + L"/folder/signed?original=/dir/leaf");
    check(signedFile.url == root + L"/x%2fy?sig=A%2fb%2b9+%20" && get(signedFile, 0, 5) == "abcdef",
          "Signed path/query changed in probe or transfer");
    const std::wstring base = L"https://example.com/a/b%2fc?old=/dir/leaf";
    check(resolveRedirect(base, L"?sig=%2f") == L"https://example.com/a/b%2fc?sig=%2f", "Query only");
    check(resolveRedirect(base, L"?") == L"https://example.com/a/b%2fc?", "Empty query");
    check(resolveRedirect(base, L"file%2b") == L"https://example.com/a/file%2b", "Relative path");
    check(resolveRedirect(base, L"//other.com/%2f?q=%2b") == L"https://other.com/%2f?q=%2b", "New host");
    check(resolveRedirect(base, L"https://other.com/%2f?q=%2b") == L"https://other.com/%2f?q=%2b", "Absolute");
    check(resolveRedirect(base, L"/x/%2e%2e/.%2E/%2e/file?sig=/../") ==
          L"https://example.com/x/%2e%2e/.%2E/%2e/file?sig=/../", "Encoded dots or signed query changed");
    check(resolveRedirect(base, L"../../../one//two/.././three") ==
          L"https://example.com/one//three", "Literal dots and empty segments");
    check(resolveRedirect(base, L"/one//../two/..?") ==
          L"https://example.com/one/?", "Trailing parent segment");
    check(resolveRedirect(base, L"/a/.hidden/..././.") ==
          L"https://example.com/a/.hidden/.../", "Dot prefixes and trailing slash");
    for (auto invalid : {L"http://other.com/x", L"ftp://other.com/x", L"//user:pass@host/x",
                         L"//user@host/x", L"///other.com/x", L"\\other.com", L"https:host", L"/x\ny"})
        rejected("Unsafe redirect", [&] { resolveRedirect(base, invalid); });
    check(file.size == 6 && file.ranges && file.etag == L"\"v1\"", "Range metadata");
    auto first = std::async(std::launch::async, get, file, 0, 2);
    auto last = get(file, 3, 5);
    check(first.get() + last == "abcdef", "Parallel download");
    check(get(file) == "abcdef", "Full GET with If-Match");
    const auto large = probe(root + L"/large");
    constexpr long long offset = 1LL << 32;
    check(large.size == offset + 6 && get(large, offset, offset + 5) == "abcdef", "64-bit offset");
    check(probe(root + L"/name").filename == L"\u6587\u4ef6 +.txt", "UTF-8 Content-Disposition");
    check(probe(root + L"/quoted-name").filename == L"report; draft.bin", "Quoted semicolon");
    check(probe(root + L"/quoted-utf8").filename == L"report; final.bin", "Extended name priority");
    check(probe(root + L"/my%20file?q=1").filename == L"my file", "Escaped path");
    const auto unicode = probe(root + L"/\u6587\u4ef6?q=\u4e2d\u6587");
    check(unicode.filename == L"\u6587\u4ef6" && get(unicode) == "abcdef", "UTF-8 path and query");
    check(probe(root + L"?q=only").host == L"127.0.0.1", "Query must not become part of host");
    for (auto path : {L"/plain", L"/weak", L"/notag", L"/chunked", L"/unknown", L"/no-total"}) {
        const auto flat = probe(root + path);
        check(!flat.ranges && get(flat) == "abcdef", "Single stream fallback");
    }
    const auto empty = probe(root + L"/empty");
    check(empty.size == 0 && get(empty).empty(), "416 fallback for empty file");
    const auto longFile = probe(root + L"/stop");
    int chunks = 0;
    receive(longFile, 0, 131071, [&](const void*, unsigned) { ++chunks; return false; });
    check(chunks == 1, "Callback cancellation before the second block");
    rejected("Browser redirect", [&] { probe(root + L"/move", true); }, 302);
    rejected("Browser HTML", [&] { probe(root + L"/html", true); });
    rejected("Browser unknown size", [&] { probe(root + L"/unknown", true); });
    rejected("HTTP 429", [&] { probe(root + L"/429"); }, 429, true);
    rejected("Probe throttled", [&] { probe(root + L"/throttle"); }, 429, true, 12);
    rejected("Invalid Retry-After", [&] { probe(root + L"/bad-delay"); }, 429, true);
    rejected("Repeated Retry-After", [&] { probe(root + L"/two-delays"); }, 429, true);
    rejected("Overflowing Retry-After", [&] { probe(root + L"/overflow-delay"); }, 503, true, INT_MAX);
    for (auto path : {L"/date-future", L"/date-huge"}) {
        try {
            probe(root + path);
            throw std::runtime_error("Expected HTTP date backoff");
        } catch (const HttpError& e) {
            const int expected = std::wstring(path) == L"/date-future" ? 60 : 300;
            check(e.retryable && e.status == 503 && e.retryAfterSeconds <= expected &&
                  e.retryAfterSeconds >= expected - 2, "Future Retry-After date");
        }
    }
    rejected("Expired date", [&] { probe(root + L"/date-past"); }, 503, true);
    rejected("Invalid date", [&] { probe(root + L"/date-invalid"); }, 503, true);
    const auto congested = probe(root + L"/busy");
    rejected("Range transfer throttled", [&] { get(congested, 1, 5); }, 503, true, 2);
    rejected("HTTP 404", [&] { probe(root + L"/404"); }, 404);
    rejected("Invalid range", [&] { get(file, 2, 6); });
    rejected("Embedded credentials", [&] { probe(L"http://a:b@127.0.0.1/"); });
    rejected("Unsupported scheme", [&] { probe(L"file:///test"); });
    rejected("Bad port", [&] { probe(L"http://127.0.0.1:99999/"); });
    for (auto path : {L"/malformed", L"/overflow", L"/compressed", L"/duplicate"}) {
        rejected("Invalid probe metadata", [&] { probe(root + path); });
    }
    for (auto path : {L"/wrong-tag", L"/wrong-size", L"/wrong-span", L"/ignored", L"/stale"}) {
        const auto candidate = probe(root + path);
        rejected("Invalid partial response", [&] {
            receive(candidate, 1, 3, [](const void*, unsigned) -> bool {
                throw std::runtime_error("Invalid range reached file writer");
            }, [] {
                throw std::runtime_error("Invalid range reached header callback");
            });
        });
    }
    const auto cut = probe(root + L"/cut");
    rejected("Truncated body", [&] { get(cut, 1, 5); }, -1, true);
    const auto extra = probe(root + L"/extra");
    long long delivered = 0;
    rejected("Extra bytes after a complete span", [&] {
        receive(extra, 0, 65535, [&](const void*, unsigned bytes) {
            delivered += bytes;
            return true;
        });
    });
    check(delivered < 65536, "Bad framing must not produce a complete checkpoint");
    reuse(argv[2]);
    std::cout << "WinHTTP integration checks passed: " << checks << '\n';
    return 0;
} catch (const std::exception& error) {
    std::cerr << "After " << checks << " checks: " << error.what() << '\n';
    return 1;
}
