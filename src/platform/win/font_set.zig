//! DirectWrite fonts loaded from a fixed list of Windows font files.

const std = @import("std");
const c = @import("win32.zig").c;
const types = @import("paint_types.zig");

const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Name = [*:0]const u16;
const FamilyNames = std.enums.EnumArray(types.Family, ?Name);

const ui_text = wide("Segoe UI Variable Text");
const ui_small = wide("Segoe UI Variable Small");
const ui_display = wide("Segoe UI Variable Display");
const segoe = wide("Segoe UI");
const yahei_ui = wide("Microsoft YaHei UI");
const yahei = wide("Microsoft YaHei");
const cascadia = wide("Cascadia Mono");
const consolas = wide("Consolas");
const fluent = wide("Segoe Fluent Icons");
const mdl2 = wide("Segoe MDL2 Assets");

const icon_names = [_]Name{ fluent, mdl2 };
const preferred_names = std.enums.EnumArray(types.Family, []const Name).init(.{
    .ui = &.{ ui_text, segoe, ui_display },
    .small = &.{ ui_small, ui_text, segoe },
    .display = &.{ ui_display, segoe, ui_text },
    .mono = &.{ cascadia, consolas },
    .icon = &icon_names,
});
const text_fallback_names = [_]Name{ yahei_ui, yahei, ui_text, ui_display, segoe, cascadia, consolas };

const font_files = files: {
    @setEvalBranchQuota(5000);
    break :files [_]Name{
        wide("SegUIVar.ttf"), wide("segoeui.ttf"),  wide("segoeuib.ttf"),
        wide("msyh.ttc"),     wide("msyhbd.ttc"),   wide("CascadiaMono.ttf"),
        wide("consola.ttf"),  wide("consolab.ttf"), wide("SegoeIcons.ttf"),
        wide("segmdl2.ttf"),
    };
};

// Local GUIDs avoid a dependency on a separate GUID import library.
const iid_factory5 = c.GUID{
    .Data1 = 0x958db99a,
    .Data2 = 0xbe2a,
    .Data3 = 0x4f09,
    .Data4 = .{ 0xaf, 0x7d, 0x65, 0x18, 0x98, 0x03, 0xd1, 0xd3 },
};
const iid_format1 = c.GUID{
    .Data1 = 0x5f174b49,
    .Data2 = 0x0d8b,
    .Data3 = 0x4cfb,
    .Data4 = .{ 0x8b, 0xca, 0xf1, 0xcc, 0xe9, 0xd0, 0x6c, 0x67 },
};
const iid_layout2 = c.GUID{
    .Data1 = 0x1093c18f,
    .Data2 = 0x8d5e,
    .Data3 = 0x43f0,
    .Data4 = .{ 0xb0, 0x64, 0x09, 0x17, 0x31, 0x1b, 0x52, 0x5e },
};

/// Owns the DirectWrite references for one rendering thread.
pub const Fonts = struct {
    factory: *c.IDWriteFactory5,
    collection: *c.IDWriteFontCollection1,
    names: FamilyNames,
    fixed_fallback: *c.IDWriteFontFallback,
    fallback_with_system: ?*c.IDWriteFontFallback = null,
};

/// Builds a local collection without asking DirectWrite for a system collection.
/// Windows must implement IDWriteFactory5. Missing optional font files are allowed.
pub fn init() !Fonts {
    var out: ?*c.IDWriteFactory5 = null;
    const hr = c.DWriteCreateFactory(c.DWRITE_FACTORY_TYPE_ISOLATED, &iid_factory5, @ptrCast(&out));
    if (hr == c.E_NOINTERFACE) return error.DirectWriteFactory5Unavailable;
    const factory = try comResult(out, hr, error.CreateDirectWriteFactory);
    errdefer release(factory);

    const collection = try createCollection(factory);
    errdefer release(collection);

    var names: FamilyNames = .initFill(null);
    inline for (std.enums.values(types.Family)) |family| {
        for (preferred_names.get(family)) |name| {
            if (!try hasFamily(collection, name)) continue;
            names.set(family, name);
            break;
        }
    }
    if (names.get(.ui) == null) return error.NoLocalUiFont;

    const builder = try createFallbackBuilder(factory);
    defer release(builder);
    if (names.get(.icon)) |icon_name| try addLocalMapping(builder, collection, &icon_names, icon_name);
    try addLocalMapping(builder, collection, &text_fallback_names, null);
    const fallback = try createFallback(builder);

    return .{ .factory = factory, .collection = collection, .names = names, .fixed_fallback = fallback };
}

