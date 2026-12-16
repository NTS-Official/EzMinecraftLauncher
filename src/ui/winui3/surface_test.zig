//! Paint the real launcher into WARP without opening a window or dispatching an action.
const std = @import("std");
const ui = @import("fluent");
const mcl = @import("emcl");
const model = @import("model.zig");
const catalog = @import("catalog.zig");
const overlays = @import("overlays.zig");
const shell = @import("shell.zig");
const l10n = @import("l10n.zig");
const draw = ui.draw;
const Rect = draw.Rect;
const Hit = model.Hit;
const HitTag = std.meta.Tag(Hit);
const Action = struct { hit: Hit, count: usize = 1 };
const View = struct {
    page: model.Page,
    tab: usize = 0,
    offset: f32 = 0,
    filter: mcl.version_manifest.Kind = .release,
    install_id: ?[]const u8 = null,
    reveal_version: ?usize = null,
    visible: []const Action,
    absent: []const HitTag = &.{},
};
const Scenario = struct {
    dip: model.Size,
    scale: f32,
    lang: l10n.Lang,
    theme: ui.theme.Request,
    nav: mcl.config.NavStyle,
    data: enum { empty, populated },
    window: enum { normal, maximized } = .normal,
    views: []const View,
    version_index: usize = 0,
    versions: []const []const u8 = &.{ "26.3", "26.2" },
    catalog: catalog.Catalog = .{},
    java: struct {
        auto: bool = true,
        selected: []const u8 = "",
        major: u32 = 25,
        instance: ?u32 = null,
        required: ?u32 = null,
        worker: ?std.Thread = null,
    } = .{},
};

// Smaller than one physical pixel; adjacent fractional-width tabs can differ by rounding noise.
const epsilon: f32 = 0.01;

fn inside(rect: Rect, bounds: Rect) bool {
    return rect.x >= bounds.x - epsilon and rect.y >= bounds.y - epsilon and
        rect.right() <= bounds.right() + epsilon and rect.bottom() <= bounds.bottom() + epsilon;
}

fn visibleRect(item: model.HitRect) Rect {
    // Off-screen targets stay registered for keyboard scroll-to-focus.
    return if (item.clip) |clip| draw.intersection(item.rect, clip.rect) else item.rect;
}

fn expectAction(hits: []const model.HitRect, action: Action) !void {
    var actual: usize = 0;
    for (hits) |item| {
        if (!std.meta.eql(item.hit, action.hit)) continue;
        const rect = visibleRect(item);
        if (rect.w > epsilon and rect.h > epsilon) actual += 1;
    }
    if (actual == action.count) return;
    std.debug.print("{any}: expected {d} visible action(s), found {d}\n", .{ action.hit, action.count, actual });
    return error.UnexpectedVisibleActionCount;
}

fn cardOwns(parent: model.HitRect, child: model.HitRect) bool {
    if (parent.hit != .card or !inside(child.rect, parent.rect)) return false;
    const option = parent.hit.card;
    // A settings card is also a context-menu target; its actual inputs still cannot overlap each other.
    return switch (child.hit) {
        .copy => |target| target == option,
        .field => |field| switch (field) {
            .instance_name => option == .name,
            .instance_memory => option == .memory,
            .instance_jvm => option == .jvm,
            else => false,
        },
        .combo => |combo| switch (combo) {
            .instance_java => option == .java,
            .resolution => option == .resolution,
            else => false,
        },
        .confirm_name => option == .name,
        .memory_slider => option == .memory,
        .refind_java => option == .java,
        .instance_check => option == .assets,
        else => false,
    };
}

