#pragma once
#include "core.hpp"
#include <algorithm>
#include <string_view>

namespace dldm {
// The proxy transport sends wireUrl verbatim via CURLOPT_REQUEST_TARGET.
// Older engines could instead let curl normalize the path or query *after*
// recording wireUrl. Preserve the old queue format only for targets whose
// spelling is invariant. In particular, do not infer identity from an ETag
// shared by two different request targets.
class CheckpointTarget {
    static constexpr std::wstring_view marker=L"DLDM/socks-wire/1\n";

    static bool ambiguous(const Remote& remote) {
        if(!remote.proxy.port) return false;
        const auto& s=remote.url;
        const auto path=s.find(L'/',s.find(L"://")+3);
        if(path==wstring::npos||s.back()==L'?') return true;
        // The bundled curl transport formerly retrieved CURLUPART_PATH with
        // CURLU_URLENCODE but CURLUPART_QUERY with CURLU_GET_EMPTY. An
        // otherwise ordinary signed query alone therefore needs no migration.
        if(s.find_first_not_of(L"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
                               L"0123456789-._~/:?@!$&'()*+,;=%",path)!=wstring::npos) return true;
        const auto end=std::min(s.size(),s.find(L'?',path));
        for(auto i=path;i<end;++i) {
            if(s[i]==L'/'&&i+1<end&&s[i+1]==L'.') {
                auto after=i+2;
                if(after<end&&s[after]==L'.') ++after;
                if(after==end||s[after]==L'/') return true;
            }
            if(s[i]!=L'%') continue;
            // Treat malformed escapes, lower-case hex and encoded dots as
            // ambiguous. Only already-uppercase escapes can be invariant.
            if(i+2>=end||s.compare(i,3,L"%2E")==0) return true;
            for(int j=0;j<2;++j) {
                const auto c=s[++i];
                if(!((c>=L'0'&&c<=L'9')||(c>=L'A'&&c<=L'F'))) return true;
            }
        }
        return false;
    }

    // One earlier redirect resolver converted existing %xx escapes to
    // uppercase. Recognize only that directed change, never an authority,
    // path, query value, plus/space or encoded dot-segment rewrite.
    static bool legacyRedirect(const wstring& previous,const Remote& remote) {
        auto& current=remote.url;
        if(!remote.redirected||current.size()!=previous.size()) return false;
        const auto path=current.find(L'/',current.find(L"://")+3);
        if(path==wstring::npos||current.compare(0,path,previous,0,path)) return false;
        for(auto i=path;i<current.size();++i) {
            if(current[i]!=previous[i]) return false;
            if(current[i]!=L'%') continue;
            for(int j=0;j<2;++j) {
                if(++i==current.size()) return false;
                auto c=current[i];
                if(c>=L'a'&&c<=L'f') c-=L'a'-L'A';
                if(!((c>=L'0'&&c<=L'9')||(c>=L'A'&&c<=L'F'))||c!=previous[i]) return false;
            }
        }
        return true;
    }

    bool marked=false;
public:
    wstring url;
    explicit CheckpointTarget(const string& sealed):url(unseal(sealed)) {
        if(url.compare(0,marker.size(),marker)==0) {
            marked=true;
            url.erase(0,marker.size());
        }
    }
    static string protect(const Remote& remote) {
        // Put the version *inside* the existing DPAPI blob. Older readers
        // comparing the decrypted value to a URL must refuse unsafe resume
        // and relink instead of trusting bytes from a different target.
        if(ambiguous(remote)) return seal(wstring(marker)+remote.url);
        return seal(remote.url);
    }
    bool accepts(const Remote& remote) const {
        if(marked) return remote.proxy.port&&url==remote.url;
        return url==remote.url||legacyRedirect(url,remote);
    }
    bool needsComparison(const Remote& remote) const {
        return url!=remote.url||(!marked&&ambiguous(remote));
    }
};
} // namespace dldm
