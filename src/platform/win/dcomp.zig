//! DirectComposition bindings, declared by hand.
//!
//! mingw's `dcomp.h` cannot be translated (`error: must use 'struct' tag to
//! refer to type 'IDCompositionSurface'` on every method), and the mingw
//! distribution ships `dcomp.def` but no import library at all, so both the
//! interfaces and the entry point are ours: the vtables below mirror the order
//! the SDK header declares, and `dcomp.dll` is loaded at runtime.
//!
//! Only the prefix of each vtable that the launcher actually uses is
//! declared. `lpVtbl`-style dispatch only needs the right *offsets*, so a
//! shorter struct still calls the correct method as long as the order matches.

const std = @import("std");

const c = @import("win32.zig").c;

const GUID = c.GUID;

pub const IID_IDCompositionDevice = GUID{
    .Data1 = 0xC37EA93A,
    .Data2 = 0xE7AA,
    .Data3 = 0x450D,
    .Data4 = .{ 0xB1, 0x6F, 0x97, 0x46, 0xCB, 0x04, 0x07, 0xF3 },
};

pub const IID_IDCompositionTarget = GUID{
    .Data1 = 0xeacdd04c,
    .Data2 = 0x117e,
    .Data3 = 0x4e17,
    .Data4 = .{ 0x88, 0xf4, 0xd1, 0xb1, 0x2b, 0x0e, 0x3d, 0x89 },
};

pub const IID_IDCompositionVisual = GUID{
    .Data1 = 0x4d93059d,
    .Data2 = 0x097b,
    .Data3 = 0x4651,
    .Data4 = .{ 0x9a, 0x60, 0xf0, 0xf2, 0x51, 0x16, 0xe2, 0xf3 },
};

const ReleaseFn = *const fn (this: *anyopaque) callconv(.c) c.ULONG;
const CommitFn = *const fn (this: *anyopaque) callconv(.c) c.HRESULT;
const CreateTargetForHwndFn = *const fn (
    this: *anyopaque,
    hwnd: c.HWND,
    topmost: c.WINBOOL,
    target: *?*anyopaque,
) callconv(.c) c.HRESULT;
const CreateVisualFn = *const fn (this: *anyopaque, visual: *?*anyopaque) callconv(.c) c.HRESULT;
const SetRootFn = *const fn (this: *anyopaque, visual: ?*anyopaque) callconv(.c) c.HRESULT;
const SetContentFn = *const fn (this: *anyopaque, content: ?*anyopaque) callconv(.c) c.HRESULT;

/// `IDCompositionDevice`: IUnknown, then Commit / WaitForCommitCompletion /
/// GetFrameStatistics / CreateTargetForHwnd / CreateVisual / ...
const DeviceVtbl = extern struct {
    QueryInterface: ?*const anyopaque = null,
    AddRef: ?*const anyopaque = null,
    Release: ?ReleaseFn = null,
    Commit: ?CommitFn = null,
    WaitForCommitCompletion: ?*const anyopaque = null,
    GetFrameStatistics: ?*const anyopaque = null,
    CreateTargetForHwnd: ?CreateTargetForHwndFn = null,
    CreateVisual: ?CreateVisualFn = null,
};

/// `IDCompositionTarget`: IUnknown + SetRoot.
const TargetVtbl = extern struct {
    QueryInterface: ?*const anyopaque = null,
    AddRef: ?*const anyopaque = null,
    Release: ?ReleaseFn = null,
    SetRoot: ?SetRootFn = null,
};

/// `IDCompositionVisual`, ordered exactly as the SDK declares it: IUnknown, the
/// two SetOffsetX overloads, the two SetOffsetY overloads, the two SetTransform
/// overloads, SetTransformParent, SetEffect, SetBitmapInterpolationMode,
/// SetBorderMode, the two SetClip overloads, then SetContent.
const VisualVtbl = extern struct {
    QueryInterface: ?*const anyopaque = null,
    AddRef: ?*const anyopaque = null,
    Release: ?ReleaseFn = null,
    SetOffsetXFloat: ?*const anyopaque = null,
    SetOffsetXAnimation: ?*const anyopaque = null,
    SetOffsetYFloat: ?*const anyopaque = null,
    SetOffsetYAnimation: ?*const anyopaque = null,
    SetTransformMatrix: ?*const anyopaque = null,
    SetTransformObject: ?*const anyopaque = null,
    SetTransformParent: ?*const anyopaque = null,
    SetEffect: ?*const anyopaque = null,
    SetBitmapInterpolationMode: ?*const anyopaque = null,
    SetBorderMode: ?*const anyopaque = null,
    SetClipRect: ?*const anyopaque = null,
    SetClipObject: ?*const anyopaque = null,
    SetContent: ?SetContentFn = null,
};

/// First word of every COM object is its vtable pointer.
fn vtableOf(ptr: *anyopaque) *const anyopaque {
    const slot: *const *const anyopaque = @ptrCast(@alignCast(ptr));
    return slot.*;
}

