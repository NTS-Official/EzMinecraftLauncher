//! Bind Fluent primitives to typed launcher actions. All layout is in physical pixels.
const std = @import("std");
const ui = @import("fluent");
const model = @import("model.zig");
const layout = @import("layout.zig");
const l10n = @import("l10n.zig");
const App = model.App;
const Hit = model.Hit;
const draw = ui.draw;
const widgets = ui.widgets;
const Rect = draw.Rect;
const type_ramp = ui.tokens.typography;
const same = model.sameHit;
const color = ui.theme.color;
const box = layout.box;

pub fn pushHit(app: *App, rect: Rect, hit: Hit) void {
    if (app.hit_suppressed or rect.w <= 0 or rect.h <= 0) return;
    const stop: ui.input.Stop = switch (hit) {
        .nav => |page| if (page == app.page) .selected else .group,
        .nav_more => .group,
        .cap_min, .cap_max, .cap_close, .dismiss, .dismiss_pane, .scroll_bar, .pane, .flyout_option, .card => .skip,
        else => .normal,
    };
    app.hits.append(app.allocator, .{ .rect = rect, .hit = hit, .stop = stop, .clip = if (app.hit_clip) |clip| .{ .rect = clip } else null }) catch |err| {
        app.logger.log(.err, "ui", "无法登记控件: {s}", .{@errorName(err)});
        return;
    };
    if (stop == .normal and same(app.keyboard, hit) and app.focus == .none and app.flyout == .none) widgets.focusRing(&app.renderer, &app.theme, rect, ui.tokens.radii.control * app.scale);
}

pub fn trackInteraction(app: *const App, motion: *model.Motion, target: ?Hit, now: i64, release_ms: i64) void {
    if (same(motion.current, target)) return;
    const current = motion.value.value(now);
    const resume_from = if (same(motion.previous, target)) motion.fade.value(now) else 0;
    motion.previous = motion.current;
    motion.current = target;
    motion.fade.set(current);
    model.transition(app, &motion.fade, now, 0, release_ms);
    motion.value.set(resume_from);
    if (target != null) model.transition(app, &motion.value, now, 1, ui.anim.faster_ms);
}
fn sample(motion: *const model.Motion, hit: Hit, now: i64) f32 {
    if (same(motion.current, hit)) return motion.value.value(now);
    if (same(motion.previous, hit)) return motion.fade.value(now);
    return 0;
}
fn interaction(app: *const App, hit: Hit) widgets.Interact {
    return .{ .hovered = same(app.hot, hit), .pressed = same(app.pressed, hit), .hover_fraction = sample(&app.hover, hit, app.frame_ms), .press_fraction = sample(&app.press, hit, app.frame_ms) };
}

pub const Tone = enum { primary, secondary, accent, critical };
pub fn label(app: *App, rect: Rect, text: []const u8, style: ui.tokens.TypeStyle, tone: Tone, alignment: draw.Align) void {
    if (rect.w <= 0 or text.len == 0) return;
    const p = &app.theme.palette;
    const fg = switch (tone) {
        .primary => p.text_primary,
        .secondary => p.text_secondary,
        .accent => p.accent_fill,
        .critical => p.critical,
    };
    var buf: [512]u8 = undefined;
    const line = widgets.elide(&app.renderer, text, rect.w, style.size * app.scale, widgets.familyFor(style), &buf);
    widgets.label(&app.renderer, &app.theme, rect, line, style, color(fg), app.scale, alignment);
}

pub const Button = struct { text: []const u8 = "", icon: []const u8 = "", style: widgets.ButtonStyle = .standard, hit: ?Hit };
pub fn button(app: *App, rect: Rect, spec: Button) void {
    var state: widgets.Interact = if (spec.hit) |hit| interaction(app, hit) else .{ .disabled = true };
    state.icon = spec.icon;
    widgets.button(&app.renderer, &app.theme, rect, spec.text, spec.style, state, app.scale);
    if (spec.hit) |hit| pushHit(app, rect, hit);
}

pub fn combo(app: *App, rect: Rect, kind: model.Flyout, text: []const u8) void {
    const hit: Hit = .{ .combo = kind };
    const opened = app.flyout == kind;
    var buf: [512]u8 = undefined;
    const clipped = widgets.elide(&app.renderer, text, rect.w - 44 * app.scale, 14 * app.scale, .ui, &buf);
    widgets.comboBox(&app.renderer, &app.theme, rect, clipped, "", .{ .hovered = same(app.hot, hit), .pressed = opened or same(app.pressed, hit), .hover_fraction = sample(&app.hover, hit, app.frame_ms), .press_fraction = @max(if (opened) app.flyout_tween.value(app.frame_ms) else 0, sample(&app.press, hit, app.frame_ms)) }, if (opened) app.flyout_tween.value(app.frame_ms) else 0, app.scale);
    pushHit(app, rect, hit);
}

