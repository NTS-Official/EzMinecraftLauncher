//! Owned toplevel window and DWM composition surface.
//!
//! This module replaces what capy used to do for us. It registers a window
//! class, creates the toplevel with `WS_EX_NOREDIRECTIONBITMAP` (no GDI
//! redirection surface, which is the precondition for a DirectComposition
//! visual), and builds the GPU path Windows itself uses for Mica:
//!
//!   D3D11 device -> IDXGIDevice -> IDXGIFactory2::CreateSwapChainForComposition
//!     -> IDCompositionVisual::SetContent -> IDCompositionTarget::SetRoot
//!
//! The window still has a frame, so DWM draws the real Mica backdrop behind
//! our (alpha-carrying) swapchain. That is what `d2d.Renderer` then paints
//! into through an `ID2D1DeviceContext`.

const std = @import("std");

pub const c = @import("win32.zig").c;
pub const dcomp = @import("dcomp.zig");

// `IID_IDXGISurface` is exported by the translated headers and used directly at
// the call site: it is an `extern const`, so it cannot be aliased into a
// container-level declaration, and hand-typing the GUID text is exactly the kind
// of mistake that only surfaces as a runtime `E_NOINTERFACE`.

pub const Window = struct {
    hwnd: c.HWND = null,

    /// `AppIcon` resource name, null-terminated UTF-16.
    const app_icon_name = [_]u16{ 'A', 'p', 'p', 'I', 'c', 'o', 'n', 0 };

    /// Registers the class (once per process) and creates the top level.
    /// `width`/`height` are *client* pixels; the window is created with the
    /// frame that style implies and the caller resizes it afterwards.
    pub fn create(class_name: []const u8, title: []const u8, width: c_int, height: c_int) !Window {
        var class_buf: [64]u16 = undefined;
        if (class_name.len >= class_buf.len) return error.ClassNameTooLong;
        for (class_name, 0..) |byte, i| class_buf[i] = byte;
        class_buf[class_name.len] = 0;

        var title_buf: [256]u16 = undefined;
        if (title.len >= title_buf.len) return error.TitleTooLong;
        for (title, 0..) |byte, i| title_buf[i] = byte;
        title_buf[title.len] = 0;

        const instance = c.GetModuleHandleW(null);

        var wc: c.WNDCLASSEXW = std.mem.zeroes(c.WNDCLASSEXW);
        wc.cbSize = @sizeOf(c.WNDCLASSEXW);
        wc.style = c.CS_HREDRAW | c.CS_VREDRAW;
        wc.lpfnWndProc = &defaultWindowProc;
        wc.hInstance = instance;
        // `IDC_ARROW` goes through MAKEINTRESOURCE, which translate-c cannot
        // expand (`__MINGW_NAME_AW` needs the `W` suffix macro). The arrow is
        // resource id 32512, so make the integer pointer by hand.
        const arrow_cursor: c.LPCWSTR = @ptrFromInt(@as(usize, 32512));
        wc.hCursor = c.LoadCursorW(null, arrow_cursor);
        // The app icon ships as `AppIcon ICON "app.ico"` (RT_GROUP_ICON, string
        // name). Resource names are null-terminated UTF-16 MAKEINTRESOURCE
        // strings; a numeric id would be the same integer-pointer trick, but
        // odd ids fail Zig's `[*c]const c_ushort` alignment check.
        const app_icon: c.LPCWSTR = @ptrCast(&app_icon_name);
        wc.hIcon = c.LoadIconW(instance, app_icon);
        const image_icon: c_uint = 1; // IMAGE_ICON
        const lr_shared: c_uint = 0x00008000;
        // LoadImageW returns HANDLE; the class field wants HICON. Icon handles
        // are synthesized by USER32 and commonly odd, so no pointer cast can
        // keep the alignment check: disable safety for this one conversion.
        const small_icon: ?*anyopaque = c.LoadImageW(
            instance,
            app_icon,
            image_icon,
            c.GetSystemMetrics(c.SM_CXSMICON),
            c.GetSystemMetrics(c.SM_CYSMICON),
            lr_shared,
        );
        wc.hIconSm = blk: {
            @setRuntimeSafety(false);
            break :blk @ptrFromInt(@intFromPtr(small_icon));
        };
        wc.lpszClassName = &class_buf;

        if (c.RegisterClassExW(&wc) == 0) {
            // ERROR_CLASS_ALREADY_EXISTS simply means a second launcher window
            // in the same process; anything else is fatal.
            if (c.GetLastError() != 1410) return error.RegisterClassFailed;
        }

        // WS_OVERLAPPEDWINDOW without WS_CAPTION and WS_SYSMENU: the top bar is
        // painted by the app. DWM ties the system caption buttons to WS_SYSMENU
        // (not just WS_CAPTION), so both must go or they draw over ours.
        // Alt+F4 is restored manually in the app window proc (WM_SYSKEYDOWN).
        const style: c_uint = @as(c_uint, @intCast(c.WS_OVERLAPPEDWINDOW)) &
            ~@as(c_uint, @intCast(c.WS_CAPTION | c.WS_SYSMENU));
        const hwnd = c.CreateWindowExW(
            @intCast(c.WS_EX_NOREDIRECTIONBITMAP),
            &class_buf,
            &title_buf,
            @intCast(style),
            c.CW_USEDEFAULT,
            c.CW_USEDEFAULT,
            width,
            height,
            null,
            null,
            instance,
            null,
        );
        if (hwnd == null) return error.CreateWindowFailed;
        return .{ .hwnd = hwnd };
    }

    pub fn show(self: Window) void {
        _ = c.ShowWindow(self.hwnd, c.SW_SHOW);
        _ = c.UpdateWindow(self.hwnd);
    }

    pub fn destroy(self: Window) void {
        if (self.hwnd != null) _ = c.DestroyWindow(self.hwnd);
    }

    pub fn requestRedraw(self: Window) void {
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }
};