fn expectActionGeometry(hits: []const model.HitRect, bounds: Rect, absent: []const HitTag) !void {
    for (hits, 0..) |item, i| {
        const tag = std.meta.activeTag(item.hit);
        if (tag == .cancel or std.mem.containsAtLeastScalar(HitTag, absent, tag, 1)) {
            std.debug.print("registered unavailable action: {any}\n", .{item.hit});
            return error.UnexpectedIdleAction;
        }
        const raw = item.rect;
        if (!std.math.isFinite(raw.x) or !std.math.isFinite(raw.y) or
            !std.math.isFinite(raw.right()) or !std.math.isFinite(raw.bottom()))
        {
            std.debug.print("{any} has invalid bounds {any}\n", .{ item.hit, raw });
            return error.InvalidHitBounds;
        }
        const visible = visibleRect(item);
        if (visible.w <= epsilon or visible.h <= epsilon) continue;
        if (!inside(visible, bounds)) {
            std.debug.print("{any} extends outside the client: {any} (client {any})\n", .{ item.hit, visible, bounds });
            return error.HitOutsideClient;
        }
        for (hits[0..i]) |other| {
            const overlap = draw.intersection(visible, visibleRect(other));
            if (overlap.w <= epsilon or overlap.h <= epsilon) continue;
            if (cardOwns(item, other) or cardOwns(other, item)) continue;
            std.debug.print("{any} and {any} overlap at {any}\n", .{ item.hit, other.hit, overlap });
            return error.OverlappingVisibleActions;
        }
    }
}

fn expectScrollRegions(app: *const model.App, bounds: Rect) !void {
    for (app.regions, std.enums.values(model.ScrollTarget)) |region, target| {
        if (target == .list and app.page != .logs) {
            try std.testing.expect(region.viewport == null and region.bar == null);
        }
        if (region.viewport) |viewport| {
            try std.testing.expect(viewport.w > 0 and viewport.h > 0 and inside(viewport, bounds));
        }
        if (region.bar) |bar| {
            // A clipped list may retain a full track; its visible hit area is checked above.
            try std.testing.expect(bar.thumb.w > 0 and bar.thumb.h > 0 and inside(bar.thumb, bar.zone));
        }
    }
}

fn expectEmptyHomeButton(surface: ui.render_test.Surface, app: *const model.App) !void {
    const button = for (app.hits.items) |item| {
        if (item.hit == .get_version) break visibleRect(item);
    } else return error.MissingEmptyHomeButton;
    // Sample the fill away from the border, icon and label, using the active theme's color.
    const w: usize = surface.desc.Width;
    const h: usize = surface.desc.Height;
    const sample: draw.Point = .{ .x = button.x + 12 * app.scale, .y = button.y + 8 * app.scale };
    try std.testing.expect(button.contains(sample.x, sample.y));
    const x: usize = @intFromFloat(sample.x);
    const y: usize = @intFromFloat(sample.y);
    try std.testing.expect(x < w and y < h);
    const pixels = try app.allocator.alloc([4]u8, w * h);
    defer app.allocator.free(pixels);
    try ui.render_test.readSurface(surface, pixels);
    const pixel = pixels[y * w + x];
    const accent = app.theme.palette.accent_fill;
    for (pixel, [4]u8{ accent.b, accent.g, accent.r, accent.a }) |actual, expected| {
        try std.testing.expect(@abs(@as(i16, actual) - expected) <= 2);
    }
}

