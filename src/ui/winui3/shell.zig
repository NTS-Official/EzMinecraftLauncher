//! Native host, routing and input for the seven launcher destinations.
const std = @import("std");
const ui = @import("fluent");
const draw = ui.draw;
const nav = ui.navigation;
const title_bar = ui.title_bar;
const frame = ui.frame;
const feedback = ui.feedback;
const layout_mod = @import("layout.zig");
const host = ui.host;
const system = @import("win32").system;
const mft = @import("win32").mft;
const c = host.c;
const tokens = ui.tokens;
const theme_mod = ui.theme;
const widgets = ui.widgets;
const anim = ui.anim;
const l10n = @import("l10n.zig");
const mcl = @import("emcl");

const config_mod = mcl.config;
const logging = mcl.logging;
const paths = mcl.paths;
const java_mod = mcl.java;

const Color = draw.Color;
const Rect = draw.Rect;
const Theme = theme_mod.Theme;

const model = @import("model.zig");
const binding = @import("bindings.zig");
const ctl = @import("components.zig");
const pages = @import("pages.zig");
const overlays = @import("overlays.zig");
const dialogs = @import("dialogs.zig");
const catalog = @import("catalog.zig");
const profiles = @import("profiles.zig");
const tray = @import("win32").tray;
const external = @import("external.zig");
const files = @import("files.zig");
const debug_page = @import("debug_page.zig");
const stage = @import("stage.zig");
pub const App = model.App;
pub const Page = model.Page;
const nav_pages = model.nav_pages;
const footer_page: Page = .settings;
const Hit = model.Hit;
const ScrollTarget = model.ScrollTarget;
const TextField = ui.text_field.TextField;
const Size = model.Size;
const sameHit = model.sameHit;
const nowMs = binding.nowMs;
const notify = binding.notify;
const report = binding.report;
const openDialog = overlays.openDialog;
pub const Options = struct {
    version: []const u8 = "",
    username: []const u8 = "",
    root: ?[]const u8 = null,
};

fn logSoundFailure(app: *App, failure: ?feedback.Failure) void {
    if (failure) |f| app.logger.log(.warn, "sound", "控件音效 {s}: {s}", .{ @tagName(f.cue), @errorName(f.reason) });
}

fn focusStep(app: *App, step: ui.input.Step) void {
    const target = ui.input.traverse(Hit, app.hits.items, app.keyboard, step) orelse return;
    if (app.focus != .none) binding.commitField(app, app.focus);
    app.keyboard = target.hit;
    overlays.focus(app, switch (target.hit) {
        .field => |field| field,
        else => .none,
    });
    if (model.field(app, app.focus)) |field| field.caret = field.len;
    if (app.modal.kind == .none) if (target.clip) |clip| {
        const scroll = &app.scrolls[@backingInt(app.page)];
        const start = scroll.offset + (target.rect.y - clip.rect.y) / app.scale;
        scroll.offset = frame.reveal(scroll.*, start, target.rect.h / app.scale);
    };
    feedback.request(&app.sounds, .focus);
    app.dirty = true;
}

fn setScrollOffset(app: *App, target: ScrollTarget, offset: f32) void {
    const region = &app.regions[@backingInt(target)];
    const bar = region.bar orelse return;
    const clamped = std.math.clamp(offset, 0, bar.view.limit);
    switch (target) {
        .page => app.scrolls[@backingInt(app.page)].offset = clamped,
        .list => {
            app.log_scroll = @intFromFloat(@round(bar.view.limit - clamped));
            app.log_autoscroll = app.log_scroll == 0;
        },
    }
    _ = frame.advanceRail(&region.rail, .scroll, nowMs(), app.motion_mode);
    app.hot = null;
    app.dirty = true;
}

fn scrollBy(app: *App, target: ScrollTarget, distance: f32) bool {
    const region = &app.regions[@backingInt(target)];
    const bar = region.bar orelse return false;
    const pos = switch (target) {
        .page => app.scrolls[@backingInt(app.page)].offset,
        .list => bar.view.limit - @as(f32, @floatFromInt(app.log_scroll)),
    };
    const wanted = std.math.clamp(pos + distance, 0, bar.view.limit);
    if (pos == wanted) return false;
    setScrollOffset(app, target, wanted);
    return true;
}

fn releaseScrollDrag(app: *App) void {
    if (app.scroll_drag == null) return;
    app.scroll_drag = null;
    if (c.GetCapture() == app.hwnd) _ = c.ReleaseCapture();
    app.dirty = true;
}

fn flyoutKey(app: *App, vk: usize) void {
    if (app.flyout_tween.to == 0) return;
    const count = overlays.count(app);
    if (count == 0 or vk == c.VK_ESCAPE or vk == c.VK_TAB) {
        overlays.closeMenu(app);
        app.dirty = true;
        return;
    }
    const cursor = app.flyout_cursor orelse app.flyout_first;
    const next = switch (vk) {
        c.VK_RETURN, c.VK_SPACE => return choose(app, cursor),
        c.VK_UP => cursor -| 1,
        c.VK_DOWN => @min(count - 1, cursor + 1),
        c.VK_HOME => 0,
        c.VK_END => count - 1,
        else => return,
    };
    if (app.keyboard == null) app.keyboard = if (app.flyout == .nav_more) .nav_more else .{ .combo = app.flyout };
    if (next != cursor) feedback.request(&app.sounds, .focus);
    app.flyout_cursor = next;
    app.dirty = true;
}

fn captionButton(hit: ?Hit) ?title_bar.Button {
    return switch (hit orelse return null) {
        .back => .back,
        .hamburger => .hamburger,
        .cap_min => .minimize,
        .cap_max => .maximize,
        .cap_close => .close,
        else => null,
    };
}

fn menuIndex(hit: ?Hit) ?usize {
    return switch (hit orelse return null) {
        .nav => |page| @backingInt(page),
        else => null,
    };
}

/// Maps application destinations and commands to the shared controls. No control owns a Page.
fn paintShell(app: *App, size: Size, now: i64) void {
    const u = app.scale;
    const r = &app.renderer;
    const style: nav.Style = switch (app.config.settings.nav_style) {
        .left => .left,
        .top => .top,
    };
    const bar = title_bar.paint(r, &app.theme, &app.title_state, .{
        .title = "EzMinecraftLauncher",
        .logo = model.logo,
        .width = size.w,
        .scale = u,
        .back = app.history.items.len != 0,
        .hamburger = style == .left,
        .active = app.active,
        .maximized = app.maximized,
        .motion = app.motion_mode,
        .now_ms = now,
        .hot = captionButton(app.hot),
        .pressed = captionButton(app.pressed),
    });
    for (bar.targets[0..bar.count]) |target| {
        ctl.pushHit(app, target.rect, switch (target.button) {
            .back => .back,
            .hamburger => .hamburger,
            .minimize => .cap_min,
            .maximize => .cap_max,
            .close => .cap_close,
        });
    }
    if (app.menu_scale != u or app.menu_lang != app.lang) {
        for (nav_pages, &app.menu) |page, *item| {
            item.* = .{ .label = l10n.text(app.lang, model.page_keys[@backingInt(page)]), .icon = model.icons[@backingInt(page)], .separator_before = page == .logs, .role = if (page == .settings or page == .about) .footer else .primary };
        }
        app.menu_lang = app.lang;
        app.menu_scale = u;
        nav.measure(r, &app.menu, u);
    }
    app.menu[@backingInt(footer_page)].spin = anim.icon.gear.fraction(app.gear, now, app.motion_mode);
    const top = @round(title_bar.height * u);
    const bounds = Rect{ .x = 0, .y = top, .w = size.w, .h = @max(0, size.h - top) };
    const layout = nav.arrange(&app.navigation, .{
        .bounds = bounds,
        .scale = u,
        .style = style,
        .selected = @backingInt(app.page),
        .now_ms = now,
        .motion = app.motion_mode,
    }, &app.menu);
    pages.paint(app, layout.surface);

    nav.paint(r, &app.theme, &app.navigation, .{
        .items = &app.menu,
        .layout = layout,
        .now_ms = now,
        .hovered = menuIndex(app.hot),
        .pressed = menuIndex(app.pressed),
        .focused = menuIndex(app.keyboard),
        .more = .{ .hovered = sameHit(app.hot, .nav_more), .pressed = sameHit(app.pressed, .nav_more), .focused = sameHit(app.keyboard, .nav_more) },
    });
    if (layout.footer_note) |note| {
        if (app.running_install or app.game_pid != 0 or app.java_worker != null) {
            const activity = layout_mod.center(note, note.w, 4 * u);
            const progress = app.launch_progress.value(now);
            const fraction = if (app.game_pid != 0) @as(f32, 1) else if (!app.running_install) @max(0.05, app.java_fraction) else if (std.math.isFinite(progress)) progress else 0.25;
            widgets.progressBar(r, &app.theme, activity, fraction, u);
        }
    }
    if (app.flyout == .none and app.modal.kind == .none and app.pressed == null) {
        const target: ?nav.Hint = if (app.hover_tip) |hit| switch (hit) {
            .nav => |page| .{ .item = @backingInt(page) },
            .nav_more => .{ .more = l10n.text(app.lang, .nav_more) },
            else => null,
        } else null;
        if (target) |key| {
            if (nav.hint(layout, &app.menu, key)) |tip| ui.flyout.paintTip(r, &app.theme, tip, bounds, u);
        }
    }
    if (nav.isOverlayOpen(&app.navigation) or layout.overlay) {
        ctl.pushHit(app, bounds, .dismiss_pane);
        ctl.pushHit(app, layout.pane, .pane);
    }
    app.more_rect = layout.more;
    if (layout.overlay and !nav.isOverlayOpen(&app.navigation)) return;
    for (nav_pages, &app.menu) |page, item| {
        if (page == .about) {
            if (layout.more) |rect| ctl.pushHit(app, rect, .nav_more);
        }
        const rect = item.rect orelse continue;
        ctl.pushHit(app, rect, .{ .nav = page });
    }
}