pub const Device = struct {
    ptr: *anyopaque,

    pub fn release(self: Device) void {
        _ = vtable(self.ptr).Release.?(@ptrCast(self.ptr));
    }

    pub fn commit(self: Device) !void {
        const hr = vtable(self.ptr).Commit.?(@ptrCast(self.ptr));
        if (hr < 0) return error.CompositionCommitFailed;
    }

    /// Binds the visual tree to `hwnd`. `topmost` = true makes the composition
    /// target render above the window's own content, which is what a
    /// `WS_EX_NOREDIRECTIONBITMAP` window needs.
    pub fn createTargetForHwnd(self: Device, hwnd: c.HWND, topmost: bool) !Target {
        var out: ?*anyopaque = null;
        const hr = vtable(self.ptr).CreateTargetForHwnd.?(
            @ptrCast(self.ptr),
            hwnd,
            if (topmost) 1 else 0,
            &out,
        );
        if (hr < 0 or out == null) return error.CreateCompositionTargetFailed;
        return .{ .ptr = out.? };
    }

    pub fn createVisual(self: Device) !Visual {
        var out: ?*anyopaque = null;
        const hr = vtable(self.ptr).CreateVisual.?(@ptrCast(self.ptr), &out);
        if (hr < 0 or out == null) return error.CreateCompositionVisualFailed;
        return .{ .ptr = out.? };
    }

    fn vtable(self: *anyopaque) *const DeviceVtbl {
        return @ptrCast(@alignCast(vtableOf(self)));
    }
};

pub const Target = struct {
    ptr: *anyopaque,

    pub fn release(self: Target) void {
        _ = vtable(self.ptr).Release.?(@ptrCast(self.ptr));
    }

    pub fn setRoot(self: Target, visual: Visual) !void {
        const hr = vtable(self.ptr).SetRoot.?(@ptrCast(self.ptr), @ptrCast(visual.ptr));
        if (hr < 0) return error.CompositionSetRootFailed;
    }

    fn vtable(self: *anyopaque) *const TargetVtbl {
        return @ptrCast(@alignCast(vtableOf(self)));
    }
};

pub const Visual = struct {
    ptr: *anyopaque,

    pub fn release(self: Visual) void {
        _ = vtable(self.ptr).Release.?(@ptrCast(self.ptr));
    }

    /// `content` is the composition swapchain (an `IUnknown`).
    pub fn setContent(self: Visual, content: anytype) !void {
        const hr = vtable(self.ptr).SetContent.?(@ptrCast(self.ptr), @ptrCast(content));
        if (hr < 0) return error.CompositionSetContentFailed;
    }

    fn vtable(self: *anyopaque) *const VisualVtbl {
        return @ptrCast(@alignCast(vtableOf(self)));
    }
};

const CreateDeviceFn = *const fn (
    dxgi_device: *c.IDXGIDevice,
    iid: *const GUID,
    out: *?*anyopaque,
) callconv(.c) c.HRESULT;

var load_attempted: bool = false;
var create_device_fn: ?CreateDeviceFn = null;

fn load() ?CreateDeviceFn {
    if (load_attempted) return create_device_fn;
    load_attempted = true;

    const dll = c.LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("dcomp.dll"));
    if (dll == null) {
        std.log.warn("dcomp: failed to load dcomp.dll", .{});
        return null;
    }
    const proc = c.GetProcAddress(dll, "DCompositionCreateDevice");
    if (proc == null) {
        std.log.warn("dcomp: dcomp.dll has no DCompositionCreateDevice", .{});
        return null;
    }
    create_device_fn = @ptrCast(proc);
    return create_device_fn;
}

/// `DCompositionCreateDevice` backed by the given DXGI device.
pub fn createDevice(dxgi_device: *c.IDXGIDevice) !Device {
    const func = load() orelse return error.DcompUnavailable;

    var out: ?*anyopaque = null;
    const hr = func(dxgi_device, &IID_IDCompositionDevice, &out);
    if (hr < 0 or out == null) return error.CreateCompositionDeviceFailed;
    return .{ .ptr = out.? };
}

test "hand-declared composition IIDs match the SDK header values" {
    try std.testing.expectEqual(@as(u32, 0xC37EA93A), IID_IDCompositionDevice.Data1);
    try std.testing.expectEqual(@as(u16, 0xE7AA), IID_IDCompositionDevice.Data2);
    try std.testing.expectEqual(@as(u16, 0x450D), IID_IDCompositionDevice.Data3);
    try std.testing.expectEqual(@as(u8, 0xF3), IID_IDCompositionDevice.Data4[7]);

    try std.testing.expectEqual(@as(u32, 0xeacdd04c), IID_IDCompositionTarget.Data1);
    try std.testing.expectEqual(@as(u32, 0x4d93059d), IID_IDCompositionVisual.Data1);
}

test "composition vtables keep the SDK method order" {
    // SetContent must land on slot 15 (IUnknown's three plus the twelve visual
    // properties before it); a missing overload would shift it and silently
    // dispatch to the wrong method on a real device.
    const slot = @sizeOf(?*const anyopaque);
    try std.testing.expectEqual(@as(usize, 15), @offsetOf(VisualVtbl, "SetContent") / slot);
    try std.testing.expectEqual(@as(usize, 6), @offsetOf(DeviceVtbl, "CreateTargetForHwnd") / slot);
    try std.testing.expectEqual(@as(usize, 3), @offsetOf(TargetVtbl, "SetRoot") / slot);
}