fn paintScenario(scenario: Scenario) !void {
    const gpa = std.testing.allocator;
    const populated = scenario.data == .populated;
    // App/paintContent take client pixels; the table describes the sizes in DIP.
    const size: model.Size = .{ .w = @round(scenario.dip.w * scenario.scale), .h = @round(scenario.dip.h * scenario.scale) };
    const bounds: Rect = .{ .x = 0, .y = 0, .w = size.w, .h = size.h };
    const surface = try ui.render_test.initSurface(@intFromFloat(size.w), @intFromFloat(size.h));
    defer ui.render_test.deinitSurface(surface);
    var dirs = try mcl.paths.GameDirs.init(gpa, "surface-test");
    defer dirs.deinit();
    const version = if (populated) scenario.versions[scenario.version_index] else "";
    var instances = [_]mcl.instances.Instance{
        .{ .id = "vanilla", .name = "Vanilla 基础测试", .version_id = version, .memory_mb = 2048, .java_path = if (scenario.java.instance != null) "instance/java.exe" else "" },
        .{ .id = "second", .name = "Second instance", .version_id = "26.2" },
    };
    const log_ring = if (populated) try gpa.create(model.LogRing) else null;
    defer if (log_ring) |ring| gpa.destroy(ring);
    if (log_ring) |ring| {
        ring.* = .{ .count = 16 };
        const line = "[INFO] Render-only integration test";
        for (0..ring.count) |i| {
            @memcpy(ring.buf[i][0..line.len], line);
            ring.lens[i] = line.len;
        }
    }
    var app: model.App = .{
        .allocator = gpa,
        .dirs = dirs,
        .launcher_dir = dirs.root,
        .config = .{
            .properties = .{ .language = switch (scenario.lang) {
                .zh_cn => .zh_cn,
                .en_us => .en_us,
            } },
            .settings = .{ .nav_style = scenario.nav },
            .jvm = .{ .auto = scenario.java.auto, .selected = scenario.java.selected },
            .auth = if (populated) .{ .offline_usernames = &.{ "Alex", "Steve" }, .selected_offline_username = "Alex" } else .{},
        },
        .logger = .{ .allocator = gpa, .dir = "", .path = "", .disabled = true },
        .theme = ui.theme.resolve(scenario.theme, .dark, ui.tokens.Accent.fromBase(ui.tokens.default_accent)),
        .lang = scenario.lang,
        .scale = scenario.scale,
        .maximized = scenario.window == .maximized,
        .motion_mode = .reduced,
        .version = ui.text_field.TextField.init(version),
        .game_root = .{},
        .memory = .{},
        .instance_name = ui.text_field.TextField.init(if (populated) instances[0].name else ""),
        .instance_memory = ui.text_field.TextField.init(if (populated) "2048" else ""),
        .instance_jvm = .{},
        .jvm_args = .{},
        .instances = if (populated) &instances else &.{},
        .java_major = if (populated) scenario.java.major else 0,
        .java_req_major = scenario.java.required,
        .java_worker = scenario.java.worker,
        .instance_java_major = scenario.java.instance,
        .catalog = scenario.catalog,
        .log_ring = log_ring,
        .renderer = try draw.initOffscreen(surface.device, surface.context, surface.image, bounds),
    };
    defer draw.deinit(&app.renderer);
    defer app.hits.deinit(gpa);
    defer app.version_ids.deinit(gpa);
    if (populated) try app.version_ids.appendSlice(gpa, scenario.versions);

    for (scenario.views, 0..) |view, index| {
        errdefer std.debug.print("page={s} tab={d}, {s}/{s}, DIP {d}x{d} at {d}x\n", .{
            @tagName(view.page), view.tab, @tagName(scenario.lang), @tagName(scenario.theme), scenario.dip.w, scenario.dip.h, scenario.scale,
        });
        app.page = view.page;
        app.scrolls[@backingInt(view.page)].offset = view.offset;
        app.filter = view.filter;
        switch (view.page) {
            .instances => app.manage = .{ .index = view.tab, .from = view.tab },
            .versions => app.download = .{ .index = view.tab, .from = view.tab },
            else => {},
        }
        // Let the real paint entry point replace hits/regions across page and tab changes.
        try draw.begin(&app.renderer, app.theme.backdropTop());
        shell.paintContent(&app, size, 1000 + @as(i64, @intCast(index)) * 1000);
        try draw.end(&app.renderer);
        const hits = app.hits.items;
        try expectActionGeometry(hits, bounds, view.absent);
        try expectScrollRegions(&app, bounds);
        for ([_]Hit{ .cap_min, .cap_max, .cap_close }) |hit| try expectAction(hits, .{ .hit = hit });
        // These views have no history: the menu must occupy the first slot, with no disabled arrow or gap.
        try expectAction(hits, .{ .hit = .back, .count = 0 });
        if (scenario.nav == .left) {
            const center = ui.title_bar.height * scenario.scale / 2;
            const first = ui.input.hitTest(Hit, hits, .{ .x = center, .y = center });
            try std.testing.expect(model.sameHit(first, .hamburger));
        }
        if (scenario.nav != .left or scenario.dip.w >= (ui.navigation.Dimensions{}).compact_at) {
            try expectAction(hits, .{ .hit = .{ .nav = view.page } });
        }
        switch (view.page) {
            .instances => for (0..model.manage_keys.len) |tab| try expectAction(hits, .{ .hit = .{ .manage_tab = tab } }),
            .versions => for (0..model.download_keys.len) |tab| try expectAction(hits, .{ .hit = .{ .download_tab = tab } }),
            else => {},
        }
        for (view.visible) |action| try expectAction(hits, action);
        if (view.page == .home and scenario.data == .empty) try expectEmptyHomeButton(surface, &app);
        if (view.reveal_version) |selected| {
            const anchor = for (hits) |item| {
                if (model.sameHit(item.hit, .{ .combo = .version })) break visibleRect(item);
            } else return error.MissingVersionPicker;
            overlays.openMenu(&app, .version, anchor);
            try draw.begin(&app.renderer, app.theme.backdropTop());
            shell.paintContent(&app, size, app.frame_ms + 1000);
            try draw.end(&app.renderer);
            try std.testing.expectEqual(selected, app.flyout_cursor);
            try expectAction(app.hits.items, .{ .hit = .{ .flyout_option = selected } });
            try expectAction(app.hits.items, .{ .hit = .{ .flyout_option = 0 }, .count = 0 });
        }
        if (view.install_id) |id| {
            var last: ?Rect = null;
            for (hits) |item| {
                if (item.hit == .install) last = visibleRect(item);
            }
            const target = last orelse return error.NoVisibleInstallButton;
            try std.testing.expectApproxEqAbs(32 * app.scale, target.h, epsilon);
            const hit = ui.input.hitTest(Hit, hits, .{ .x = target.x + target.w / 2, .y = target.y + target.h / 2 }) orelse return error.MissingInstallHit;
            try std.testing.expect(hit == .install);
            overlays.openDialog(&app, .{ .install = hit.install });
            defer overlays.releaseDialog(&app);
            try std.testing.expectEqualStrings(id, app.dialog_name.slice());
        }
    }
}