fn navigate(app: *App, page: Page, direction: frame.Direction) void {
    const now = nowMs();
    const previous = app.page;
    releaseScrollDrag(app);
    if (page == footer_page) app.gear = .{ .spinning = now };
    if (nav.isOverlayOpen(&app.navigation)) nav.toggle(&app.navigation, now, app.motion_mode);
    overlays.focus(app, .none);
    app.dirty = true;
    app.flyout = .none;
    app.hot = null;
    app.hover_tip = null;
    if (page == previous) return;
    if (previous == .versions) app.latest_requested = false;
    app.hits.clearRetainingCapacity();
    if (direction == .forward) {
        if (app.history.items.len >= 64) _ = app.history.orderedRemove(0);
        app.history.append(app.allocator, previous) catch |err| {
            app.logger.log(.err, "ui", "无法保存导航历史: {s}", .{@errorName(err)});
            return;
        };
    }
    app.page = page;
    if (previous == .instances or page == .instances) files.refresh(app);
    app.transition_from = previous;
    app.transition = .{ .direction = direction, .start_ms = now };
    if (app.keyboard != null) app.keyboard = .{ .nav = page };
    switch (page) {
        .versions => if (app.download.index == 0 and !app.manifest_requested) binding.fetchVersions(app),
        .logs => binding.ensureLogRing(app),
        .instances, .settings, .about, .home, .accounts => {},
    }
}
fn createSurface(self: *App) !void {
    const size = clientSize(self);
    self.composition = try host.Composition.init(self.hwnd, @intFromFloat(size.w), @intFromFloat(size.h));
    errdefer self.composition.deinit();
    self.renderer = try draw.init(&self.composition);
    self.has_renderer = true;
}

fn releaseSurface(self: *App) void {
    if (!self.has_renderer) return;
    self.has_renderer = false;
    draw.deinit(&self.renderer);
    self.composition.deinit();
}

fn recoverSurface(self: *App, err: anyerror) void {
    self.logger.log(.err, "app", "D3D11 绘制失败: {s}", .{@errorName(err)});
    // Retry one lost device, not an endless series of failed Presents.
    if (err != error.DeviceLost or self.recovering_device) {
        c.PostQuitMessage(1);
        return;
    }
    self.recovering_device = true;
    releaseSurface(self);
    createSurface(self) catch |init_error| {
        self.logger.log(.err, "app", "重建设备失败: {s}", .{@errorName(init_error)});
        c.PostQuitMessage(1);
        return;
    };
    self.dirty = true;
}

fn syncSurfaceSize(self: *App) void {
    if (!self.has_renderer or self.minimized) return;
    const size = clientSize(self);
    const w: u32 = @intFromFloat(size.w);
    const h: u32 = @intFromFloat(size.h);
    if (w == self.composition.width and h == self.composition.height) return;
    draw.beforeResize(&self.renderer);
    self.composition.resize(w, h) catch |err| return recoverSurface(self, err);
    draw.afterResize(&self.renderer, &self.composition) catch |err| recoverSurface(self, err);
}

fn resizeToDesignSize(hwnd: c.HWND) void {
    const dpi = draw.windowDpi(hwnd);
    const scale: f32 = 1 / tokens.physicalPixel(dpi);

    var width: c_int = @intFromFloat(App.design_width * scale);
    var height: c_int = @intFromFloat(App.design_height * scale);

    var window_rect: c.RECT = undefined;
    var work: c.RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
    if (c.GetWindowRect(hwnd, &window_rect) != 0) {
        work.right = window_rect.right;
        work.bottom = window_rect.bottom;
    }
    if (c.SystemParametersInfoW(c.SPI_GETWORKAREA, 0, &work, 0) != 0) {
        width = @min(width, work.right - work.left);
        height = @min(height, work.bottom - work.top);
    }

    const x = @divTrunc((work.right - work.left) - width, 2) + work.left;
    const y = @divTrunc((work.bottom - work.top) - height, 2) + work.top;

    _ = c.SetWindowPos(
        hwnd,
        null,
        x,
        y,
        width,
        height,
        c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_FRAMECHANGED,
    );
}

fn shutdown(self: *App) void {
    if (self.mft_worker) |thread| {
        self.mft_search.cancel_requested.store(true, .release);
        thread.join();
        self.mft_worker = null;
    }
    if (self.mft_search.has_result) {
        mft.deinitResult(self.allocator, &self.mft_search.result);
        self.mft_search.has_result = false;
    }
    binding.saveConfig(self);
    freeAppResources(self);
}

fn freeAppResources(self: *App) void {
    logging.global = null;
    catalog.deinit(&self.catalog, self.allocator);
    self.allocator.free(self.modal.selected);
    self.history.deinit(self.allocator);
    self.logger.deinit();
    releaseSurface(self);
    mcl.instances.Store.freeList(self.allocator, self.instances);
    if (self.runtimes.len > 0) java_mod.freeRuntimes(self.allocator, self.runtimes);
    if (self.java_line.len > 0) self.allocator.free(self.java_line);
    if (self.store) |*store| store.deinit();
    for (self.version_ids.items) |id| self.allocator.free(id);
    self.version_ids.deinit(self.allocator);
    self.hits.deinit(self.allocator);
    if (self.log_ring) |ring| self.allocator.destroy(ring);
    if (self.launch_game_dir) |dir| self.allocator.free(dir);
    self.progress.deinit(self.allocator);
    self.dirs.deinit();
    self.config.deinit(self.allocator);
    self.allocator.free(self.config_path);
    self.allocator.free(self.launcher_dir);
}

