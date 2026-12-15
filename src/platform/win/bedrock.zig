//! Installed Minecraft for Windows packages for the current user. No Java
//! runtime, launcher credentials, game directory or package modifications.
const std = @import("std");
const c = @import("win32.zig").c;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Channel = enum { release, preview };
const max_app_id = 128;

pub const Installation = struct {
    /// Windows package version, not the version string shown in the game.
    version: [4]u16,
    app_id: [max_app_id:0]u16 = @splat(0),
};

pub const Error = error{
    PackageLookupFailed,
    AmbiguousRegistration,
    InvalidRegistration,
    ApplicationLookupFailed,
    NotInstalled,
    ActivationUnavailable,
    ActivationFailed,
};

fn family(channel: Channel) [:0]const u16 {
    return switch (channel) {
        .release => wide("Microsoft.MinecraftUWP_8wekyb3d8bbwe"),
        .preview => wide("Microsoft.MinecraftWindowsBeta_8wekyb3d8bbwe"),
    };
}

// Both APIs return pointers into caller-owned UTF-16 storage. With a single
// result, the string must start at the beginning of the string area.
fn registeredString(ptr: [*c]const u16, storage: []const u16, written: usize) Error![:0]const u16 {
    if (ptr != storage.ptr or written > storage.len) return error.InvalidRegistration;
    const end = std.mem.findScalar(u16, storage[0..written], 0) orelse return error.InvalidRegistration;
    if (end == 0) return error.InvalidRegistration;
    return storage[0..end :0];
}

fn packageVersion(full_name: [:0]const u16) Error![4]u16 {
    // Basic identity omits the publisher display name; all fields fit in the
    // package full name plus the fixed PACKAGE_ID header and terminators.
    var buffer: [1024]u8 align(@alignOf(c.PACKAGE_ID)) = undefined;
    var len: u32 = buffer.len;
    if (c.PackageIdFromFullName(full_name.ptr, c.PACKAGE_INFORMATION_BASIC, &len, &buffer) != c.ERROR_SUCCESS or
        len < @sizeOf(c.PACKAGE_ID) or len > buffer.len) return error.InvalidRegistration;
    const id: *const c.PACKAGE_ID = @ptrCast(&buffer);
    const v = id.version.unnamed_0.unnamed_0;
    return .{ v.Major, v.Minor, v.Build, v.Revision };
}

fn validateApplicationId(channel: Channel, id: [:0]const u16) Error!void {
    var package: [max_app_id]u16 = undefined;
    var application: [max_app_id]u16 = undefined;
    var package_len: u32 = package.len;
    var app_len: u32 = application.len;
    const rc = c.ParseApplicationUserModelId(id.ptr, &package_len, &package, &app_len, &application);
    if (rc != c.ERROR_SUCCESS or app_len <= 1 or app_len > application.len) return error.InvalidRegistration;
    const expected = family(channel);
    if (package_len != expected.len + 1 or !std.mem.eql(u16, package[0..expected.len], expected)) return error.InvalidRegistration;
}

/// Returns an owned value or null when the selected channel isn't installed.
/// Refuse ambiguous registrations rather than activating an arbitrary entry.
pub fn find(channel: Channel) Error!?Installation {
    const expected = family(channel);
    var name: c.PWSTR = null;
    var count: u32 = 1;
    var names: [256]u16 = undefined;
    var chars: u32 = names.len;
    const status = c.FindPackagesByPackageFamily(expected.ptr, c.PACKAGE_FILTER_HEAD, &count, &name, &chars, &names, null);
    if (status == c.ERROR_INSUFFICIENT_BUFFER) return error.AmbiguousRegistration;
    if (status != c.ERROR_SUCCESS) return error.PackageLookupFailed;
    if (count == 0) return null;
    if (count != 1) return error.AmbiguousRegistration;
    const full_name = try registeredString(name, &names, chars);
    var result = Installation{ .version = try packageVersion(full_name) };

    var info: c.PACKAGE_INFO_REFERENCE = undefined;
    if (c.OpenPackageInfoByFullName(full_name.ptr, 0, &info) != c.ERROR_SUCCESS) return error.PackageLookupFailed;
    defer if (c.ClosePackageInfo(info) != c.ERROR_SUCCESS) std.log.warn("ClosePackageInfo failed for {s}", .{@tagName(channel)});

    // The packaged GDK launch helper and the older UWP game use different
    // application IDs. Use the registration, never a guessed !App or exe path.
    const IdBuffer = extern struct { first: c.PWSTR, text: [max_app_id + 1]u16 };
    var ids: IdBuffer = undefined;
    var bytes: u32 = @sizeOf(IdBuffer);
    count = 0;
    const rc = c.GetPackageApplicationIds(info, &bytes, @ptrCast(&ids), &count);
    if (rc == c.ERROR_INSUFFICIENT_BUFFER or count > 1) return error.AmbiguousRegistration;
    if (rc != c.ERROR_SUCCESS or count == 0) return error.ApplicationLookupFailed;
    const offset = @offsetOf(IdBuffer, "text");
    if (bytes < offset or bytes > @sizeOf(IdBuffer) or bytes % 2 != 0) return error.InvalidRegistration;
    const id = try registeredString(ids.first, &ids.text, @min(ids.text.len, (bytes - offset) / 2));
    try validateApplicationId(channel, id);
    @memcpy(result.app_id[0..id.len], id);
    return result;
}

