#define WIN32_LEAN_AND_MEAN
/* Native HWND values are opaque handles, not aligned struct addresses. */
#define NO_STRICT
#define CINTERFACE
#define INITGUID
#include <windows.h>
#include <dxgi1_4.h>
#include <d3d12.h>