fn showLatest(app: *App) void {
    app.latest_requested = false;
    const entry = catalog.latestRelease(&app.catalog) orelse return notify(app, .version_empty, .warning);
    for (catalog.rows(&app.catalog, .release), 0..) |candidate, i| {
        if (!std.mem.eql(u8, entry.id, candidate.id)) continue;
        app.filter = .release;
        app.download = .{};
        app.scrolls[@backingInt(Page.versions)].offset = 0;
        openDialog(app, .{ .install = i });
        return;
    }
}
fn updateCatalog(app: *App) void {
    if (!catalog.busy(&app.catalog) or app.modal.kind != .none) return;
    const updated = catalog.collect(&app.catalog, app.allocator) catch |err| {
        app.latest_requested = false;
        return report(app, .catalog_error, err);
    };
    if (!updated) return;
    app.dirty = true;
    if (app.latest_requested and app.page == .versions) showLatest(app);
}
const notice_ms = 4600;
fn tick(self: *App) u32 {
    if (self.scan_ready and self.modal.kind == .none and self.flyout == .none and self.pressed == null) {
        self.scan_ready = false;
        if (external.collect(self)) {
            navigate(self, .instances, .forward);
            switchTab(self, &self.manage, 0);
            self.scrolls[@backingInt(Page.instances)].offset = 0;
            self.keyboard = .{ .field = .instance_name };
            overlays.focus(self, .instance_name);
        }
        files.refresh(self);
    }
    updateCatalog(self);
    const previous_pid = self.game_pid;
    binding.collectWorker(self);
    debug_page.collect(self);
    if (previous_pid != self.game_pid) {
        if (self.game_pid == 0) {
            tray.restore(&self.visibility, self.hwnd);
        } else if (self.config.settings.after_launch != .keep) {
            tray.hide(&self.visibility, self.hwnd, if (self.config.settings.after_launch == .tray) .tray else .hidden) catch |err| report(self, .tray_error, err);
        }
    }
    binding.pollJavaDownload(self);
    binding.pollMftSearch(self);
    if (self.log_ring) |ring| {
        if (self.page == .logs and ring.dirty.swap(false, .acq_rel)) self.dirty = true;
    }
    const now = nowMs();
    if (self.notice) |notice| if (now - notice.start_ms >= notice_ms) {
        self.notice = null;
        self.dirty = true;
    };
    if (self.modal.kind != .none and self.modal.reveal.to == 0 and self.modal.reveal.settled(now)) overlays.releaseDialog(self);
    ctl.trackInteraction(self, &self.hover, self.hot, now, anim.faster_ms);
    ctl.trackInteraction(self, &self.press, self.pressed, now, anim.fast_ms);
    const ghost: ?Hit = if (model.findCard(self, self.pointer)) |opt| .{ .card = opt } else null;
    ctl.trackInteraction(self, &self.ghost, ghost, now, anim.faster_ms);
    if (self.active and self.focus != .none and now - self.caret_at_ms >= caret_period_ms) {
        self.caret_at_ms = now;
        self.caret_on = !self.caret_on;
        self.dirty = true;
    }

    // Drop the flyout once its fade-out has finished.
    if (self.flyout != .none and self.flyout_tween.settled(now) and self.flyout_tween.to == 0) {
        self.flyout = .none;
        self.dirty = true;
    }

    if (self.sounds.pending != null) {
        if (feedback.flush(&self.sounds, mcl.io.get(), if (self.config.settings.element_sound) .enabled else .muted)) |failure| {
            logSoundFailure(self, failure);
        } else |err| self.logger.log(.warn, "sound", "无法启动控件音效: {s}", .{@errorName(err)});
    }
    // ScrollBar hover/idle expansion.
    const under_pointer = hitTest(self, self.pointer.x, self.pointer.y);
    for (&self.regions, std.enums.values(ScrollTarget)) |*region, target| {
        const dragging = if (self.scroll_drag) |drag| drag.target == target else false;
        const hovering = sameHit(under_pointer, .{ .scroll_bar = target });
        const event: frame.RailEvent = if (dragging) .drag else if (hovering) .hover else .away;
        if (frame.advanceRail(&region.rail, event, now, self.motion_mode)) self.dirty = true;
    }

    // Motion: keep repainting while any tween is in flight — and paint
    // one more frame when the last tween lands, so the resting state is
    // the settled one, not the last mid-flight frame (a gear or pill
    // that stops a degree short looks "crooked").
    const running = !self.minimized and anyTweenRunning(self, now);
    if (running or (self.motion_was_running and !running)) self.dirty = true;
    self.motion_was_running = running;

    if (self.log_autoscroll) self.log_scroll = 0;

    if (self.dirty) {
        self.dirty = false;
        _ = c.InvalidateRect(self.hwnd, null, 0);
    }
    // An invalidated window wakes MsgWait immediately. Present(1) paces motion.
    if (running) return 0;
    var timeout: i64 = if (self.diagnostic.worker != null or self.running or self.java_worker != null or self.mft_worker != null or catalog.busy(&self.catalog)) (if (self.minimized or self.game_pid != 0) @as(i64, 150) else 40) else std.math.maxInt(u32);
    if (self.notice) |notice| timeout = @min(timeout, notice.start_ms + notice_ms - now);
    if (!self.minimized) {
        if (self.active and self.focus != .none) timeout = @min(timeout, self.caret_at_ms + caret_period_ms - now);
        for (self.regions) |region| {
            if (frame.railDeadline(region.rail, now)) |deadline| timeout = @min(timeout, deadline - now);
        }
    }
    return @intCast(@max(0, timeout));
}

const caret_period_ms = 530;

fn anyTweenRunning(self: *const App, now: i64) bool {
    if (nav.animating(&self.navigation, now) or title_bar.animating(&self.title_state, now)) return true;
    if (frame.sample(self.transition, now, self.motion_mode).phase != .settled) return true;
    if (anim.icon.gear.running(self.gear, now, self.motion_mode)) return true;
    for (self.regions) |region| if (!region.rail.expand.settled(now)) return true;
    if (!self.focus_tween.settled(now) or !self.modal.reveal.settled(now)) return true;
    if (self.running and !self.launch_progress.settled(now)) return true;
    if (self.page == .home and stage.animating(&self.stage, now)) return true;
    if (self.notice) |notice| if (now - notice.start_ms < model.duration(self, anim.fast_ms)) return true;
    for (self.switches) |item| if (item) |tween| if (!tween.settled(now)) return true;
    for ([_]model.Motion{ self.hover, self.press, self.ghost }) |motion| if (!motion.value.settled(now) or !motion.fade.settled(now)) return true;
    return !self.manage.slide.settled(now) or !self.download.slide.settled(now) or !self.flyout_tween.settled(now);
}
fn clientSize(self: *App) Size {
    var rect: c.RECT = undefined;
    _ = c.GetClientRect(self.hwnd, &rect);
    return .{
        .w = @floatFromInt(@max(rect.right - rect.left, 1)),
        .h = @floatFromInt(@max(rect.bottom - rect.top, 1)),
    };
}

fn hitTest(self: *App, x: f32, y: f32) ?Hit {
    return ui.input.hitTest(Hit, self.hits.items, .{ .x = x, .y = y });
}

fn paint(self: *App) !void {
    if (self.minimized) return;
    const size = clientSize(self);
    self.scale = 1 / tokens.physicalPixel(draw.windowDpi(self.hwnd));

    const r = &self.renderer;

    // With a composition swapchain the back buffer starts transparent, which is
    // what lets DWM's Mica show through. On top of it sits only a very
    // low-opacity scrim — white in light mode, black in dark mode — to nudge
    // contrast while the wallpaper keeps reading through. Without Mica we fall
    // back to the old opaque gradient.
    const overlay = self.theme.micaOverlay();
    try draw.begin(r, if (self.mica) Color{ .r = 0, .g = 0, .b = 0, .a = 0 } else self.theme.backdropTop());
    if (self.mica) {
        draw.fillVerticalGradient(
            r,
            .{ .x = 0, .y = 0, .w = size.w, .h = size.h },
            overlay.top,
            overlay.bottom,
        );
    } else {
        draw.fillVerticalGradient(
            r,
            .{ .x = 0, .y = 0, .w = size.w, .h = size.h },
            self.theme.backdropTop(),
            self.theme.backdropBottom(),
        );
    }

    paintContent(self, size, nowMs());
    try draw.end(r);
    try self.composition.present();
    self.recovering_device = false;
}

pub fn paintContent(app: *App, size: Size, now: i64) void {
    for (&app.regions) |*region| {
        region.bar = null;
        region.viewport = null;
    }
    app.hits.clearRetainingCapacity();
    app.frame_ms = now;
    paintShell(app, size, now);
    const bounds = layout_mod.box(0, 0, size.w, size.h);
    if (app.modal.kind != .none) {
        app.hits.clearRetainingCapacity();
        dialogs.paint(app, bounds);
    } else if (app.flyout != .none) overlays.paintMenu(app, bounds);
}
fn onKeyDown(self: *App, vk: usize) void {
    const ctrl = (@as(u16, @bitCast(c.GetKeyState(c.VK_CONTROL))) & 0x8000) != 0;
    const shift = (@as(u16, @bitCast(c.GetKeyState(c.VK_SHIFT))) & 0x8000) != 0;
    if (self.flyout != .none) return flyoutKey(self, vk);
    if (self.modal.kind != .none) {
        if (self.modal.reveal.to == 0) return;
        switch (vk) {
            c.VK_ESCAPE => return overlays.closeDialog(self),
            c.VK_TAB => return focusStep(self, .{ .direction = if (shift) .previous else .next }),
            c.VK_RETURN, c.VK_SPACE => {
                if (self.focus == .dialog_name) {
                    if (vk == c.VK_RETURN) activate(self, .dialog_accept);
                    return;
                }
                if (self.keyboard) |key| for (self.hits.items) |item| if (sameHit(item.hit, key)) return activate(self, key);
                return;
            },
            c.VK_F6, c.VK_PRIOR, c.VK_NEXT => return,
            else => {},
        }
    }
    if (vk == c.VK_ESCAPE) {
        if (nav.isOverlayOpen(&self.navigation)) activate(self, .dismiss_pane);
        self.keyboard = null;
        if (model.field(self, self.focus)) |field| field.set(self.before_edit.slice());
        overlays.focus(self, .none);
        self.dirty = true;
        return;
    }
    const direction: ui.input.Direction = if (shift) .previous else .next;
    if (vk == c.VK_TAB) return focusStep(self, .{ .direction = direction, .scope = if (nav.isOverlayOpen(&self.navigation)) .group else .tab });
    if (vk == c.VK_F6) {
        if (self.focus != .none) binding.commitField(self, self.focus);
        if (self.navigation.mode == .minimal and !nav.isOverlayOpen(&self.navigation)) activate(self, .hamburger);
        self.keyboard = .{ .nav = self.page };
        overlays.focus(self, .none);
        feedback.request(&self.sounds, .focus);
        self.dirty = true;
        return;
    }
    if (vk == c.VK_PRIOR or vk == c.VK_NEXT) {
        if (nav.isOverlayOpen(&self.navigation)) return;
        const target: ScrollTarget = .page;
        const bar = self.regions[@backingInt(target)].bar orelse return;
        _ = scrollBy(self, target, if (vk == c.VK_PRIOR) -bar.view.visible else bar.view.visible);
        return;
    }
    if (self.keyboard) |key| {
        if (self.focus == .none and (vk == c.VK_RETURN or vk == c.VK_SPACE)) {
            for (self.hits.items) |entry| {
                if (sameHit(entry.hit, key)) return activate(self, key);
            }
            return;
        }
        if (key == .nav or key == .nav_more) {
            const top = self.navigation.mode == .top;
            if (vk == (if (top) @as(usize, c.VK_LEFT) else c.VK_UP)) return focusStep(self, .{ .scope = .group, .direction = .previous });
            if (vk == (if (top) @as(usize, c.VK_RIGHT) else c.VK_DOWN)) return focusStep(self, .{ .scope = .group });
        }
        if (vk == c.VK_DOWN and key == .combo) return activate(self, key);
        if (key == .memory_slider and (vk == c.VK_LEFT or vk == c.VK_RIGHT)) {
            const n = self.instance_memory.toInt() orelse return;
            binding.saveOption(self, .{ .memory = if (vk == c.VK_LEFT) @max(512, n -| 512) else @min(65536, n +| 512) }) catch |err| report(self, .save_failed, err);
            return;
        }
    }
    if (vk == c.VK_RETURN) {
        if (self.focus != .none) {
            binding.commitField(self, self.focus);
            overlays.focus(self, .none);
            self.dirty = true;
        }
        if (self.page == .home and !nav.isOverlayOpen(&self.navigation)) {
            for (self.hits.items) |entry| if (entry.hit == .launch) return activate(self, .launch);
        }
        return;
    }
    if (vk == 0x56 and ctrl) {
        if (model.field(self, self.focus)) |field| @import("clipboard.zig").pasteInto(self.allocator, field) catch |err| report(self, if (err == error.TextTooLong) .input_too_long else .paste_failed, err);
        self.dirty = true;
        return;
    }

    const field = model.field(self, self.focus) orelse return;
    switch (vk) {
        c.VK_BACK => field.backspace(),
        c.VK_DELETE => field.deleteForward(),
        c.VK_LEFT => {
            field.caret = field.prevBoundary();
        },
        c.VK_RIGHT => {
            field.caret = field.nextBoundary();
        },
        c.VK_HOME => field.caret = 0,
        c.VK_END => field.caret = field.len,
        else => return,
    }
    self.dirty = true;
}