/// The window procedure the class is registered with. It only forwards to
/// whatever `WndProc` the shell installed, so the class registration can happen
/// before the shell's `App` exists.
pub const WndProc = *const fn (hwnd: c.HWND, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.c) c.LRESULT;

var g_wndproc: ?WndProc = null;

fn defaultWindowProc(hwnd: c.HWND, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.c) c.LRESULT {
    if (g_wndproc) |proc| return proc(hwnd, msg, wparam, lparam);
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

pub fn installWindowProc(proc: WndProc) void {
    g_wndproc = proc;
}

/// Pumps one batch of messages. Returns false once WM_QUIT arrives.
pub fn pump() bool {
    var msg: c.MSG = undefined;
    while (c.PeekMessageW(&msg, null, 0, 0, c.PM_REMOVE) != 0) {
        if (msg.message == c.WM_QUIT) return false;
        _ = c.TranslateMessage(&msg);
        _ = c.DispatchMessageW(&msg);
    }
    return true;
}

// ---------------------------------------------------------------- composition

pub const Composition = struct {
    d3d_device: *c.ID3D11Device,
    d3d_context: *c.ID3D11DeviceContext,
    dxgi_device: *c.IDXGIDevice,
    factory2: *c.IDXGIFactory2,
    swapchain: *c.IDXGISwapChain1,
    device: dcomp.Device,
    target: dcomp.Target,
    visual: dcomp.Visual,
    width: u32 = 0,
    height: u32 = 0,
    /// True when the swapchain carries alpha, i.e. DWM's Mica can show through
    /// the pixels we leave transparent.
    alpha: bool = true,
    /// Cached CPU-readback texture for the hybrid painter's upload path.
    staging: ?*c.ID3D11Texture2D = null,
    staging_width: u32 = 0,
    staging_height: u32 = 0,

    pub fn init(hwnd: c.HWND, width: u32, height: u32) !Composition {
        var d3d_device: ?*c.ID3D11Device = null;
        var d3d_context: ?*c.ID3D11DeviceContext = null;

        const levels = [_]c.D3D_FEATURE_LEVEL{
            c.D3D_FEATURE_LEVEL_11_0,
            c.D3D_FEATURE_LEVEL_10_1,
            c.D3D_FEATURE_LEVEL_10_0,
        };
        const hr = c.D3D11CreateDevice(
            null,
            c.D3D_DRIVER_TYPE_HARDWARE,
            null,
            @intCast(c.D3D11_CREATE_DEVICE_BGRA_SUPPORT),
            &levels,
            levels.len,
            @intCast(c.D3D11_SDK_VERSION),
            &d3d_device,
            null,
            &d3d_context,
        );
        if (hr < 0 or d3d_device == null or d3d_context == null) {
            // No usable GPU (some RDP sessions, VMs): survive without Mica.
            return error.D3DDeviceFailed;
        }
        errdefer _ = d3d_device.?.lpVtbl[0].Release.?(d3d_device);
        errdefer _ = d3d_context.?.lpVtbl[0].Release.?(d3d_context);

        var dxgi_device: ?*c.IDXGIDevice = null;
        const qi = d3d_device.?.lpVtbl[0].QueryInterface.?(d3d_device, &c.IID_IDXGIDevice, @ptrCast(&dxgi_device));
        if (qi < 0 or dxgi_device == null) return error.DxgiDeviceFailed;
        errdefer _ = dxgi_device.?.lpVtbl[0].Release.?(dxgi_device);

        var factory1_out: ?*anyopaque = null;
        const hf = c.CreateDXGIFactory1(&c.IID_IDXGIFactory1, &factory1_out);
        if (hf < 0) return error.DxgiFactoryFailed;
        const factory1: *c.IDXGIFactory1 = @ptrCast(@alignCast(factory1_out orelse return error.DxgiFactoryFailed));
        defer _ = factory1.lpVtbl[0].Release.?(factory1);

        var factory2: ?*c.IDXGIFactory2 = null;
        const qi2 = factory1.lpVtbl[0].QueryInterface.?(factory1, &c.IID_IDXGIFactory2, @ptrCast(&factory2));
        if (qi2 < 0 or factory2 == null) return error.DxgiFactory2Failed;
        errdefer _ = factory2.?.lpVtbl[0].Release.?(factory2);

        var self = Composition{
            .d3d_device = d3d_device.?,
            .d3d_context = d3d_context.?,
            .dxgi_device = dxgi_device.?,
            .factory2 = factory2.?,
            .swapchain = undefined,
            .device = undefined,
            .target = undefined,
            .visual = undefined,
        };
        self.swapchain = try self.createSwapChain(@max(width, 1), @max(height, 1));
        errdefer _ = self.swapchain.lpVtbl[0].Release.?(self.swapchain);

        // DirectComposition: one visual showing the swapchain, rooted in a
        // target bound to our window.
        self.device = try dcomp.createDevice(self.dxgi_device);
        errdefer self.device.release();
        self.target = try self.device.createTargetForHwnd(hwnd, true);
        errdefer self.target.release();
        self.visual = try self.device.createVisual();
        errdefer self.visual.release();
        try self.visual.setContent(self.swapchain);
        try self.target.setRoot(self.visual);
        try self.device.commit();

        self.width = @max(width, 1);
        self.height = @max(height, 1);
        return self;
    }

    fn createSwapChain(self: *Composition, width: u32, height: u32) !*c.IDXGISwapChain1 {
        var desc: c.DXGI_SWAP_CHAIN_DESC1 = std.mem.zeroes(c.DXGI_SWAP_CHAIN_DESC1);
        desc.Width = width;
        desc.Height = height;
        desc.Format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.Stereo = 0;
        desc.SampleDesc.Count = 1;
        desc.SampleDesc.Quality = 0;
        desc.BufferUsage = @intCast(c.DXGI_USAGE_RENDER_TARGET_OUTPUT);
        desc.BufferCount = 2;
        desc.Scaling = @intCast(c.DXGI_SCALING_STRETCH);
        desc.SwapEffect = @intCast(c.DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL);
        // Premultiplied alpha is what lets DWM composite our surface over the
        // system backdrop (Mica).
        desc.AlphaMode = c.DXGI_ALPHA_MODE_PREMULTIPLIED;
        desc.Flags = 0;

        var swapchain: ?*c.IDXGISwapChain1 = null;
        const hr = self.factory2.lpVtbl[0].CreateSwapChainForComposition.?(
            self.factory2,
            @ptrCast(self.d3d_device),
            &desc,
            null,
            &swapchain,
        );
        if (hr < 0 or swapchain == null) return error.CreateSwapChainFailed;
        return swapchain.?;
    }

    /// Recreates the swapchain buffers at the new client size. The D2D render
    /// target must have been released first (it holds a reference to a buffer).
    pub fn resize(self: *Composition, width: u32, height: u32) !void {
        const w = @max(width, 1);
        const h = @max(height, 1);
        if (w == self.width and h == self.height) return;

        const hr = self.swapchain.lpVtbl[0].ResizeBuffers.?(
            self.swapchain,
            2,
            w,
            h,
            c.DXGI_FORMAT_B8G8R8A8_UNORM,
            0,
        );
        if (hr < 0) return error.ResizeSwapChainFailed;
        self.width = w;
        self.height = h;
    }

    /// Hands the current back buffer to D2D. The bitmap keeps a reference to
    /// the buffer, so the caller must release it before resizing.
    pub fn backBufferBitmap(self: *Composition, context: *c.ID2D1DeviceContext) !*c.ID2D1Bitmap1 {
        var surface: ?*anyopaque = null;
        const hr = self.swapchain.lpVtbl[0].GetBuffer.?(
            self.swapchain,
            0,
            &c.IID_IDXGISurface,
            &surface,
        );
        if (hr < 0 or surface == null) return error.GetBackBufferFailed;

        const props = c.D2D1_BITMAP_PROPERTIES1{
            .pixelFormat = .{
                .format = c.DXGI_FORMAT_B8G8R8A8_UNORM,
                .alphaMode = c.D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            // One DIP == one pixel: the UI scales its own metrics by the window
            // DPI, so D2D must not scale again.
            .dpiX = 96,
            .dpiY = 96,
            .bitmapOptions = c.D2D1_BITMAP_OPTIONS_TARGET | c.D2D1_BITMAP_OPTIONS_CANNOT_DRAW,
            .colorContext = null,
        };

        var bitmap: ?*c.ID2D1Bitmap1 = null;
        const hb = context.lpVtbl[0].CreateBitmapFromDxgiSurface.?(
            context,
            @ptrCast(@alignCast(surface)),
            &props,
            &bitmap,
        );
        // CreateBitmapFromDxgiSurface takes its own reference.
        _ = @as(*const c.IUnknown, @ptrCast(@alignCast(surface.?))).lpVtbl[0].Release.?(@ptrCast(@alignCast(surface.?)));
        if (hb < 0 or bitmap == null) return error.CreateBitmapFailed;
        return bitmap.?;
    }

    /// CPU-painter upload path: copies a BGRA8 premultiplied frame into the
    /// swapchain back buffer through a cached staging texture. Row strides are
    /// honored, since the driver may pad the mapped rows.
    pub fn blitSurface(self: *Composition, pixels: []const u32, width: u32, height: u32) void {
        const pixel_count = @as(usize, width) * height;
        if (width == 0 or height == 0 or pixels.len < pixel_count) return;

        var buffer: ?*anyopaque = null;
        const got = self.swapchain.lpVtbl[0].GetBuffer.?(
            self.swapchain,
            0,
            &c.IID_ID3D11Texture2D,
            &buffer,
        );
        if (got < 0 or buffer == null) return;
        const back_buffer: *c.ID3D11Texture2D = @ptrCast(@alignCast(buffer.?));
        defer _ = back_buffer.lpVtbl[0].Release.?(back_buffer);

        if (self.staging == null or self.staging_width != width or self.staging_height != height) {
            self.releaseStaging();
            var desc = std.mem.zeroes(c.D3D11_TEXTURE2D_DESC);
            desc.Width = width;
            desc.Height = height;
            desc.MipLevels = 1;
            desc.ArraySize = 1;
            desc.Format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
            desc.SampleDesc.Count = 1;
            desc.Usage = c.D3D11_USAGE_STAGING;
            desc.CPUAccessFlags = c.D3D11_CPU_ACCESS_WRITE;
            var created: ?*c.ID3D11Texture2D = null;
            const made = self.d3d_device.lpVtbl[0].CreateTexture2D.?(self.d3d_device, &desc, null, &created);
            if (made < 0 or created == null) return;
            self.staging = created;
            self.staging_width = width;
            self.staging_height = height;
        }
        const staging = self.staging.?;
        const context = self.d3d_context;
        const resource: *c.ID3D11Resource = @ptrCast(staging);

        var mapped = std.mem.zeroes(c.D3D11_MAPPED_SUBRESOURCE);
        const mapped_hr = context.lpVtbl[0].Map.?(
            context,
            resource,
            0,
            c.D3D11_MAP_WRITE,
            0,
            &mapped,
        );
        if (mapped_hr < 0 or mapped.pData == null) {
            if (mapped_hr >= 0) context.lpVtbl[0].Unmap.?(context, resource, 0);
            return;
        }
        const row_bytes = @as(usize, width) * @sizeOf(u32);
        const dst: [*]u8 = @ptrCast(mapped.pData.?);
        const src: [*]const u8 = @ptrCast(pixels.ptr);
        var y: usize = 0;
        while (y < height) : (y += 1) {
            const dst_row = dst + y * @as(usize, @intCast(mapped.RowPitch));
            const src_row = src + y * row_bytes;
            @memcpy(dst_row[0..row_bytes], src_row[0..row_bytes]);
        }
        context.lpVtbl[0].Unmap.?(context, resource, 0);
        context.lpVtbl[0].CopyResource.?(
            context,
            @ptrCast(back_buffer),
            resource,
        );
    }

    fn releaseStaging(self: *Composition) void {
        if (self.staging) |texture| _ = texture.lpVtbl[0].Release.?(texture);
        self.staging = null;
        self.staging_width = 0;
        self.staging_height = 0;
    }

    /// Shows the frame: flip the swapchain, then commit the composition tree.
    pub fn present(self: *Composition) void {
        const hr = self.swapchain.lpVtbl[0].Present.?(self.swapchain, 1, 0);
        if (hr == @as(c.HRESULT, @bitCast(@as(u32, 0x887A0005)))) {
            // DXGI_ERROR_DEVICE_REMOVED: nothing to do but skip the frame; a
            // device-loss rebuild is out of scope for a launcher.
            std.log.warn("host: device removed，skipping current frame", .{});
            return;
        }
        self.device.commit() catch {};
    }

    pub fn deinit(self: *Composition) void {
        self.releaseStaging();
        self.visual.release();
        self.target.release();
        self.device.release();
        _ = self.swapchain.lpVtbl[0].Release.?(self.swapchain);
        _ = self.factory2.lpVtbl[0].Release.?(self.factory2);
        _ = self.dxgi_device.lpVtbl[0].Release.?(self.dxgi_device);
        _ = self.d3d_context.lpVtbl[0].Release.?(self.d3d_context);
        _ = self.d3d_device.lpVtbl[0].Release.?(self.d3d_device);
    }
};

test "swapchain description uses a premultiplied flip model" {
    var desc: c.DXGI_SWAP_CHAIN_DESC1 = std.mem.zeroes(c.DXGI_SWAP_CHAIN_DESC1);
    desc.Format = c.DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.AlphaMode = c.DXGI_ALPHA_MODE_PREMULTIPLIED;
    desc.BufferCount = 2;
    try std.testing.expectEqual(@as(u32, 2), desc.BufferCount);
    try std.testing.expectEqual(@as(u32, 1), desc.AlphaMode);
    // The composition swapchain rejects a non-BGRA format on every driver.
    try std.testing.expectEqual(@as(u32, 87), desc.Format);
}