pub fn input(app: *App, rect: Rect, focus: model.Focus, placeholder: []const u8) void {
    const field = model.field(app, focus) orelse return;
    const focused = app.focus == focus;
    const hit: Hit = .{ .field = focus };
    widgets.textBox(&app.renderer, &app.theme, rect, field.slice(), placeholder, field.caret, .{
        .hovered = same(app.hot, hit),
        .hover_fraction = sample(&app.hover, hit, app.frame_ms),
        .focused = focused,
        .focus_p = if (focused) app.focus_tween.value(app.frame_ms) else 0,
        .caret_visible = focused and app.active and app.caret_on,
    }, app.scale);
    pushHit(app, rect, hit);
}

pub fn toggle(app: *App, area: Rect, key: model.Switch) void {
    const hit: Hit = switch (key) {
        .assets => .instance_check,
        .global_assets => .check_assets,
        .sound => .element_sound,
        .forward_log => .forward_log,
        .accent => .system_accent,
        .autoscroll => .log_autoscroll,
    };
    const on = switch (key) {
        .assets => (model.selected(app) orelse return).check_assets,
        .global_assets => app.config.launch.check_resources,
        .sound => app.config.settings.element_sound,
        .forward_log => app.config.settings.forward_log,
        .accent => app.follow_accent,
        .autoscroll => app.log_autoscroll,
    };
    var state = interaction(app, hit);
    const slot = &app.switches[@backingInt(key)];
    const target: f32 = @floatFromInt(@intFromBool(on));
    if (slot.* == null) slot.* = .{ .from = target, .to = target };
    if (slot.*) |*tween| {
        if (tween.to != target) model.transition(app, tween, app.frame_ms, target, ui.anim.fast_ms);
        state.toggle_fraction = tween.value(app.frame_ms);
    }
    widgets.toggleSwitch(&app.renderer, &app.theme, layout.right(area, 40 * app.scale, area.h), on, state, state.hover_fraction orelse 0, app.scale);
    pushHit(app, area, hit);
}

pub fn chip(app: *App, rect: Rect, text: []const u8, selected: bool, hit: Hit) void {
    const p = &app.theme.palette;
    const ink = if (selected) color(p.accent_fill).withAlpha(0.15) else color(if (same(app.hot, hit)) p.control_fill_hover else p.control_fill);
    draw.fillRound(&app.renderer, rect, rect.h * 0.5, ink);
    draw.strokeRound(&app.renderer, rect, rect.h * 0.5, color(if (selected) p.accent_fill else p.control_stroke), 1);
    label(app, rect, text, type_ramp.caption, if (selected) .accent else .primary, .center);
    pushHit(app, rect, hit);
}

pub const SettingsCard = struct {
    icon: []const u8,
    title: []const u8,
    subtitle: []const u8 = "",
    width: f32,
    option: ?model.Option = null,
};
/// Returns the trailing control slot. The same area drives pointer hover and the context menu.
pub fn card(app: *App, rect: Rect, spec: SettingsCard) Rect {
    const u = app.scale;
    const p = &app.theme.palette;
    const small = rect.w < 460 * u;
    const inset = if (small) 12 * u else 16 * u;
    const over = app.modal.kind == .none and app.flyout == .none and rect.contains(app.pointer.x, app.pointer.y);
    widgets.card(&app.renderer, &app.theme, rect, u, over and spec.option != null);
    const controls = box(rect.right() - inset - spec.width, rect.y + (rect.h - 32 * u) * 0.5, spec.width, 32 * u);
    var end = controls.x - 10 * u;
    if (spec.option) |option| {
        pushHit(app, rect, .{ .card = option });
        const copy = box(controls.x - 32 * u, controls.y + 2 * u, 28 * u, 28 * u);
        end = copy.x - 4 * u;
        const hover = sample(&app.ghost, .{ .card = option }, app.frame_ms);
        const hit: Hit = .{ .copy = option };
        const focused = same(app.keyboard, hit);
        if (hover > 0 or focused) {
            draw.pushAlpha(&app.renderer, if (focused) 1 else hover);
            defer draw.popAlpha(&app.renderer);
            if (same(app.hot, hit)) draw.fillRound(&app.renderer, copy, 4 * u, color(p.subtle_hover));
            widgets.glyph(&app.renderer, copy, "\u{e8c8}", 14 * u, color(if (same(app.hot, hit)) p.accent_fill else p.text_secondary));
        }
        pushHit(app, copy, hit);
    }
    var x = rect.x + inset;
    if (spec.icon.len > 0 and end - x > 136 * u) {
        widgets.glyph(&app.renderer, box(x, rect.y, 20 * u, rect.h), spec.icon, 20 * u, color(p.text_primary));
        x += 34 * u;
    }
    const middle = rect.y + rect.h * 0.5;
    const detail = spec.subtitle.len > 0;
    label(app, box(x, middle - (if (detail) 20 * u else 11 * u), end - x, 22 * u), spec.title, type_ramp.body, .primary, .left);
    if (detail) label(app, box(x, middle + 2 * u, end - x, 18 * u), spec.subtitle, type_ramp.caption, .secondary, .left);
    return controls;
}