/// `unit` is one UTF-16 code unit from WM_CHAR, so CJK input (and anything
/// outside Latin-1, which is most of the world) reaches the buffer as UTF-8.
/// Surrogate pairs are held until their low half arrives.
fn onChar(self: *App, unit: u16) void {
    const field = model.field(self, self.focus) orelse return;
    field.insertCodeUnit(unit, &self.pending_high_surrogate);
    self.dirty = true;
}

fn onMouseWheel(self: *App, delta: i16) void {
    if (delta == 0 or nav.isOverlayOpen(&self.navigation)) return;
    if (self.modal.kind != .none) {
        const m = &self.modal;
        const limit = (if (m.kind == .broadcast) self.instances.len -| 1 else if (m.exchange.review) m.exchange.review_lines else m.selected.len) -| m.visible;
        m.first = if (delta > 0) m.first -| 3 else @min(limit, m.first + 3);
        self.dirty = true;
        return;
    }
    if (self.flyout != .none) {
        self.flyout_cursor = null;
        self.flyout_first = if (delta > 0) self.flyout_first -| 3 else self.flyout_first + 3;
        self.dirty = true;
        return;
    }
    if (self.regions[@backingInt(ScrollTarget.list)].viewport) |viewport| {
        if (viewport.contains(self.pointer.x, self.pointer.y)) {
            const rows: f32 = @floatFromInt(@max(1, @divTrunc(@as(i32, @intCast(@abs(delta))), 40)));
            if (scrollBy(self, .list, if (delta > 0) -rows else rows)) return;
        }
    }
    _ = scrollBy(self, .page, -@as(f32, @floatFromInt(delta)) * 0.8);
}
fn initApp(self: *App, allocator: std.mem.Allocator, options: Options) !void {
    const launcher_dir = try paths.launcherDataDirForSelf(allocator);
    errdefer allocator.free(launcher_dir);

    var logger = try logging.Logger.init(allocator, launcher_dir, .info);
    errdefer logger.deinit();

    const config_path = try config_mod.configPath(allocator, launcher_dir);
    errdefer allocator.free(config_path);
    var loaded = config_mod.load(allocator, config_path) catch |err| blk: {
        std.debug.print("config load failed: {s}\n", .{@errorName(err)});
        break :blk try config_mod.Config.defaults(allocator);
    };

    errdefer loaded.deinit(allocator);
    try profiles.includeSelected(allocator, &loaded.auth);
    if (options.username.len > 0) {
        const chosen = try allocator.dupe(u8, options.username);
        allocator.free(loaded.auth.selected_offline_username);
        loaded.auth.selected_offline_username = chosen;
        try profiles.includeSelected(allocator, &loaded.auth);
    }

    // settings.log / settings.log_level govern the launcher's own log only.
    logger.setMinLevel(@fromBackingInt(@min(@backingInt(loaded.settings.log_level), 3)));
    logger.disabled = !loaded.settings.log;

    // settings.dpi_awareness applies before the first window or device context
    // exists: an awareness context can only be set once per process.
    system.setProcessDpiAwareness(loaded.settings.dpi_awareness);

    var root_owned: ?[]const u8 = null;
    const root = if (options.root) |r| r else blk: {
        if (loaded.instances.selected.len > 0) break :blk loaded.instances.selected;
        if (loaded.instances.directories.len > 0) break :blk loaded.instances.directories[0];
        root_owned = try paths.defaultRoot(allocator);
        break :blk root_owned.?;
    };
    defer if (root_owned) |r| allocator.free(r);
    const dirs = try paths.GameDirs.init(allocator, root);

    self.* = App{
        .allocator = allocator,
        .dirs = dirs,
        .config = loaded,
        .config_path = config_path,
        .launcher_dir = launcher_dir,
        .logger = logger,
        .theme = Theme.init(switch (loaded.settings.theme) {
            .system => .system,
            .light => .light,
            .dark => .dark,
        }),
        .follow_accent = loaded.settings.follow_accent,
        .mirror_base = TextField.init(loaded.settings.mirror_base),
        .lang = overlays.resolveLang(loaded.properties.language),
        .motion_mode = if (system.prefersReducedMotion()) .reduced else .full,
        .log_level = @backingInt(loaded.settings.log_level),
        .version = TextField.init(options.version),
        .game_root = TextField.init(dirs.root),
        .memory = TextField.init("2048"),
        .instance_name = TextField.init(""),
        .instance_jvm = TextField.init(""),
        .jvm_args = TextField.init(loaded.jvm.custom_args),
    };
}