pub fn deinit(fonts: *Fonts) void {
    if (fonts.fallback_with_system) |fallback| release(fallback);
    release(fonts.fixed_fallback);
    release(fonts.collection);
    release(fonts.factory);
    fonts.* = undefined;
}

/// Returns one owned reference. The caller must Release it.
pub fn createFormat(fonts: *Fonts, style: types.FontStyle) !*c.IDWriteTextFormat {
    if (style.size <= 0 or !std.math.isFinite(style.size)) return error.InvalidFontSize;
    const name = fonts.names.get(style.family) orelse return error.LocalFontFamilyUnavailable;
    var out: ?*c.IDWriteTextFormat = null;
    const hr = fonts.factory.lpVtbl[0].CreateTextFormat.?(
        fonts.factory,
        name,
        @ptrCast(fonts.collection),
        if (style.bold) c.DWRITE_FONT_WEIGHT_SEMI_BOLD else c.DWRITE_FONT_WEIGHT_NORMAL,
        c.DWRITE_FONT_STYLE_NORMAL,
        c.DWRITE_FONT_STRETCH_NORMAL,
        style.size,
        wide("zh-cn"),
        &out,
    );
    const format = try comResult(out, hr, error.CreateTextFormat);
    errdefer release(format);

    const format1 = try queryInterface(c.IDWriteTextFormat1, format, &iid_format1);
    defer release(format1);
    if (format1.lpVtbl[0].SetFontFallback.?(format1, fonts.fixed_fallback) < 0) return error.SetTextFormatFallback;
    return format;
}

/// Call only after finding a missing glyph. Only this layout gets the extra mappings.
pub fn useSystemFallback(fonts: *Fonts, layout: *c.IDWriteTextLayout) !void {
    const layout2 = try queryInterface(c.IDWriteTextLayout2, layout, &iid_layout2);
    defer release(layout2);

    const fallback = fonts.fallback_with_system orelse build: {
        var out: ?*c.IDWriteFontFallback = null;
        const hr = fonts.factory.lpVtbl[0].GetSystemFontFallback.?(fonts.factory, &out);
        const system = try comResult(out, hr, error.GetSystemFontFallback);
        defer release(system);

        const builder = try createFallbackBuilder(fonts.factory);
        defer release(builder);
        // The existing mappings must keep priority when one layout mixes CJK and missing glyphs.
        for ([_]*c.IDWriteFontFallback{ fonts.fixed_fallback, system }) |source| {
            if (builder.lpVtbl[0].AddMappings.?(builder, source) < 0) return error.AddFontFallbackMappings;
        }
        const combined = try createFallback(builder);
        fonts.fallback_with_system = combined;
        break :build combined;
    };
    if (layout2.lpVtbl[0].SetFontFallback.?(layout2, fallback) < 0) return error.SetTextLayoutFallback;
}