test "WARP compact top navigation paints the seven pages with empty data in English" {
    try paintScenario(.{
        .dip = .{ .w = 400, .h = 360 },
        .scale = 1.25,
        .lang = .en_us,
        .theme = .dark,
        .nav = .top,
        .data = .empty,
        .views = &.{
            .{ .page = .home, .visible = &.{ .{ .hit = .get_version }, .{ .hit = .nav_more } }, .absent = &.{.launch} },
            .{ .page = .instances, .visible = &.{.{ .hit = .instance_new, .count = 2 }}, .absent = &.{ .launch, .field, .card, .instance_verify } },
            .{ .page = .versions, .visible = &.{ .{ .hit = .{ .category = .release } }, .{ .hit = .{ .category = .snapshot } }, .{ .hit = .refresh } }, .absent = &.{.install} },
            .{ .page = .versions, .tab = 1, .visible = &.{ .{ .hit = .refresh }, .{ .hit = .latest } }, .absent = &.{ .category, .install, .version_folder, .version_verify, .version_launch, .version_new_instance } },
            .{ .page = .accounts, .visible = &.{.{ .hit = .add_account }}, .absent = &.{ .rename_account, .delete_account } },
            .{ .page = .logs, .visible = &.{ .{ .hit = .export_diag }, .{ .hit = .{ .combo = .log_level } } }, .absent = &.{.field} },
            .{ .page = .about, .visible = &.{.{ .hit = .{ .folder = .data } }} },
            .{ .page = .settings, .visible = &.{ .{ .hit = .{ .combo = .theme } }, .{ .hit = .{ .combo = .language } } } },
        },
    });
}

test "WARP usual size paints all instance tabs, local versions, accounts and clipped logs in Chinese" {
    try paintScenario(.{
        .dip = .{ .w = model.App.design_width, .h = model.App.design_height },
        .scale = 1.5,
        .lang = .zh_cn,
        .theme = .light,
        .nav = .left,
        .data = .populated,
        .views = &.{
            .{ .page = .home, .visible = &.{ .{ .hit = .launch }, .{ .hit = .{ .combo = .instance } }, .{ .hit = .{ .combo = .account } } }, .absent = &.{.get_version} },
            .{ .page = .instances, .visible = &.{ .{ .hit = .{ .field = .instance_name } }, .{ .hit = .memory_slider }, .{ .hit = .{ .combo = .instance_java } } } },
            .{ .page = .instances, .tab = 1, .visible = &.{ .{ .hit = .instance_verify }, .{ .hit = .{ .combo = .version } } }, .absent = &.{.memory_slider} },
            .{ .page = .instances, .tab = 2, .visible = &.{.{ .hit = .{ .folder = .mods } }} },
            .{ .page = .instances, .tab = 3, .visible = &.{.{ .hit = .{ .folder = .saves } }} },
            .{ .page = .instances, .tab = 4, .visible = &.{.{ .hit = .{ .folder = .instance }, .count = 2 }} },
            .{ .page = .versions, .tab = 1, .visible = &.{ .{ .hit = .import_folder }, .{ .hit = .{ .version_verify = 0 } }, .{ .hit = .{ .version_launch = 1 } } } },
            .{ .page = .accounts, .visible = &.{ .{ .hit = .{ .select_account = 1 } }, .{ .hit = .{ .rename_account = 0 } }, .{ .hit = .{ .delete_account = 1 } } } },
            .{ .page = .logs, .visible = &.{ .{ .hit = .forward_log }, .{ .hit = .log_export }, .{ .hit = .log_clear }, .{ .hit = .log_copy }, .{ .hit = .{ .scroll_bar = .list } } } },
            .{ .page = .about, .visible = &.{.{ .hit = .{ .folder = .data } }} },
            .{ .page = .settings, .visible = &.{.{ .hit = .{ .combo = .nav_style } }} },
        },
    });
}