pub fn run(allocator: std.mem.Allocator, options: Options) !void {
    if (tray.wakeHidden()) return;
    const self = try allocator.create(App);
    errdefer allocator.destroy(self);
    try initApp(self, allocator, options);
    errdefer freeAppResources(self);

    var parallel_buf: [12]u8 = undefined;
    self.parallel_downloads.set(try std.mem.print(&parallel_buf, "{d}", .{self.config.settings.downloading_concurrent_threads}));
    try binding.resetMemoryField(self);
    try self.logger.addListener(.{ .ctx = self, .on_record = binding.onLogRecord });
    logging.global = &self.logger;
    binding.reloadVersions(self);
    // Instances are the unit of launching: every launch runs inside one, with
    // its own game directory, memory and Java settings.
    if (mcl.instances.Store.init(allocator, self.launcher_dir)) |store| {
        self.store = store;
        try binding.reloadInstances(self);
        if (options.version.len > 0) {
            for (self.instances, 0..) |item, i| {
                if (std.mem.eql(u8, item.version_id, options.version)) {
                    binding.bindInstance(self, i);
                    break;
                }
            }
        }
    } else |err| {
        self.logger.log(.warn, "instances", "初始化实例目录失败: {s}", .{@errorName(err)});
    }
    try binding.detectJava(self);

    // Own the toplevel ourselves: no redirection bitmap means the client area
    // is not a GDI surface, which is the precondition for handing it to
    // DirectComposition. DWM then draws real Mica behind our alpha surface.
    const window = try host.Window.create(
        tray.window_class,
        "EzMinecraftLauncher",
        @intFromFloat(App.design_width),
        @intFromFloat(App.design_height),
    );
    defer window.destroy();
    self.hwnd = window.hwnd;

    // Install the app window proc BEFORE the first WM_NCCALCSIZE: the custom
    // top bar claims the whole window rect as client area, and that decision
    // is only consulted when a frame change (or resize) re-sends the message.
    // Doing it after `resizeToDesignSize` would leave the system caption up.
    host.installWindowProc(&windowProc);
    c.SetLastError(c.NO_ERROR);
    if (c.SetWindowLongPtrW(window.hwnd, c.GWLP_USERDATA, @bitCast(@intFromPtr(self))) == 0 and c.GetLastError() != c.NO_ERROR) return error.WindowStateFailed;
    defer _ = c.SetWindowLongPtrW(window.hwnd, c.GWLP_USERDATA, 0);

    self.mica = system.applyBackdrop(self.hwnd, .mica);
    system.setCorners(self.hwnd, .round);
    overlays.refreshTheme(self);

    // Create only the final, DPI-sized swapchain. WM_SIZE can arrive synchronously.
    resizeToDesignSize(self.hwnd);
    try createSurface(self);
    window.show();
    self.logger.log(.info, "app", "D3D11 {s}，DPI={d} scale={d:.2}", .{
        @tagName(self.composition.driver),
        draw.windowDpi(self.hwnd),
        1 / tokens.physicalPixel(draw.windowDpi(self.hwnd)),
    });

    self.logger.log(.info, "app", "界面已启动，配置目录 {s}", .{self.launcher_dir});
    _ = c.SetFocus(self.hwnd);
    window.requestRedraw();

    while (host.pump()) {
        const timeout = tick(self);
        if (timeout == std.math.maxInt(u32)) {
            var message: c.MSG = undefined;
            const result = c.GetMessageW(&message, null, 0, 0);
            if (result <= 0) {
                if (result < 0) self.logger.log(.err, "app", "GetMessageW: {d}", .{c.GetLastError()});
                break;
            }
            _ = c.TranslateMessage(&message);
            _ = c.DispatchMessageW(&message);
        } else if (timeout != 0) host.waitForInput(timeout) catch |err| {
            self.logger.log(.err, "app", "等待窗口消息失败: {s}", .{@errorName(err)});
            break;
        };
    }
    tray.remove(&self.visibility, self.hwnd);
    external.deinit(self);
    files.deinit(self);
    debug_page.shutdown(self);
    logSoundFailure(self, feedback.deinit(&self.sounds, mcl.io.get()));
    if (self.running) self.progress.requestCancel();
    if (self.java_worker != null) self.java_download.cancel_requested.store(true, .release);
    if (self.mft_worker != null) self.mft_search.cancel_requested.store(true, .release);
    // The worker detaches the running Java child on cancellation before returning.
    if (self.worker) |thread| thread.join();
    if (self.java_worker) |thread| thread.join();
    shutdown(self);
    allocator.destroy(self);
}
fn windowProc(hwnd: c.HWND, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.c) c.LRESULT {
    const address = c.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
    if (address == 0) return c.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *App = @ptrFromInt(@as(usize, @bitCast(address)));

    if (msg != 0 and msg == self.visibility.taskbar_created) {
        tray.readd(&self.visibility, hwnd);
        return 0;
    }
    switch (msg) {
        external.message => {
            self.scan_ready = true;
            return 0;
        },
        files.message => {
            files.finish(self);
            self.dirty = true;
            return 0;
        },
        tray.wake => {
            tray.restore(&self.visibility, hwnd);
            return 1;
        },
        tray.callback => {
            if (self.visibility.mode != .tray or wparam != 1) return 0;
            const action: tray.Command = switch (lparam) {
                c.WM_LBUTTONUP => .open,
                c.WM_RBUTTONUP => tray.menu(hwnd, .{ l10n.text(self.lang, .tray_restore), l10n.text(self.lang, .tray_logs), l10n.text(self.lang, .tray_exit) }),
                else => .none,
            };
            switch (action) {
                .none => {},
                .open, .logs => {
                    tray.restore(&self.visibility, hwnd);
                    if (action == .logs and self.modal.kind == .none) navigate(self, .logs, .forward);
                },
                .exit => c.PostQuitMessage(0),
            }
            return 0;
        },
        // The custom top bar replaces the system caption: WM_NCCALCSIZE keeps
        // the whole window rect as client area (inset when maximized so the
        // off-screen resize frame does not clip content), and WM_NCHITTEST
        // re-adds the resize borders and the drag region by hand.
        c.WM_GETMINMAXINFO => {
            const limits: *c.MINMAXINFO = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const u = 1 / tokens.physicalPixel(draw.windowDpi(hwnd));
            limits.ptMinTrackSize = .{ .x = @intFromFloat(400 * u), .y = @intFromFloat(360 * u) };
            return 0;
        },
        c.WM_NCCALCSIZE => {
            if (wparam != 0) {
                if (c.IsZoomed(hwnd) != 0) {
                    const dpi = draw.windowDpi(hwnd);
                    const inset = system.frameExtent(dpi);
                    const rect: *c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
                    rect.left += inset;
                    rect.top += inset;
                    rect.right -= inset;
                    rect.bottom -= inset;
                }
                return 0;
            }
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_NCHITTEST => {
            if (c.IsIconic(hwnd) != 0) return c.HTCLIENT;
            const x = lowordSigned(lparam);
            const y = hiwordSigned(lparam);
            var window_rect: c.RECT = undefined;
            if (c.GetWindowRect(hwnd, &window_rect) == 0) return c.HTCLIENT;
            const maximized = c.IsZoomed(hwnd) != 0;
            if (!maximized) {
                const dpi = draw.windowDpi(hwnd);
                const border: c_int = system.frameExtent(dpi);
                const on_left = x < window_rect.left + border;
                const on_right = x >= window_rect.right - border;
                const on_top = y < window_rect.top + border;
                const on_bottom = y >= window_rect.bottom - border;
                if (on_top and on_left) return c.HTTOPLEFT;
                if (on_top and on_right) return c.HTTOPRIGHT;
                if (on_bottom and on_left) return c.HTBOTTOMLEFT;
                if (on_bottom and on_right) return c.HTBOTTOMRIGHT;
                if (on_left) return c.HTLEFT;
                if (on_right) return c.HTRIGHT;
                if (on_top) return c.HTTOP;
                if (on_bottom) return c.HTBOTTOM;
            }

            var pt: c.POINT = .{ .x = x, .y = y };
            _ = c.ScreenToClient(hwnd, &pt);
            const top_h: i32 = @intFromFloat(title_bar.height * self.scale);
            if (pt.y < top_h) {
                // Interactive chrome keeps clicks; everything else drags.
                const hit = hitTest(self, @floatFromInt(pt.x), @floatFromInt(pt.y));
                if (hit == null) return c.HTCAPTION;
            }
            return c.HTCLIENT;
        },
        c.WM_NCLBUTTONDBLCLK => {
            // Double-click the drag region toggles maximize, like a real
            // caption. `HTCAPTION` arrives in wparam.
            if (wparam == c.HTCAPTION) {
                if (c.IsZoomed(hwnd) != 0) {
                    _ = c.ShowWindow(hwnd, c.SW_RESTORE);
                } else {
                    _ = c.ShowWindow(hwnd, c.SW_MAXIMIZE);
                }
                return 0;
            }
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_ACTIVATE => {
            const active = loword(@bitCast(wparam)) != 0;
            if (self.active != active) {
                self.active = active;
                self.dirty = true;
            }
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_PAINT => {
            var ps: c.PAINTSTRUCT = undefined;
            _ = c.BeginPaint(hwnd, &ps);
            defer _ = c.EndPaint(hwnd, &ps);
            if (self.has_renderer) paint(self) catch |err| recoverSurface(self, err);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => {
            releaseScrollDrag(self);
            self.hover_tip = null;
            self.flyout = .none;
            self.hot = null;
            self.maximized = c.IsZoomed(hwnd) != 0;
            if (wparam == c.SIZE_MINIMIZED) {
                self.minimized = true;
            } else {
                self.minimized = false;
                syncSurfaceSize(self);
                self.dirty = true;
            }
            return 0;
        },
        c.WM_MOUSEMOVE => {
            self.pointer = mousePoint(lparam);
            if (self.slider_drag) |rect| {
                previewMemory(self, rect);
                return 0;
            }
            if (self.scroll_drag) |drag| {
                setScrollOffset(self, drag.target, frame.dragOffset(drag.grab, self.pointer.y));
                return 0;
            }
            const hit = hitTest(self, self.pointer.x, self.pointer.y);
            if (!sameHit(hit, self.hot)) {
                self.hot = hit;
                self.hover_tip = null;
                if (hit) |target| {
                    var track = c.TRACKMOUSEEVENT{
                        .cbSize = @sizeOf(c.TRACKMOUSEEVENT),
                        .dwFlags = if (target == .nav or target == .nav_more) c.TME_LEAVE | c.TME_HOVER else c.TME_LEAVE,
                        .hwndTrack = hwnd,
                        .dwHoverTime = c.HOVER_DEFAULT,
                    };
                    if (c.TrackMouseEvent(&track) == 0) self.logger.log(.warn, "ui", "无法跟踪鼠标离开: {d}", .{c.GetLastError()});
                }
                self.dirty = true;
            }
            return 0;
        },
        c.WM_MOUSEHOVER => {
            const point = mousePoint(lparam);
            const hit = hitTest(self, point.x, point.y) orelse return 0;
            if ((hit == .nav or hit == .nav_more) and sameHit(self.hot, hit) and self.pressed == null) {
                self.hover_tip = hit;
                self.dirty = true;
            }
            return 0;
        },
        c.WM_MOUSELEAVE => {
            self.hover_tip = null;
            self.hot = null;
            self.pointer = .{ .x = -1, .y = -1 };
            if (self.scroll_drag == null and self.slider_drag == null) self.pressed = null;
            if (self.gear == .pressed) self.gear = .idle;
            self.dirty = true;
            return 0;
        },
        c.WM_RBUTTONUP => {
            const pt = mousePoint(lparam);
            const option = model.findCard(self, pt) orelse return 0;
            if (self.focus != .none) binding.commitField(self, self.focus);
            self.option = option;
            overlays.openMenu(self, .option_menu, layout_mod.box(pt.x, pt.y, 0, 0));
            return 0;
        },
        c.WM_LBUTTONDOWN => {
            self.hover_tip = null;
            _ = c.SetFocus(hwnd);
            self.keyboard = null;
            self.pointer = mousePoint(lparam);
            if (hitTest(self, self.pointer.x, self.pointer.y)) |hit| {
                const keep_editing = (hit == .confirm_name and self.focus == .instance_name) or
                    (hit == .pane and self.focus == .dialog_name);
                if (!keep_editing and self.focus != .none and (hit != .field or self.focus != hit.field)) {
                    binding.commitField(self, self.focus);
                    overlays.focus(self, .none);
                }
                self.pressed = hit;
                ctl.trackInteraction(self, &self.press, hit, nowMs(), anim.fast_ms);
                switch (hit) {
                    .nav => |page| {
                        if (page == footer_page) self.gear = .{ .pressed = nowMs() };
                    },
                    .scroll_bar => |target| {
                        self.pressed = null;
                        const bar = self.regions[@backingInt(target)].bar orelse return 0;
                        switch (frame.pressBar(bar, self.pointer.y)) {
                            .page => |offset| setScrollOffset(self, target, offset),
                            .grab => |grab| {
                                _ = c.SetCapture(hwnd);
                                if (c.GetCapture() == hwnd) self.scroll_drag = .{ .target = target, .grab = grab };
                            },
                        }
                    },
                    .field => activate(self, hit),
                    .memory_slider => {
                        const rect = hitBounds(self, hit) orelse return 0;
                        _ = c.SetCapture(hwnd);
                        self.slider_drag = rect;
                        previewMemory(self, rect);
                    },
                    else => {},
                }
            } else {
                self.pressed = null;
                if (self.focus != .none) binding.commitField(self, self.focus);
                overlays.focus(self, .none);
                if (self.flyout != .none) {
                    overlays.closeMenu(self);
                }
            }
            self.dirty = true;
            return 0;
        },
        c.WM_CAPTURECHANGED, c.WM_CANCELMODE => {
            if (self.slider_drag != null) {
                self.slider_drag = null;
                binding.bindInstance(self, self.selected_instance);
            }
            releaseScrollDrag(self);
            self.pressed = null;
            if (self.gear == .pressed) self.gear = .idle;
            self.dirty = true;
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        c.WM_LBUTTONUP => {
            self.pointer = mousePoint(lparam);
            if (self.slider_drag) |rect| {
                previewMemory(self, rect);
                self.slider_drag = null;
                self.pressed = null;
                if (c.GetCapture() == hwnd) _ = c.ReleaseCapture();
                binding.commitField(self, .instance_memory);
                return 0;
            }
            if (self.scroll_drag) |drag| {
                setScrollOffset(self, drag.target, frame.dragOffset(drag.grab, self.pointer.y));
                releaseScrollDrag(self);
                return 0;
            }
            const hit = hitTest(self, self.pointer.x, self.pointer.y);
            if (self.pressed) |pressed| {
                if (hit != null and sameHit(hit, pressed)) {
                    switch (pressed) {
                        .field => {},
                        else => activate(self, pressed),
                    }
                } else if (self.focus != .none) {
                    binding.commitField(self, self.focus);
                }
            }
            // Released without activating: PressedToNormal snaps the gear back.
            if (self.gear == .pressed) self.gear = .idle;
            self.pressed = null;
            self.dirty = true;
            return 0;
        },
        c.WM_MOUSEWHEEL => {
            const signed: i16 = @bitCast(@as(u16, @truncate(wparam >> 16)));
            var point = c.POINT{ .x = lowordSigned(lparam), .y = hiwordSigned(lparam) };
            if (c.ScreenToClient(hwnd, &point) != 0) self.pointer = .{ .x = @floatFromInt(point.x), .y = @floatFromInt(point.y) };
            onMouseWheel(self, signed);
            return 0;
        },
        c.WM_KEYDOWN => {
            if (self.hover_tip != null) self.dirty = true;
            self.hover_tip = null;
            onKeyDown(self, wparam);
            return 0;
        },
        c.WM_SYSKEYDOWN => {
            if (wparam == c.VK_LEFT and (lparam & (1 << 29)) != 0) {
                if (self.modal.kind != .none) overlays.closeDialog(self) else if (self.flyout != .none) overlays.closeMenu(self) else if (nav.isOverlayOpen(&self.navigation)) activate(self, .dismiss_pane) else activate(self, .back);
                return 0;
            }
            // The window has no WS_SYSMENU, so Windows no longer translates
            // Alt+F4 into a close; do it here instead.
            if (wparam == c.VK_F4 and (@as(u16, @bitCast(c.GetAsyncKeyState(c.VK_MENU))) & 0x8000) != 0) {
                _ = c.DestroyWindow(hwnd);
                return 0;
            }
        },
        c.WM_CHAR => {
            onChar(self, @truncate(wparam));
            return 0;
        },
        c.WM_SETFOCUS => {
            self.caret_on = true;
            self.caret_at_ms = nowMs();
            self.dirty = true;
            return 0;
        },
        c.WM_SETTINGCHANGE => {
            // "ImmersiveColorSet" fires when the user flips light/dark.
            overlays.refreshTheme(self);
            self.motion_mode = if (system.prefersReducedMotion()) .reduced else .full;
            self.dirty = true;
            return 0;
        },
        c.WM_DWMCOLORIZATIONCOLORCHANGED => {
            // The user changed (or toggled auto) the accent colour: re-read the
            // registry palette and repaint so buttons/rings follow along.
            overlays.refreshTheme(self);
            self.dirty = true;
            return 0;
        },
        c.WM_DPICHANGED => {
            const suggested: *const c.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            _ = c.SetWindowPos(
                hwnd,
                null,
                suggested.left,
                suggested.top,
                suggested.right - suggested.left,
                suggested.bottom - suggested.top,
                c.SWP_NOZORDER | c.SWP_NOACTIVATE,
            );
            syncSurfaceSize(self);
            self.dirty = true;
            return 0;
        },
        c.WM_CLOSE => {
            // DefWindowProcW would destroy the window and leave the pump
            // spinning on a dead HWND, so ask the loop to stop instead; `run`
            // owns teardown once `pump` returns.
            c.PostQuitMessage(0);
            return 0;
        },
        c.WM_NCDESTROY => {
            _ = c.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            c.PostQuitMessage(0);
            return c.DefWindowProcW(hwnd, msg, wparam, lparam);
        },
        else => {},
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

fn loword(value: c.LPARAM) u16 {
    return @truncate(@as(usize, @bitCast(value)));
}

fn mousePoint(value: c.LPARAM) draw.Point {
    return .{ .x = @floatFromInt(lowordSigned(value)), .y = @floatFromInt(hiwordSigned(value)) };
}

/// Screen coordinates in `WM_NCHITTEST` are signed and can be negative on a
/// monitor left of / above the primary one, so they must be sign-extended.
fn lowordSigned(value: c.LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(value))))));
}

fn hiwordSigned(value: c.LPARAM) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(value)) >> 16))));
}

