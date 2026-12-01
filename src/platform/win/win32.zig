//! The single Win32/DirectX translation unit for the whole application.
//!
//! Every module that needs `HWND`, `D2D1_*`, `IDXGI*` or DirectComposition
//! imports *this* file instead of running its own `@cImport`. Two separate
//! cimports produce structurally identical but nominally distinct Zig types,
//! which makes a `HWND` from one module impossible to pass to another
//! (`error: expected type '[*c]cimport.struct_HWND__', found ...`).

pub const c = @cImport({
    @cInclude("windows.h");
    @cInclude("d2d1.h");
    @cInclude("d2d1_1.h");
    @cInclude("dwrite.h");
    @cInclude("d3d11.h");
    @cInclude("dxgi1_2.h");
    // NOTE: mingw's dcomp.h does not translate (IDCompositionSurface lacks a
    // struct tag). DirectComposition is declared by hand in dcomp.zig instead.
});
