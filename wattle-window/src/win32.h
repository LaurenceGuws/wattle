#define WIN32_LEAN_AND_MEAN
#define UNICODE
/* Win32 handles are opaque values, including pseudo-handles. */
#define NO_STRICT
#include <windows.h>
#include <imm.h>
#include <dwmapi.h>

/* Resolve the SDK's A/W resource macro in C before translation. */
static const LPCWSTR wattle_arrow_cursor = IDC_ARROW;