fn hitBounds(app: *const App, hit: Hit) ?Rect {
    for (app.hits.items) |item| if (sameHit(item.hit, hit)) return item.rect;
    return null;
}

fn previewMemory(app: *App, rect: Rect) void {
    const fraction = std.math.clamp((app.pointer.x - rect.x) / @max(1, rect.w), 0, 1);
    const mb = (@as(u32, @intFromFloat(@round(fraction * model.RamSlider.steps))) + 1) * model.RamSlider.step_mb;
    var buf: [12]u8 = undefined;
    app.instance_memory.set(std.mem.print(&buf, "{d}", .{mb}) catch return);
    app.dirty = true;
}

fn choose(app: *App, i: usize) void {
    const more = app.flyout == .nav_more;
    defer if (app.page == .instances and app.manage.index >= 2) files.refresh(app);
    if (overlays.choose(app, i)) |page| {
        if (page == .versions and !more) {
            app.download = .{};
            app.scrolls[@backingInt(Page.versions)].offset = 0;
        }
        navigate(app, page, .forward);
    }
}

fn switchTab(app: *App, selector: *model.Selector, index: usize) void {
    if (selector.index == index) return;
    selector.from = selector.index;
    selector.index = index;
    selector.slide.set(0);
    model.transition(app, &selector.slide, nowMs(), 1, anim.fast_ms);
    app.scrolls[@backingInt(app.page)].offset = 0;
}

