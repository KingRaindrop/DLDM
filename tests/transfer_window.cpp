#include "../src/core/recheck.hpp"
#include <cstdio>

// Make the rate change at admission itself, without timing a loopback
// request or depending on a particular Windows timer resolution.
namespace {
using namespace dldm;

void changedAtAdmission(i64 initial, i64 updated, int editAt) {
    i64 rate=initial;
    bool held=false;
    int calls=0;
    CheckPayload check{
        "unexpected mismatch",
        [&]{ return rate; },
        [&]{
            if(held) throw Error("Admission without releasing the previous slot");
            held=true;
            if(++calls==editAt) rate=updated;
        },
        [](const HttpError&){ return false; },
        [&]{
            if(!held) throw Error("Unbalanced release");
            held=false;
        }
    };
    if(editAt==2) {
        if(check.window(4*MiB)!=4*MiB||!held) throw Error("First window");
        check.received(4*MiB);
        check.release();
    }
    const auto bytes=check.window(4*MiB);
    if(bytes!=(updated?updated:4*MiB)||!held||calls!=editAt+1)
        throw Error("Stale limit after admission");
    check.release();
    if(held) throw Error("Leaked slot");
}
} // namespace

int main() {
    try {
        changedAtAdmission(0,KiB,2);
        changedAtAdmission(64*KiB,KiB,1);
        changedAtAdmission(KiB,0,1);
        std::puts("OK  verification request honors an immediate rate edit and balances admission");
    } catch(const std::exception& error) {
        std::fprintf(stderr,"%s\n",error.what());
        return 1;
    }
}
