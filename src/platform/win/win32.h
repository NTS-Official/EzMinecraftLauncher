// Single translation unit for the Win32/DirectX headers the launcher needs.
//
// build.zig runs Zig's built-in `addTranslateC` on this file and exposes the
// result as the `win32_c` module, so the rest of the tree never uses
// `@cImport` (removed in Zig 0.17) and every module shares one nominal set of
// `HWND`/`ID3D11*` types.
//
// DirectComposition is deliberately absent: mingw's dcomp.h does not translate
// (IDCompositionSurface has no struct tag), so dcomp is declared by hand and
// loaded through LoadLibraryW("dcomp.dll").

#ifndef EML_WIN32_H
#define EML_WIN32_H

#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
// For PlaySoundW ABI and flags only; sound.zig loads WinMM on demand.
#include <mmsystem.h>
#include <dwrite_3.h>
#include <d3d11.h>
#include <dxgi1_2.h>
// Packaged app discovery and IApplicationActivationManager.
#include <shellapi.h>
#include <appmodel.h>
#include <shobjidl.h>

#endif // EML_WIN32_H
