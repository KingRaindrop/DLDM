#pragma once

#include "http.hpp"
#include <map>
#include <optional>
#include <vector>

namespace dldm {
struct SocksReply {
    int status = 0;
    std::wstring url;
    std::map<unsigned, std::vector<std::wstring>> fields;
    std::wstring header(unsigned field) const;
};

// Return the expected body size (-1 if unknown), or nullopt to end a metadata
// probe at the headers. The same HTTP validation runs for both transports.
using PrepareBody = std::function<std::optional<long long>(const SocksReply&)>;
std::shared_ptr<SocksPool> newSocksPool();
void socksGet(SocksPool& pool, const Socks5Proxy& proxy, const std::wstring& url, const std::wstring& extra,
              bool redirects, const PrepareBody& prepare, const Chunk& consume);
} // namespace dldm