/// Activates only the selected registered game. Windows can reuse an existing
/// instance or return a helper PID; this is not a child process we own.
pub fn launch(channel: Channel) Error!u32 {
    const game = try find(channel) orelse return error.NotInstalled;
    const init = c.CoInitializeEx(null, c.COINIT_APARTMENTTHREADED);
    if (init < 0 and init != c.RPC_E_CHANGED_MODE) return error.ActivationUnavailable;
    defer if (init >= 0) c.CoUninitialize();

    var manager: ?*c.IApplicationActivationManager = null;
    const created = c.CoCreateInstance(&c.CLSID_ApplicationActivationManager, null, c.CLSCTX_LOCAL_SERVER, &c.IID_IApplicationActivationManager, @ptrCast(&manager));
    if (created < 0) return error.ActivationUnavailable;
    const activation = manager orelse return error.ActivationUnavailable;
    defer _ = activation.lpVtbl[0].Release.?(activation);
    var pid: c.DWORD = 0;
    const hr = activation.lpVtbl[0].ActivateApplication.?(activation, &game.app_id, null, c.AO_NONE, &pid);
    if (hr < 0) return error.ActivationFailed;
    return pid;
}

test "the Windows registration string must be within the reported buffer" {
    const name = wide("Game");
    try std.testing.expectError(error.InvalidRegistration, registeredString(name.ptr, name, name.len));
    try std.testing.expectError(error.InvalidRegistration, registeredString(name.ptr, name, name.len + 1));
    try std.testing.expectError(error.InvalidRegistration, registeredString(null, name, 0));
}

test "package version preserves the Windows build and revision" {
    const version = try packageVersion(wide("Microsoft.MinecraftUWP_1.26.7003.4_x64__8wekyb3d8bbwe"));
    try std.testing.expectEqual([4]u16{ 1, 26, 7003, 4 }, version);
    try std.testing.expectError(error.InvalidRegistration, packageVersion(wide("not-a-package")));
}

test "registered IDs accept GDK and UWP entry points but cannot switch channels" {
    try validateApplicationId(.release, wide("Microsoft.MinecraftUWP_8wekyb3d8bbwe!Game"));
    try validateApplicationId(.release, wide("Microsoft.MinecraftUWP_8wekyb3d8bbwe!App"));
    try validateApplicationId(.preview, wide("Microsoft.MinecraftWindowsBeta_8wekyb3d8bbwe!Game"));
    try std.testing.expectError(error.InvalidRegistration, validateApplicationId(.preview, wide("Microsoft.MinecraftUWP_8wekyb3d8bbwe!Game")));
    try std.testing.expectError(error.InvalidRegistration, validateApplicationId(.release, wide("Microsoft.4297127D64EC6_8wekyb3d8bbwe!Minecraft")));
}

test "discovery only returns registered applications in the requested family and never launches them" {
    for (std.enums.values(Channel)) |channel| {
        const installed = try find(channel) orelse continue;
        const expected = family(channel);
        const id = std.mem.sliceTo(&installed.app_id, 0);
        try std.testing.expect(std.mem.startsWith(u16, id, expected));
        try std.testing.expectEqual(@as(u16, '!'), id[expected.len]);
    }
}