fn activate(app: *App, hit: Hit) void {
    if (app.modal.kind != .none) {
        if (app.modal.reveal.to == 0) return;
        switch (hit) {
            .dialog_accept, .dialog_close, .dialog_copy, .target_check, .filter => {},
            .field => |field| if (field != .dialog_name) return,
            else => return,
        }
    }
    app.dirty = true;
    switch (hit) {
        .pane, .card, .scroll_bar, .memory_slider => return,
        .cap_min, .cap_max, .cap_close, .back, .hamburger, .dismiss_pane, .dismiss, .field, .combo, .flyout_option, .nav_more => {},
        else => feedback.request(&app.sounds, .invoke),
    }
    switch (hit) {
        .pane, .card, .scroll_bar, .memory_slider => {},
        .cap_min => _ = c.ShowWindow(app.hwnd, c.SW_MINIMIZE),
        .cap_max => _ = c.ShowWindow(app.hwnd, if (c.IsZoomed(app.hwnd) != 0) c.SW_RESTORE else c.SW_MAXIMIZE),
        .cap_close => c.PostQuitMessage(0),
        .back => {
            const last = app.history.pop() orelse return;
            feedback.request(&app.sounds, .go_back);
            navigate(app, last, .back);
        },
        .hamburger, .dismiss_pane => {
            if (hit == .dismiss_pane and !nav.isOverlayOpen(&app.navigation)) return;
            overlays.focus(app, .none);
            nav.toggle(&app.navigation, nowMs(), app.motion_mode);
            feedback.request(&app.sounds, if (app.navigation.expansion.to == 1) .show else .hide);
        },
        .nav => |page| navigate(app, page, .forward),
        .nav_more => overlays.openMenu(app, .nav_more, app.more_rect orelse return),
        .combo => |kind| overlays.openMenu(app, kind, hitBounds(app, hit) orelse return),
        .flyout_option => |i| choose(app, i),
        .dismiss => overlays.closeMenu(app),
        .dismiss_info => app.notice = null,
        .field => |focus| {
            overlays.focus(app, focus);
            if (model.field(app, focus)) |field| field.caret = field.len;
        },
        .manage_tab => |index| {
            switchTab(app, &app.manage, index);
            files.refresh(app);
        },
        .download_tab => |index| {
            switchTab(app, &app.download, index);
            if (index == 0 and !app.manifest_requested) binding.fetchVersions(app);
        },
        .category => |kind| {
            app.filter = kind;
            app.scrolls[@backingInt(Page.versions)].offset = 0;
        },
        .get_version => {
            app.download = .{};
            app.scrolls[@backingInt(Page.versions)].offset = 0;
            navigate(app, .versions, .forward);
            if (!app.manifest_requested) binding.fetchVersions(app);
        },
        .refresh => {
            if (app.running_install) return notify(app, .processing, .info);
            binding.reloadVersions(app);
            binding.bindInstance(app, app.selected_instance);
            binding.fetchVersions(app);
        },
        .latest => {
            if (app.running) return notify(app, .processing, .info);
            if (!catalog.busy(&app.catalog) and catalog.latestRelease(&app.catalog) != null) return showLatest(app);
            app.latest_requested = true;
            binding.fetchVersions(app);
        },
        .install => |i| openDialog(app, .{ .install = i }),
        .version_new_instance => |i| openDialog(app, .{ .create = i }),
        .instance_new => {
            if (app.version_ids.items.len == 0) return activate(app, .get_version);
            for (app.version_ids.items, 0..) |id, i| {
                if (std.mem.eql(u8, id, app.version.slice())) return openDialog(app, .{ .create = i });
            }
            openDialog(app, .{ .create = 0 });
        },
        .version_folder => |i| {
            if (i >= app.version_ids.items.len) return;
            const dir = app.dirs.versionDir(app.version_ids.items[i]) catch |err| return report(app, .open_failed, err);
            defer app.dirs.allocator.free(dir);
            if (!system.openPath(dir)) report(app, .open_failed, error.OpenFailed);
        },
        .folder => |folder| binding.openFolder(app, folder) catch |err| report(app, .open_failed, err),
        .instance_check => binding.saveOption(app, .{ .assets = !(model.selected(app) orelse return).check_assets }) catch |err| report(app, .save_failed, err),
        .confirm_name => {
            if (app.focus == .instance_name) binding.commitField(app, .instance_name);
            overlays.focus(app, .none);
        },
        .copy => |option| openDialog(app, .{ .broadcast = option }),
        .launch, .instance_verify, .version_launch, .version_verify => {
            if (files.writing(app)) return notify(app, .processing, .info);
            binding.startLaunch(app, switch (hit) {
                .launch => .play,
                .instance_verify => .verify,
                .version_launch => |i| .{ .local_play = i },
                .version_verify => |i| .{ .local_verify = i },
                else => unreachable, // Only the four launch commands enter this branch.
            }) catch |err| return report(app, switch (err) {
                error.MissingExternalFolder => .link_missing,
                error.NoAccount => .need_account,
                error.NoInstance, error.NoVersion => .need_version,
                error.NoCompatibleJava => {
                    if (app.java_worker != null) return notify(app, .processing, .info);
                    const id = if (hit == .version_launch) app.version_ids.items[hit.version_launch] else app.version.slice();
                    return openDialog(app, .{ .runtime = .init(id) });
                },
                error.NoJava => .need_java,
                error.Busy => .processing,
                else => .start_failed,
            }, err);
            if (app.running) navigate(app, .home, .forward);
        },
        .cancel => if (app.game_pid != 0) binding.terminateGame(app) else app.progress.requestCancel(),
        .check_assets => {
            app.config.launch.check_resources = !app.config.launch.check_resources;
            binding.saveConfig(app);
        },
        .element_sound => {
            app.config.settings.element_sound = !app.config.settings.element_sound;
            binding.saveConfig(app);
        },
        .system_accent => {
            app.follow_accent = !app.follow_accent;
            app.config.settings.follow_accent = app.follow_accent;
            binding.saveConfig(app);
            overlays.refreshTheme(app);
        },
        .defaults => {
            app.defaults_open = !app.defaults_open;
            if (app.defaults_open) binding.ensureRuntimes(app);
        },
        .refind_java => {
            binding.refreshJava(app) catch |err| return report(app, .java_unavailable, err);
            if (app.page == .instances) {
                const index = mcl.java.bestIndex(app.runtimes, app.java_req_major) orelse
                    return openDialog(app, .{ .runtime = .init(app.version.slice()) });
                binding.saveOption(app, .{ .java = app.runtimes[index].path }) catch |err| return report(app, .save_failed, err);
            } else if (app.java_major == 0) return notify(app, .java_unavailable, .warning);
            notify(app, .java_scanned, .success);
        },
        .java_download => binding.startJavaDownload(app, app.version.slice()) catch |err| report(app, .java_unavailable, err),
        .java_mft_search => if (binding.mftSearchBusy(app)) binding.requestMftSearchCancel(app) else if (app.mft_worker == null) binding.startMftSearch(app),
        .export_diag => {
            binding.exportDiagnostics(app) catch |err| return report(app, .export_failed, err);
            notify(app, .exported, .success);
        },
        .log_filter => |level| {
            app.log_filter = level;
            app.log_scroll = 0;
        },
        .log_clear => {
            const ring = app.log_ring orelse return;
            ring.mutex.lock();
            defer ring.mutex.unlock();
            ring.head = 0;
            ring.count = 0;
            app.log_scroll = 0;
        },
        .log_copy => {
            binding.exportLogs(app, .clipboard) catch |err| return report(app, .copy_failed, err);
            notify(app, .copied, .success);
        },
        .log_export => {
            binding.exportLogs(app, .file) catch |err| return report(app, .export_failed, err);
            notify(app, .log_saved, .success);
        },
        .log_autoscroll => app.log_autoscroll = !app.log_autoscroll,
        .add_account => openDialog(app, .add_account),
        .rename_account => |i| openDialog(app, .{ .rename_account = i }),
        .delete_account => |i| openDialog(app, .{ .delete_account = i }),
        .dialog_accept => {
            if (app.modal.kind == .delete_instance and files.writing(app)) return notify(app, .processing, .info);
            const changing = app.modal.kind == .delete_instance or app.modal.kind == .create;
            if (overlays.accept(app)) |page| navigate(app, page, .forward);
            if (changing and app.modal.reveal.to == 0) files.refresh(app);
        },
        .dialog_close => overlays.closeDialog(app),
        .dialog_copy => {
            if (app.modal.kind != .broadcast) return;
            binding.copyOption(app, app.modal.kind.broadcast) catch |err| return report(app, .copy_failed, err);
            overlays.closeDialog(app);
            notify(app, .copied, .success);
        },
        .target_check => |index| {
            if (index >= app.modal.selected.len or (app.modal.kind == .broadcast and index == app.selected_instance)) return;
            app.modal.selected[index] = !app.modal.selected[index];
            app.modal.filter = null;
            app.modal.issue = null;
        },
        .filter => |filter| overlays.selectTargets(app, filter),
        .external_version => external.changeVersion(app),
        .import_folder => if (!app.running) external.importFolder(app),
        .files => |action| files.activate(app, action),
        .diagnostic => |kind| debug_page.start(app, kind),
        .forward_log => {
            app.config.settings.forward_log = !app.config.settings.forward_log;
            binding.saveConfig(app);
        },
        .select_account => |index| profiles.saveAccount(app.allocator, &app.config, app.config_path, .{ .select = index }) catch |err| report(app, .save_failed, err),
    }
}

