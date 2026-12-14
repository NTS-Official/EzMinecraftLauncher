//! The single Win32/DirectX translation unit for the whole application.
//!
//! Zig 0.17 removed `@cImport`, so `build.zig` runs the built-in
//! `addTranslateC` step over `win32.h` and exposes the generated Zig source as
//! the `win32_c` module. Every module that needs `HWND`, `D3D11_*` or `IDXGI*`
//! imports *this* file instead of translating headers itself: two separate
//! translations produce structurally identical but nominally distinct Zig
//! types, which makes an `HWND` from one module impossible to pass to another.
//!
//! DirectComposition is declared by hand in `dcomp.zig`; mingw's `dcomp.h` does
//! not survive translation.

pub const c = @import("win32_c");
