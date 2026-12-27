// Force-include only when building a private copy of store.cpp for
// queue_fifth.py. Keep real WinSQLite reads, writes, locks and checkpoints.
#pragma once
#include <windows.h>
#include <cstdio>

static BOOL simulateQuota(LPCWSTR,PULARGE_INTEGER available,PULARGE_INTEGER,PULARGE_INTEGER) {
    wchar_t value[32]{};
    auto n=GetEnvironmentVariableW(L"DLDM_TEST_QUOTA_BYTES",value,32);
    if(!n||n>=32||!available) return FALSE;
    available->QuadPart=_wcstoui64(value,nullptr,10);
    std::fputs("quota-check\n",stderr);
    std::fflush(stderr);
    return TRUE;
}
#define GetDiskFreeSpaceExW simulateQuota