pub fn expander(app: *App, area: Rect, title: []const u8) void {
    const rect = card(app, area, .{ .icon = "\u{e90f}", .title = title, .width = 32 * app.scale });
    widgets.glyph(&app.renderer, rect, if (app.defaults_open) "\u{e70e}" else "\u{e70d}", 16 * app.scale, color(app.theme.palette.text_primary));
    pushHit(app, area, .defaults);
}

pub fn selectorBar(app: *App, area: Rect, page: model.Page) void {
    const u = app.scale;
    const management = page == .instances;
    const keys: []const l10n.Key = if (management) &model.manage_keys else &model.download_keys;
    const sel = if (management) app.manage else app.download;
    const w = @min(area.w / @as(f32, @floatFromInt(keys.len)), if (management) 104 * u else 118 * u);
    const style = if (w < 91 * u) type_ramp.caption else type_ramp.body;
    for (keys, 0..) |key, i| {
        const tab = box(area.x + w * @as(f32, @floatFromInt(i)), area.y, w, area.h);
        const hit: Hit = if (management) .{ .manage_tab = i } else .{ .download_tab = i };
        const selected = sel.index == i;
        label(app, tab, l10n.text(app.lang, key), style, if (selected or same(app.hot, hit)) .primary else .secondary, .center);
        pushHit(app, tab, hit);
    }
    const pos = ui.anim.lerp(@floatFromInt(sel.from), @floatFromInt(sel.index), sel.slide.value(app.frame_ms));
    const rect = box(@round(area.x + (pos + 0.5) * w - 9 * u), @round(area.bottom() - 3 * u), 18 * u, 3 * u);
    draw.fillRound(&app.renderer, rect, 1.5 * u, color(app.theme.palette.accent_fill));
}

pub fn empty(app: *App, area: Rect, icon: []const u8, message: []const u8, action: ?Button) void {
    const u = app.scale;
    const group = layout.center(area, area.w, if (action == null) 60 * u else 112 * u);
    widgets.glyph(&app.renderer, layout.row(group, 0, 28 * u), icon, 20 * u, color(app.theme.palette.text_secondary));
    label(app, layout.row(group, 32 * u, 24 * u), message, type_ramp.body, .secondary, .center);
    if (action) |spec| button(app, layout.center(layout.row(group, 72 * u, 36 * u), @min(group.w, 224 * u), 36 * u), spec);
}

pub fn infoBar(app: *App, area: Rect, notice: model.Notice) void {
    const u = app.scale;
    const reveal = ui.anim.Curve.fast_out_slow_in.at(model.phase(notice.start_ms, app.frame_ms, ui.anim.fast_ms, app.motion_mode));
    const rect = layout.row(area, -12 * u * (1 - reveal), 40 * u);
    draw.pushAlpha(&app.renderer, model.phase(notice.start_ms, app.frame_ms, ui.anim.faster_ms, app.motion_mode));
    defer draw.popAlpha(&app.renderer);
    var buf: [512]u8 = undefined;
    const message = widgets.elide(&app.renderer, l10n.text(app.lang, notice.key), rect.w - 88 * u, 14 * u, .ui, &buf);
    widgets.infoBar(&app.renderer, &app.theme, rect, notice.kind, message, u);
    button(app, layout.right(rect, 36 * u, 32 * u), .{ .icon = "\u{e711}", .style = .subtle, .hit = .dismiss_info });
}

pub fn scrollBar(app: *App, target: model.ScrollTarget, track: Rect, view: ui.frame.Scroll) void {
    const region = &app.regions[@backingInt(target)];
    const bar = ui.frame.scrollBar(track, view, .{ .scale = app.scale, .expansion = region.rail.expand.value(app.frame_ms) }) orelse return;
    widgets.scrollbar(&app.renderer, &app.theme, bar);
    if (app.hit_suppressed) return;
    region.bar = bar;
    pushHit(app, bar.zone, .{ .scroll_bar = target });
}