test "WARP compact left navigation leaves populated controls usable below the title bar" {
    try paintScenario(.{
        .dip = .{ .w = 400, .h = 360 },
        .scale = 1,
        .lang = .zh_cn,
        .theme = .light,
        .nav = .left,
        .data = .populated,
        .views = &.{
            .{ .page = .home, .visible = &.{.{ .hit = .launch }}, .absent = &.{.get_version} },
            .{ .page = .instances, .visible = &.{ .{ .hit = .{ .field = .instance_name } }, .{ .hit = .memory_slider }, .{ .hit = .{ .combo = .instance } } } },
            .{ .page = .versions, .tab = 1, .visible = &.{ .{ .hit = .{ .version_folder = 0 } }, .{ .hit = .{ .version_launch = 0 } } } },
        },
    });
}

test "WARP a long version list keeps the selected release, snapshot and local indices after scrolling" {
    const release_count = 104;
    const last = release_count - 1;
    var versions: [release_count][]const u8 = undefined;
    var ids: [release_count][16]u8 = undefined;
    var entries: [release_count + 1]mcl.version_manifest.Entry = undefined;
    for (&versions, &ids, 0..) |*id, *buf, i| {
        const n = last - i;
        id.* = if (i == 0) "26.4" else if (n == 0) "1.0" else try std.mem.print(buf, "1.{d}.{d}", .{ n / 5 + 1, n % 5 });
        entries[i] = .{ .id = id.*, .kind = .release, .url = "https://example.test/release", .release_time = "2026-01-01" };
    }
    entries[release_count] = .{ .id = "26.4-snapshot-10", .kind = .snapshot, .url = "https://example.test/snapshot" };
    const bottom = std.math.floatMax(f32);
    try paintScenario(.{
        .dip = .{ .w = 400, .h = 360 },
        .scale = 1.25,
        .lang = .en_us,
        .theme = .dark,
        .nav = .left,
        .data = .populated,
        .versions = &versions,
        .version_index = last,
        .catalog = .{ .listing = .{ .entries = &entries, .release_count = release_count, .latest_release_index = 0 } },
        .views = &.{
            .{ .page = .versions, .visible = &.{ .{ .hit = .{ .install = 0 } }, .{ .hit = .{ .scroll_bar = .page } } } },
            .{ .page = .versions, .tab = 1, .offset = bottom, .visible = &.{
                .{ .hit = .{ .version_folder = last } },          .{ .hit = .{ .version_verify = last } },
                .{ .hit = .{ .version_new_instance = last } },    .{ .hit = .{ .version_launch = last } },
                .{ .hit = .{ .version_launch = 0 }, .count = 0 },
            } },
            .{ .page = .versions, .filter = .snapshot, .install_id = "26.4-snapshot-10", .visible = &.{.{ .hit = .{ .install = 0 } }} },
            .{ .page = .versions, .offset = bottom, .install_id = "1.0", .visible = &.{
                .{ .hit = .{ .category = .snapshot } }, .{ .hit = .{ .install = last } }, .{ .hit = .{ .install = 0 }, .count = 0 },
            } },
            .{ .page = .instances, .tab = 1, .reveal_version = last, .visible = &.{.{ .hit = .{ .combo = .version } }} },
        },
    });
}