test "broadcast locks navigation, filters actual versions and updates only selected instances on disk" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try temp.dir.realPath(std.testing.io, &buffer)];
    var store = try mcl.instances.Store.init(gpa, dir);
    defer store.deinit();
    var dirs = try paths.GameDirs.init(gpa, dir);
    defer dirs.deinit();
    const path = try config_mod.configPath(gpa, dir);
    defer gpa.free(path);
    var app: App = .{
        .allocator = gpa,
        .dirs = dirs,
        .store = store,
        .config = .{},
        .config_path = path,
        .launcher_dir = dir,
        .logger = .{ .allocator = gpa, .dir = "", .path = "", .disabled = true },
        .theme = theme_mod.resolve(.dark, .dark, tokens.Accent.fromBase(tokens.default_accent)),
        .page = .instances,
        .motion_mode = .reduced,
        .version = .{},
        .game_root = .{},
        .memory = .{},
        .instance_name = .{},
        .instance_jvm = .{},
        .jvm_args = .{},
    };
    defer app.config.deinit(gpa);
    defer gpa.free(app.modal.selected);
    defer mcl.instances.Store.freeList(gpa, app.instances);
    defer app.history.deinit(gpa);
    try binding.createInstance(&app, "Unrelated", "26.2");
    try binding.createInstance(&app, "Target", "26.3");
    try binding.createInstance(&app, "Source", "26.3");
    try binding.saveOption(&app, .{ .memory = 6144 });
    activate(&app, .{ .copy = .memory });
    activate(&app, .{ .nav = .accounts });
    try std.testing.expectEqual(Page.instances, app.page);
    activate(&app, .{ .filter = .all });
    try std.testing.expectEqual(@as(usize, 2), model.selectedCount(&app.modal));
    activate(&app, .{ .filter = .version });
    try std.testing.expectEqual(@as(usize, 1), model.selectedCount(&app.modal));
    try std.testing.expect(!app.modal.selected[app.selected_instance]);
    activate(&app, .dialog_accept);
    try std.testing.expectEqual(@as(f32, 0), app.modal.reveal.to);
    overlays.releaseDialog(&app);
    const loaded = try store.list(gpa);
    defer mcl.instances.Store.freeList(gpa, loaded);
    try std.testing.expectEqual(@as(usize, 3), loaded.len);
    for (loaded) |instance| {
        try std.testing.expectEqual(if (std.mem.eql(u8, instance.name, "Unrelated")) @as(u32, 0) else 6144, instance.memory_mb);
    }
}

test "Back retraces page changes from navigation and shortcuts, skipping repeated selections" {
    const gpa = std.testing.allocator;
    var app: App = .{ .allocator = gpa, .config = .{}, .dirs = undefined, .logger = .{ .allocator = gpa, .dir = "", .path = "", .disabled = true }, .theme = theme_mod.resolve(.light, .light, tokens.Accent.fromBase(tokens.default_accent)), .motion_mode = .reduced, .version = .{}, .game_root = .{}, .memory = .{}, .instance_name = .{}, .instance_jvm = .{}, .jvm_args = .{} };
    defer app.history.deinit(gpa);
    activate(&app, .{ .nav = .instances });
    activate(&app, .{ .nav = .settings });
    activate(&app, .{ .nav = .settings });
    try std.testing.expectEqualSlices(Page, &.{ .home, .instances }, app.history.items);
    activate(&app, .back);
    try std.testing.expectEqual(Page.instances, app.page);
    activate(&app, .back);
    try std.testing.expectEqual(Page.home, app.page);

    overlays.openMenu(&app, .account, layout_mod.box(10, 100, 180, 32));
    activate(&app, .{ .flyout_option = 0 });
    try std.testing.expectEqual(Page.accounts, app.page);
    try std.testing.expectEqualSlices(Page, &.{.home}, app.history.items);
    activate(&app, .{ .nav = .about });
    activate(&app, .back);
    try std.testing.expectEqual(Page.accounts, app.page);
    activate(&app, .back);
    try std.testing.expectEqual(Page.home, app.page);
    try std.testing.expectEqual(0, app.history.items.len);
    activate(&app, .back);
    try std.testing.expectEqual(Page.home, app.page);
}

test "Java auto detection selects the lowest compatible major, even in a mixed MFT list" {
    const found = [_]mcl.java.Runtime{
        .{ .major = 27, .path = "JDK27" },
        .{ .major = 21, .path = "JDK21" },
        .{ .major = 25, .path = "JDK25" },
    };
    try std.testing.expectEqual(@as(?usize, 2), mcl.java.bestIndex(&found, 25));
    try std.testing.expectEqual(@as(?usize, 1), mcl.java.bestIndex(&found, 17));
    try std.testing.expectEqual(@as(?usize, null), mcl.java.bestIndex(&found, 28));
}

test "switching between a legacy and a current instance reselects Java without pinning it" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try mcl.io_fs.Dir.fromRaw(temp.dir).realpathAlloc(gpa, ".");
    defer gpa.free(root);
    var items = [_]mcl.instances.Instance{
        .{ .id = "legacy", .name = "Legacy", .version_id = "1.6.4" },
        .{ .id = "current", .name = "Current", .version_id = "26.4" },
    };
    var runtimes = [_]mcl.java.Runtime{
        .{ .major = 26, .path = "JDK26" },
        .{ .major = 8, .path = "JDK8" },
        .{ .major = 25, .path = "JDK25" },
    };
    var app: App = .{
        .allocator = gpa,
        .config = .{},
        .dirs = try paths.GameDirs.init(gpa, root),
        .instances = &items,
        .runtimes = &runtimes,
        .runtimes_loaded = true,
        .logger = .{ .allocator = gpa, .dir = "", .path = "", .disabled = true },
        .theme = theme_mod.resolve(.dark, .dark, tokens.Accent.fromBase(tokens.default_accent)),
        .version = .{},
        .game_root = .{},
        .memory = .{},
        .instance_name = .{},
        .instance_jvm = .{},
        .jvm_args = .{},
    };
    defer app.dirs.deinit();
    defer gpa.free(app.java_line);
    for ([_][]const u8{
        \\{"id":"1.6.4","type":"release","mainClass":"Main"}
        ,
        \\{"id":"26.4","type":"release","mainClass":"Main","javaVersion":{"majorVersion":25,"component":"java-runtime-epsilon"}}
        ,
    }) |json| {
        const installed = try mcl.version_manifest.installVersionFromBody(gpa, &app.dirs, json, null);
        defer gpa.free(installed.id);
    }
    for ([_]usize{ 0, 1, 0 }, [_]u32{ 8, 25, 8 }) |index, major| {
        binding.bindInstance(&app, index);
        try std.testing.expectEqual(major, app.java_major);
        try std.testing.expect(app.config.jvm.auto and app.config.jvm.selected.len == 0);
    }
}

test "missing accounts and local cores stay on Play without starting a worker" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try temp.dir.realPath(std.testing.io, &buffer)];
    var items = [_]mcl.instances.Instance{.{ .id = "one", .name = "One", .version_id = "26.3" }};
    var app: App = .{
        .allocator = gpa,
        .config = .{},
        .dirs = try paths.GameDirs.init(gpa, root),
        .instances = &items,
        .logger = .{ .allocator = gpa, .dir = "", .path = "", .disabled = true },
        .theme = theme_mod.resolve(.dark, .dark, tokens.Accent.fromBase(tokens.default_accent)),
        .version = .{},
        .game_root = .{},
        .memory = .{},
        .instance_name = .{},
        .instance_jvm = .{},
        .jvm_args = .{},
    };
    defer app.dirs.deinit();
    try std.testing.expectError(error.NoAccount, binding.startLaunch(&app, .play));
    try std.testing.expectError(error.NoVersion, binding.startLaunch(&app, .verify));
    try std.testing.expectError(error.NoVersion, binding.startLaunch(&app, .{ .local_play = 0 }));
    try std.testing.expect(app.worker == null and !app.running);
}
