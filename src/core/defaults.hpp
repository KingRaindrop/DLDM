#pragma once
#include "core.hpp"

namespace dldm {
Socks5Proxy applyDefaults(DB&,Input&);
Socks5Proxy parseSavedProxy(DB&,const string&);
}