test "WARP only offers Java download for an incompatible automatic runtime" {
    // A completed worker still owns the slot until the UI collects it.
    const worker = try std.Thread.spawn(.{}, std.Thread.yield, .{});
    defer worker.join();
    const Expect = enum { download, launch, busy };
    const Case = struct { java: @FieldType(Scenario, "java"), expect: Expect };
    for ([_]Case{
        .{ .java = .{ .major = 0, .required = 8 }, .expect = .download },
        .{ .java = .{ .major = 21, .required = 8 }, .expect = .download },
        .{ .java = .{ .major = 8, .required = 8 }, .expect = .launch },
        .{ .java = .{ .major = 21, .required = 8, .auto = false }, .expect = .launch },
        .{ .java = .{ .major = 21, .required = 8, .selected = "manual/java.exe" }, .expect = .launch },
        .{ .java = .{ .major = 8, .required = 8, .instance = 21 }, .expect = .launch },
        .{ .java = .{ .major = 21, .required = 8, .instance = 8 }, .expect = .launch },
        .{ .java = .{ .major = 0, .required = 8, .worker = worker }, .expect = .busy },
    }) |case| {
        const home: View = switch (case.expect) {
            .download => .{ .page = .home, .visible = &.{.{ .hit = .java_download }}, .absent = &.{.launch} },
            .launch => .{ .page = .home, .visible = &.{.{ .hit = .launch }}, .absent = &.{.java_download} },
            .busy => .{ .page = .home, .visible = &.{}, .absent = &.{ .launch, .java_download } },
        };
        try paintScenario(.{
            .dip = .{ .w = 400, .h = 480 },
            .scale = 1,
            .lang = .en_us,
            .theme = .light,
            .nav = .left,
            .data = .populated,
            .versions = &.{"1.7.10"},
            .java = case.java,
            .views = &.{
                home,
                .{ .page = .instances, .visible = &.{.{ .hit = .{ .combo = .instance_java } }} },
                .{ .page = .instances, .tab = 1, .visible = &.{ .{ .hit = .instance_verify }, .{ .hit = .{ .combo = .version } } } },
            },
        });
    }
}

test "WARP title bar draws a translucent top edge only on restored windows" {
    const w = 640;
    const h = 72;
    const surface = try ui.render_test.initSurface(w, h);
    defer ui.render_test.deinitSurface(surface);
    var renderer = try draw.initOffscreen(surface.device, surface.context, surface.image, .{ .x = 0, .y = 0, .w = w, .h = h });
    defer draw.deinit(&renderer);
    const pixels = try std.testing.allocator.alloc([4]u8, w * h);
    defer std.testing.allocator.free(pixels);
    var state: ui.title_bar.State = .{};
    for ([_]ui.theme.Request{ .dark, .light }) |mode| {
        const theme = ui.theme.resolve(mode, .dark, ui.tokens.Accent.fromBase(ui.tokens.default_accent));
        for ([_]bool{ true, false }) |maximized| {
            try draw.begin(&renderer, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
            _ = ui.title_bar.paint(&renderer, &theme, &state, .{
                .width = w,
                .scale = 1.5,
                .title = "EzMinecraftLauncher",
                .back = true,
                .hamburger = true,
                .active = true,
                .maximized = maximized,
                .now_ms = 0,
                .motion = .reduced,
            });
            try draw.end(&renderer);
            try ui.render_test.readSurface(surface, pixels);
            const expected: u8 = if (maximized) 0 else theme.palette.divider.a;
            try std.testing.expectEqual(expected, pixels[w / 2][3]);
            try std.testing.expectEqual(0, pixels[w + w / 2][3]);
        }
    }
}

test "WARP maximized 4K client keeps launch and settings actions in bounds" {
    try paintScenario(.{
        .dip = .{ .w = 3840, .h = 2160 },
        .scale = 1,
        .lang = .en_us,
        .theme = .dark,
        .nav = .left,
        .data = .populated,
        .window = .maximized,
        .views = &.{
            .{ .page = .home, .visible = &.{ .{ .hit = .launch }, .{ .hit = .{ .combo = .account } } }, .absent = &.{.get_version} },
            .{ .page = .settings, .visible = &.{ .{ .hit = .{ .combo = .language } }, .{ .hit = .element_sound }, .{ .hit = .forward_log }, .{ .hit = .{ .field = .parallel_downloads } }, .{ .hit = .{ .field = .mirror_base } }, .{ .hit = .{ .combo = .behavior } }, .{ .hit = .{ .folder = .data } } } },
        },
    });
}