fn createCollection(factory: *c.IDWriteFactory5) !*c.IDWriteFontCollection1 {
    var builder_out: ?*c.IDWriteFontSetBuilder1 = null;
    const builder_hr = factory.lpVtbl[0].IDWriteFactory5_CreateFontSetBuilder.?(factory, &builder_out);
    const builder = try comResult(builder_out, builder_hr, error.CreateLocalFontSetBuilder);
    defer release(builder);

    var path: [c.MAX_PATH + 32]u16 = undefined;
    const windows_len = c.GetSystemWindowsDirectoryW(&path, c.MAX_PATH);
    if (windows_len == 0 or windows_len >= c.MAX_PATH) return error.GetWindowsFontDirectory;
    const fonts_dir = wide("\\Fonts\\");
    const prefix_len = windows_len + fonts_dir.len;
    @memcpy(path[windows_len..prefix_len], fonts_dir);

    // AddFontFile includes the faces of a TTC and the named instances of a variable font.
    for (font_files) |file_name| {
        const name = std.mem.span(file_name);
        const path_len = prefix_len + name.len;
        @memcpy(path[prefix_len..path_len], name);
        path[path_len] = 0;

        var file_out: ?*c.IDWriteFontFile = null;
        const file_hr = factory.lpVtbl[0].CreateFontFileReference.?(factory, &path, null, &file_out);
        if (fileMissing(file_hr)) continue;
        const file = try comResult(file_out, file_hr, error.OpenLocalFontFile);
        defer release(file);

        const add_hr = builder.lpVtbl[0].AddFontFile.?(builder, file);
        if (fileMissing(add_hr)) continue;
        if (add_hr < 0) return error.AddLocalFontFile;
    }

    var set_out: ?*c.IDWriteFontSet = null;
    const set_hr = builder.lpVtbl[0].CreateFontSet.?(builder, &set_out);
    const set = try comResult(set_out, set_hr, error.CreateLocalFontSet);
    defer release(set);

    var collection_out: ?*c.IDWriteFontCollection1 = null;
    const collection_hr = factory.lpVtbl[0].CreateFontCollectionFromFontSet.?(factory, set, &collection_out);
    return comResult(collection_out, collection_hr, error.CreateLocalFontCollection);
}

fn fileMissing(hr: c.HRESULT) bool {
    const win32_failure: u32 = 0x80070000;
    return hr == c.DWRITE_E_FILENOTFOUND or
        hr == @as(c.HRESULT, @bitCast(win32_failure | c.ERROR_FILE_NOT_FOUND)) or
        hr == @as(c.HRESULT, @bitCast(win32_failure | c.ERROR_PATH_NOT_FOUND));
}

fn hasFamily(collection: *c.IDWriteFontCollection1, name: Name) !bool {
    var index: u32 = undefined;
    var exists: c.WINBOOL = 0;
    if (collection.lpVtbl[0].FindFamilyName.?(collection, name, &index, &exists) < 0) return error.FindLocalFontFamily;
    return exists != 0;
}

fn addLocalMapping(
    builder: *c.IDWriteFontFallbackBuilder,
    collection: *c.IDWriteFontCollection1,
    candidates: []const Name,
    base_name: ?Name,
) !void {
    const ranges = [_]c.DWRITE_UNICODE_RANGE{
        .{ .first = 0, .last = 0xd7ff },
        .{ .first = 0xe000, .last = 0x10ffff },
    };
    var targets: [text_fallback_names.len][*c]const u16 = undefined;
    var count: u32 = 0;
    for (candidates) |name| {
        if (!try hasFamily(collection, name)) continue;
        targets[count] = name;
        count += 1;
    }
    if (count == 0) return;
    const hr = builder.lpVtbl[0].AddMapping.?(
        builder,
        &ranges,
        ranges.len,
        &targets,
        count,
        @ptrCast(collection),
        null,
        if (base_name) |name| name else null,
        1,
    );
    if (hr < 0) return error.AddLocalFontFallbackMapping;
}

fn createFallbackBuilder(factory: *c.IDWriteFactory5) !*c.IDWriteFontFallbackBuilder {
    var out: ?*c.IDWriteFontFallbackBuilder = null;
    const hr = factory.lpVtbl[0].CreateFontFallbackBuilder.?(factory, &out);
    return comResult(out, hr, error.CreateFontFallbackBuilder);
}

fn createFallback(builder: *c.IDWriteFontFallbackBuilder) !*c.IDWriteFontFallback {
    var out: ?*c.IDWriteFontFallback = null;
    const hr = builder.lpVtbl[0].CreateFontFallback.?(builder, &out);
    return comResult(out, hr, error.CreateFontFallback);
}

fn queryInterface(comptime Interface: type, object: anytype, iid: *const c.GUID) !*Interface {
    var out: ?*Interface = null;
    const hr = object.lpVtbl[0].QueryInterface.?(object, iid, @ptrCast(&out));
    return comResult(out, hr, error.QueryDirectWriteInterface);
}

fn comResult(out: anytype, hr: c.HRESULT, comptime failure: anytype) @TypeOf(failure)!@typeInfo(@TypeOf(out)).optional.child {
    if (hr < 0) return failure;
    return out orelse failure;
}

fn release(object: anytype) void {
    _ = object.lpVtbl[0].Release.?(object);
}
