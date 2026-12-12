/* Native host test loop: DXMT's winemetal/airconv thunk sources include this
 * header; WINE_UNIX_CALL goes to the vfm-gpu client instead of Wine.
 * SPDX-License-Identifier: MIT */
#ifndef VFMG_NATIVE_WINEUNIXLIB_H
#define VFMG_NATIVE_WINEUNIXLIB_H
#include <stdint.h>
typedef int32_t NTSTATUS;
#define STATUS_SUCCESS 0
int32_t vfmg_unix_call(unsigned code, void *params);
#define WINE_UNIX_CALL(code, args) vfmg_unix_call((code), (args))
#endif
