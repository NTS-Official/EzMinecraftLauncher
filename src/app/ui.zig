//! Capy window + a hand-painted Direct2D surface.
//!
//! capy is only used to create the window and pump the message loop; every
//! pixel inside the client area is drawn here with Direct2D/DirectWrite so the
//! launcher can look like SJMCL (rounded cards, pill buttons, dark palette)
//! without any WebUI.

const std = @import("std");
const capy = @import("capy");
const mcl = @import("mcl");
const d2d = @import("../platform/win/d2d.zig");
const c = d2d.c;

const Color = d2d.Color;
const Rect = d2d.Rect;

const palette = struct {
    const page = Color.hex(0x141416);
    const card = Color.hex(0x242428);
    const card_border = Color.hex(0x35353B);
    const field = Color.hex(0x1B1B1F);
    const field_border = Color.hex(0x3C3C44);
    const field_focus = Color.hex(0x4299E1);
    const text = Color.hex(0xEDEDF0);
    const text_dim = Color.hex(0x9A9AA4);
    const text_faint = Color.hex(0x6A6A74);
    const accent = Color.hex(0x3182CE);
    const accent_hover = Color.hex(0x4299E1);
    const accent_press = Color.hex(0x2B6CB0);
    const neutral = Color.hex(0x35353B);
    const neutral_hover = Color.hex(0x42424A);
    const neutral_press = Color.hex(0x2C2C33);
    const disabled = Color.hex(0x2A2A30);
    const disabled_text = Color.hex(0x63636D);
    const success = Color.hex(0x48BB78);
    const danger = Color.hex(0xF56565);
    const track = Color.hex(0x33333A);
};

const max_log = 96 * 1024;

const Focus = enum { none, username, version };
const Hot = enum { none, username_field, version_field, launch, cancel, log };
const Button = enum { none, launch, cancel };

const TextInput = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    caret: usize = 0,

    fn init(text: []const u8) TextInput {
        var self = TextInput{};
        self.set(text);
        return self;
    }

    fn set(self: *TextInput, text: []const u8) void {
        const n = @min(text.len, self.buf.len);
        @memcpy(self.buf[0..n], text[0..n]);
        self.len = n;
        self.caret = n;
    }

    fn slice(self: *const TextInput) []const u8 {
        return self.buf[0..self.len];
    }

    fn insert(self: *TextInput, ch: u8) void {
        if (self.len == self.buf.len) return;
        var i = self.len;
        while (i > self.caret) : (i -= 1) self.buf[i] = self.buf[i - 1];
        self.buf[self.caret] = ch;
        self.len += 1;
        self.caret += 1;
    }

    fn backspace(self: *TextInput) void {
        if (self.caret == 0) return;
        var i = self.caret - 1;
        while (i + 1 < self.len) : (i += 1) self.buf[i] = self.buf[i + 1];
        self.len -= 1;
        self.caret -= 1;
    }

    fn deleteForward(self: *TextInput) void {
        if (self.caret >= self.len) return;
        var i = self.caret;
        while (i + 1 < self.len) : (i += 1) self.buf[i] = self.buf[i + 1];
        self.len -= 1;
    }

    fn paste(self: *TextInput) void {
        const text = readClipboardText() orelse return;
        defer std.heap.page_allocator.free(text);
        for (text) |ch| {
            if (ch >= 32 and ch < 127) self.insert(ch);
        }
    }
};

fn readClipboardText() ?[]u8 {
    if (c.OpenClipboard(null) == 0) return null;
    defer _ = c.CloseClipboard();

    const handle = c.GetClipboardData(c.CF_UNICODETEXT);
    if (handle == null) return null;
    const ptr: [*]const u16 = @ptrCast(@alignCast(c.GlobalLock(handle) orelse return null));
    defer _ = c.GlobalUnlock(handle);

    var len: usize = 0;
    while (ptr[len] != 0) : (len += 1) {}
    return std.unicode.utf16LeToUtf8Alloc(std.heap.page_allocator, ptr[0..len]) catch null;
}

const Layout = struct {
    title: Rect,
    subtitle: Rect,
    form_card: Rect,
    log_card: Rect,
    footer: Rect,
    label_user: Rect,
    field_user: Rect,
    label_version: Rect,
    field_version: Rect,
    launch: Rect,
    cancel: Rect,
    status: Rect,
    track: Rect,
    detail: Rect,
    log_title: Rect,
    log_count: Rect,
    log_body: Rect,

    fn compute(w: f32, h: f32, u: f32) Layout {
        const m = 18 * u;
        const header_h = 44 * u;
        const pad = 20 * u;
        const label_w = 62 * u;
        const row_h = 32 * u;

        const title = Rect{ .x = m, .y = m - 2 * u, .w = 420 * u, .h = header_h };
        const subtitle = Rect{ .x = w - m - 460 * u, .y = m - 2 * u, .w = 460 * u, .h = header_h };

        const form_card = Rect{ .x = m, .y = m + header_h + 8 * u, .w = w - 2 * m, .h = 206 * u };

        const footer_h = 22 * u;
        const footer = Rect{ .x = m, .y = h - m - footer_h, .w = w - 2 * m, .h = footer_h };
        const log_top = form_card.bottom() + 12 * u;
        const log_h = @max(footer.y - 12 * u - log_top, 60 * u);
        const log_card = Rect{ .x = m, .y = log_top, .w = w - 2 * m, .h = log_h };

        const field_x = form_card.x + pad + label_w + 10 * u;
        const field_w = form_card.w - 2 * pad - label_w - 10 * u;

        const row1 = form_card.y + pad + 6 * u;
        const label_user = Rect{ .x = form_card.x + pad, .y = row1, .w = label_w, .h = row_h };
        const field_user = Rect{ .x = field_x, .y = row1, .w = field_w, .h = row_h };

        const row2 = row1 + row_h + 12 * u;
        const label_version = Rect{ .x = form_card.x + pad, .y = row2, .w = label_w, .h = row_h };
        const field_version = Rect{ .x = field_x, .y = row2, .w = field_w, .h = row_h };

        const row3 = row2 + row_h + 16 * u;
        const launch = Rect{ .x = field_x, .y = row3, .w = 104 * u, .h = 34 * u };
        const cancel = Rect{ .x = launch.right() + 10 * u, .y = row3, .w = 92 * u, .h = 34 * u };
        const status = Rect{
            .x = cancel.right() + 14 * u,
            .y = row3,
            .w = @max(form_card.right() - pad - (cancel.right() + 14 * u), 40 * u),
            .h = 34 * u,
        };

        const track = Rect{ .x = field_x, .y = row3 + 34 * u + 16 * u, .w = field_w, .h = 4 * u };
        const detail = Rect{ .x = field_x, .y = track.bottom() + 6 * u, .w = field_w, .h = 18 * u };

        const log_title = Rect{
            .x = log_card.x + pad,
            .y = log_card.y + pad - 4 * u,
            .w = 200 * u,
            .h = 24 * u,
        };
        const log_count = Rect{
            .x = log_card.right() - pad - 220 * u,
            .y = log_card.y + pad - 4 * u,
            .w = 220 * u,
            .h = 24 * u,
        };
        const log_body_y = log_card.y + pad + 24 * u;
        const log_body = Rect{
            .x = log_card.x + pad,
            .y = log_body_y,
            .w = log_card.w - 2 * pad,
            .h = @max(log_card.bottom() - pad - log_body_y, 20 * u),
        };

        return .{
            .title = title,
            .subtitle = subtitle,
            .form_card = form_card,
            .log_card = log_card,
            .footer = footer,
            .label_user = label_user,
            .field_user = field_user,
            .label_version = label_version,
            .field_version = field_version,
            .launch = launch,
            .cancel = cancel,
            .status = status,
            .track = track,
            .detail = detail,
            .log_title = log_title,
            .log_count = log_count,
            .log_body = log_body,
        };
    }
};

const WorkerArgs = struct {
    app: *App,
    version_id: []const u8,
    username: []const u8,
};

const App = struct {
    allocator: std.mem.Allocator,
    dirs: mcl.paths.GameDirs,
    version_ids: std.ArrayListUnmanaged([]const u8) = .{},
    progress: mcl.pipeline.Progress = .{},

    log_buf: [max_log]u8 = undefined,
    log_len: usize = 0,
    log_mutex: std.Thread.Mutex = .{},

    worker: ?std.Thread = null,
    running: bool = false,
    last_stage: ?mcl.pipeline.Stage = null,

    username: TextInput,
    version: TextInput,
    focus: Focus = .none,
    hot: Hot = .none,
    pressed: Button = .none,
    mouse_x: f32 = 0,
    mouse_y: f32 = 0,

    log_lines: usize = 0,
    log_scroll: usize = 0,

    caret_on: bool = true,
    caret_at: i64 = 0,

    hwnd: c.HWND = null,
    prev_proc: c.WNDPROC = null,
    renderer: d2d.Renderer = undefined,
    layout: Layout = undefined,
    has_layout: bool = false,
    dirty: bool = true,
    scale: f32 = 1,
    detail_buf: [512]u8 = undefined,

    fn appendLog(self: *App, comptime fmt: []const u8, args: anytype) void {
        var tmp: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&tmp, fmt, args) catch blk: {
            break :blk tmp[0..];
        };
        self.appendLogText(text);
    }

    fn appendLogText(self: *App, text: []const u8) void {
        self.log_mutex.lock();
        defer self.log_mutex.unlock();

        if (text.len >= self.log_buf.len) {
            @memcpy(self.log_buf[0..], text[text.len - self.log_buf.len ..]);
            self.log_len = self.log_buf.len;
        } else {
            const keep = @min(self.log_len, self.log_buf.len - text.len);
            if (keep != self.log_len) {
                std.mem.copyForwards(u8, self.log_buf[0..keep], self.log_buf[self.log_len - keep .. self.log_len]);
                self.log_len = keep;
            }
            @memcpy(self.log_buf[self.log_len .. self.log_len + text.len], text);
            self.log_len += text.len;
        }
        self.dirty = true;
    }

    fn clearLog(self: *App) void {
        self.log_mutex.lock();
        defer self.log_mutex.unlock();
        self.log_len = 0;
        self.dirty = true;
    }

    fn logLine(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.appendLog(fmt ++ "\r\n", args);
    }

    fn invalidate(self: *App) void {
        if (self.hwnd != null) _ = c.InvalidateRect(self.hwnd, null, 0);
    }

    fn clientSize(self: *const App) struct { w: f32, h: f32 } {
        var rc: c.RECT = undefined;
        _ = c.GetClientRect(self.hwnd, &rc);
        return .{
            .w = @floatFromInt(@max(rc.right - rc.left, 1)),
            .h = @floatFromInt(@max(rc.bottom - rc.top, 1)),
        };
    }

    fn canLaunch(self: *const App) bool {
        return !self.running and self.username.len > 0 and self.version.len > 0;
    }

    fn tick(self: *App) void {
        self.pollWorker();

        const now = std.time.milliTimestamp();
        if (self.focus != .none and now - self.caret_at > 530) {
            self.caret_at = now;
            self.caret_on = !self.caret_on;
            self.dirty = true;
        }
        if (self.dirty) {
            self.dirty = false;
            self.invalidate();
        }
    }

    // ---------------------------------------------------------------- painting

    fn paint(self: *App) void {
        const size = self.clientSize();
        self.scale = @as(f32, @floatFromInt(d2d.windowDpi(self.hwnd))) / 96.0;
        if (self.scale <= 0) self.scale = 1;

        const u = self.scale;
        self.layout = Layout.compute(size.w, size.h, u);
        self.has_layout = true;

        var r = &self.renderer;
        r.begin(palette.page);
        self.paintHeader(r, u);
        self.paintCards(r, u);
        self.paintForm(r, u);
        self.paintLog(r, u);
        self.paintFooter(r, u);
        _ = r.end();
    }

    fn paintHeader(self: *App, r: *d2d.Renderer, u: f32) void {
        r.fillRound(
            .{ .x = self.layout.title.x, .y = self.layout.title.y + 9 * u, .w = 26 * u, .h = 26 * u },
            8 * u,
            palette.accent,
        );
        r.text("Ez", .{
            .x = self.layout.title.x,
            .y = self.layout.title.y + 9 * u,
            .w = 26 * u,
            .h = 26 * u,
        }, .{ .size = 13 * u, .bold = true, .color = Color.hex(0xFFFFFF), .alignment = .center });

        r.text("EzMinecraftLauncher", .{
            .x = self.layout.title.x + 36 * u,
            .y = self.layout.title.y,
            .w = 380 * u,
            .h = self.layout.title.h,
        }, .{ .size = 19 * u, .bold = true, .color = palette.text });

        r.text("离线模式 · Minecraft 26.x", self.layout.subtitle, .{
            .size = 12 * u,
            .color = palette.text_dim,
            .alignment = .right,
        });
    }

    fn paintCards(self: *App, r: *d2d.Renderer, u: f32) void {
        for ([_]Rect{ self.layout.form_card, self.layout.log_card }) |card| {
            r.fillRound(card, 12 * u, palette.card);
            r.strokeRound(card, 12 * u, palette.card_border, 1);
        }
    }

    fn paintForm(self: *App, r: *d2d.Renderer, u: f32) void {
        r.text("用户名", self.layout.label_user, .{ .size = 12.5 * u, .color = palette.text_dim });
        r.text("游戏版本", self.layout.label_version, .{ .size = 12.5 * u, .color = palette.text_dim });

        self.paintField(r, self.layout.field_user, &self.username, self.focus == .username, "离线用户名", u);
        self.paintField(r, self.layout.field_version, &self.version, self.focus == .version, "例如 26.3", u);

        const busy = self.running;
        self.paintButton(
            r,
            self.layout.launch,
            "启动游戏",
            .primary,
            self.hot == .launch,
            self.pressed == .launch,
            !busy and self.canLaunch(),
            u,
        );
        self.paintButton(
            r,
            self.layout.cancel,
            "取消",
            .neutral,
            self.hot == .cancel,
            self.pressed == .cancel,
            busy,
            u,
        );

        const stage = self.stageSnapshot();
        const status_color = switch (stage) {
            .failed => palette.danger,
            .done => palette.success,
            .idle => palette.text_faint,
            else => palette.accent_hover,
        };
        r.text(stage.label(), self.layout.status, .{ .size = 12.5 * u, .color = status_color });

        // Progress bar.
        const track = self.layout.track;
        r.fillRound(track, track.h / 2, palette.track);
        if (self.progressFraction()) |fraction| {
            var fill = track;
            fill.w = @max(track.w * fraction, track.h);
            r.fillRound(fill, track.h / 2, palette.accent);
        }

        const detail = self.detailText();
        r.text(detail, self.layout.detail, .{ .size = 11.5 * u, .color = palette.text_faint });
    }

    fn paintField(
        self: *App,
        r: *d2d.Renderer,
        rect: Rect,
        input: *TextInput,
        focused: bool,
        placeholder: []const u8,
        u: f32,
    ) void {
        r.fillRound(rect, 8 * u, palette.field);
        r.strokeRound(rect, 8 * u, if (focused) palette.field_focus else palette.field_border, 1);

        const pad_x = 10 * u;
        const inner = Rect{ .x = rect.x + pad_x, .y = rect.y, .w = rect.w - 2 * pad_x, .h = rect.h };

        const text = input.slice();
        if (text.len == 0) {
            r.text(placeholder, inner, .{ .size = 13 * u, .color = palette.text_faint, .clip = true });
        } else {
            r.pushClip(inner);
            const caret_x = r.measure(text[0..input.caret], 13 * u, false, false);
            const overflow = @max(caret_x - inner.w + 4 * u, 0);
            const draw = Rect{ .x = inner.x - overflow, .y = inner.y, .w = inner.w + overflow, .h = inner.h };
            r.text(text, draw, .{ .size = 13 * u, .color = palette.text, .clip = true });
            r.popClip();

            if (focused and self.caret_on) {
                const x = inner.x + caret_x - overflow;
                r.line(x, rect.y + 8 * u, x, rect.bottom() - 8 * u, palette.accent_hover, @max(1, u));
            }
        }
        if (focused and text.len == 0 and self.caret_on) {
            r.line(inner.x, rect.y + 8 * u, inner.x, rect.bottom() - 8 * u, palette.accent_hover, @max(1, u));
        }
    }

    fn paintButton(
        self: *App,
        r: *d2d.Renderer,
        rect: Rect,
        label: []const u8,
        kind: enum { primary, neutral },
        hovered: bool,
        held: bool,
        enabled: bool,
        u: f32,
    ) void {
        _ = self;
        const bg = if (!enabled)
            palette.disabled
        else switch (kind) {
            .primary => if (held) palette.accent_press else if (hovered) palette.accent_hover else palette.accent,
            .neutral => if (held) palette.neutral_press else if (hovered) palette.neutral_hover else palette.neutral,
        };
        const fg = if (enabled) palette.text else palette.disabled_text;
        r.fillRound(rect, rect.h / 2, bg);
        r.text(label, rect, .{ .size = 13 * u, .color = fg, .alignment = .center });
    }

    fn paintLog(self: *App, r: *d2d.Renderer, u: f32) void {
        r.text("启动日志", self.layout.log_title, .{ .size = 13 * u, .bold = true, .color = palette.text });

        const line_h = 17 * u;
        const body = self.layout.log_body;

        self.log_mutex.lock();
        defer self.log_mutex.unlock();

        // Count lines (a trailing newline does not open a new line).
        var lines: usize = 0;
        var last_break: usize = 0;
        for (self.log_buf[0..self.log_len], 0..) |ch, i| {
            if (ch == '\n') {
                lines += 1;
                last_break = i + 1;
            }
        }
        if (last_break < self.log_len) lines += 1;
        self.log_lines = lines;

        const visible: usize = @intFromFloat(@max(body.h / line_h, 1));
        const max_scroll = if (lines > visible) lines - visible else 0;
        if (self.log_scroll > max_scroll) self.log_scroll = max_scroll;
        const first = if (lines > visible) lines - visible - self.log_scroll else 0;

        if (lines == 0) {
            r.text("这里会显示启动过程和游戏日志。", body, .{ .size = 12 * u, .color = palette.text_faint, .vcenter = false });
        } else {
            r.pushClip(body);
            var index: usize = 0;
            var start: usize = 0;
            var y = body.y;
            var i: usize = 0;
            while (i <= self.log_len) : (i += 1) {
                const at_end = i == self.log_len;
                if (!at_end and self.log_buf[i] != '\n' and self.log_buf[i] != '\r') continue;
                if (i > start or !at_end) {
                    if (index >= first and index < first + visible) {
                        const line = self.log_buf[start..i];
                        const color = if (std.mem.indexOf(u8, line, "失败") != null or
                            std.mem.indexOf(u8, line, "错误") != null or
                            std.mem.indexOf(u8, line, "error") != null)
                            palette.danger
                        else if (std.mem.startsWith(u8, line, "==="))
                            palette.accent_hover
                        else
                            palette.text_dim;
                        r.text(line, .{ .x = body.x, .y = y, .w = body.w, .h = line_h }, .{
                            .size = 12 * u,
                            .color = color,
                            .mono = true,
                    .vcenter = true,
                        });
                        y += line_h;
                    }
                    index += 1;
                }
                // Skip the rest of a CRLF pair.
                if (!at_end and self.log_buf[i] == '\r' and i + 1 < self.log_len and self.log_buf[i + 1] == '\n') {
                    i += 1;
                }
                start = i + 1;
                if (at_end) break;
            }
            r.popClip();
        }

        var count_buf: [64]u8 = undefined;
        const count_text = std.fmt.bufPrint(&count_buf, "{d} 行 · 滚轮查看", .{lines}) catch "";
        r.text(count_text, self.layout.log_count, .{ .size = 11 * u, .color = palette.text_faint, .alignment = .right });
    }

    fn paintFooter(self: *App, r: *d2d.Renderer, u: f32) void {
        var buf: [512]u8 = undefined;
        const text = if (self.version_ids.items.len == 0)
            "未找到 26.x 版本"
        else
            std.fmt.bufPrint(&buf, "已安装 {d} 个 26.x 版本 · 最新 {s}", .{
                self.version_ids.items.len,
                self.version_ids.items[0],
            }) catch "已安装 26.x 版本";
        r.text(text, self.layout.footer, .{ .size = 11 * u, .color = palette.text_faint });
    }

    // ------------------------------------------------------------- input state

    fn hitTest(self: *App, x: f32, y: f32) Hot {
        if (!self.has_layout) return .none;
        if (self.layout.field_user.contains(x, y)) return .username_field;
        if (self.layout.field_version.contains(x, y)) return .version_field;
        if (self.layout.launch.contains(x, y)) return .launch;
        if (self.layout.cancel.contains(x, y)) return .cancel;
        if (self.layout.log_card.contains(x, y)) return .log;
        return .none;
    }

    fn onMouseMove(self: *App, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        const hot = self.hitTest(x, y);
        if (hot != self.hot) {
            self.hot = hot;
            self.dirty = true;
        }
    }

    fn onMouseDown(self: *App, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        self.hot = self.hitTest(x, y);
        self.caret_at = std.time.milliTimestamp();
        self.caret_on = true;

        switch (self.hot) {
            .username_field => {
                self.focus = .username;
                self.username.caret = self.username.len;
            },
            .version_field => {
                self.focus = .version;
                self.version.caret = self.version.len;
            },
            .launch => self.pressed = .launch,
            .cancel => self.pressed = .cancel,
            .log, .none => self.focus = .none,
        }
        self.dirty = true;
    }

    fn onMouseUp(self: *App, x: f32, y: f32) void {
        self.mouse_x = x;
        self.mouse_y = y;
        const hot = self.hitTest(x, y);
        const pressed = self.pressed;
        self.pressed = .none;
        self.hot = hot;

        switch (pressed) {
            .launch => if (hot == .launch and self.canLaunch()) self.startLaunch(),
            .cancel => if (hot == .cancel and self.running) {
                self.progress.requestCancel();
                self.logLine("[取消] 正在停止……", .{});
            },
            .none => {},
        }
        self.dirty = true;
    }

    fn onWheel(self: *App, delta: i32) void {
        const body = self.layout.log_body;
        if (!self.layout.log_card.contains(self.mouse_x, self.mouse_y)) return;
        _ = body;
        const step: usize = 3;
        if (delta > 0) {
            self.log_scroll += step;
        } else {
            self.log_scroll -|= step;
        }
        self.dirty = true;
    }

    fn onKeyDown(self: *App, vk: u32) void {
        if (vk == c.VK_TAB) {
            self.focus = switch (self.focus) {
                .none => .username,
                .username => .version,
                .version => .none,
            };
            if (self.focus == .username) self.username.caret = self.username.len;
            if (self.focus == .version) self.version.caret = self.version.len;
            self.dirty = true;
            return;
        }
        if (vk == c.VK_RETURN) {
            if (self.canLaunch()) self.startLaunch() else if (self.running) self.onWheel(1);
            return;
        }
        if (vk == c.VK_ESCAPE) {
            self.focus = .none;
            self.dirty = true;
            return;
        }

        const input: ?*TextInput = switch (self.focus) {
            .none => null,
            .username => &self.username,
            .version => &self.version,
        };
        const field = input orelse return;

        const ctrl = (@as(u16, @bitCast(c.GetKeyState(c.VK_CONTROL))) & 0x8000) != 0;
        if (ctrl and vk == 'V') {
            field.paste();
            self.dirty = true;
            return;
        }
        switch (vk) {
            c.VK_BACK => field.backspace(),
            c.VK_DELETE => field.deleteForward(),
            c.VK_LEFT => field.caret -|= 1,
            c.VK_RIGHT => if (field.caret < field.len) {
                field.caret += 1;
            },
            c.VK_HOME => field.caret = 0,
            c.VK_END => field.caret = field.len,
            else => return,
        }
        self.caret_at = std.time.milliTimestamp();
        self.caret_on = true;
        self.dirty = true;
    }

    fn onChar(self: *App, ch: u32) void {
        if (ch < 32 or ch > 126) return;
        switch (self.focus) {
            .none => return,
            .username => {
                if (self.username.len < self.username.buf.len) {
                    self.username.insert(@intCast(ch));
                }
            },
            .version => {
                if (self.version.len < self.version.buf.len) {
                    self.version.insert(@intCast(ch));
                }
            },
        }
        self.caret_at = std.time.milliTimestamp();
        self.caret_on = true;
        self.dirty = true;
    }

    // ------------------------------------------------------------- worker glue

    fn stageSnapshot(self: *App) mcl.pipeline.Stage {
        self.progress.mutex.lock();
        defer self.progress.mutex.unlock();
        return self.progress.stage;
    }

    fn progressFraction(self: *App) ?f32 {
        self.progress.mutex.lock();
        defer self.progress.mutex.unlock();
        if (!self.running or self.progress.total == 0) return null;
        const done: f32 = @floatFromInt(self.progress.done);
        const total: f32 = @floatFromInt(self.progress.total);
        return @min(@max(done / total, 0), 1);
    }

    fn detailText(self: *App) []const u8 {
        const scratch = self.detail_buf[0..];
        self.progress.mutex.lock();
        defer self.progress.mutex.unlock();

        const message = self.progress.message();
        if (self.progress.total > 0 and !self.progress.finished) {
            const mb_done = @as(f64, @floatFromInt(self.progress.done)) / (1024.0 * 1024.0);
            const mb_total = @as(f64, @floatFromInt(self.progress.total)) / (1024.0 * 1024.0);
            const percent = if (self.progress.total == 0)
                0
            else
                (@as(f64, @floatFromInt(self.progress.done)) * 100.0) / @as(f64, @floatFromInt(self.progress.total));
            return std.fmt.bufPrint(scratch, "{s}  {d:.1}/{d:.1} MiB ({d:.0}%)", .{ message, mb_done, mb_total, percent }) catch message;
        }
        if (message.len == 0) {
            if (self.version_ids.items.len > 0) {
                return std.fmt.bufPrint(scratch, "配置文件: {s}", .{self.dirs.root}) catch "";
            }
            return "";
        }
        return message;
    }

    fn startLaunch(self: *App) void {
        if (self.running) return;
        if (self.username.len == 0) {
            self.logLine("[错误] 请先填写用户名。", .{});
            return;
        }
        if (self.version.len == 0) {
            self.logLine("[错误] 请先填写游戏版本。", .{});
            return;
        }

        const version_id = self.version.slice();
        const json_path = self.dirs.versionJson(version_id) catch {
            self.logLine("[错误] 版本 {s} 的路径无效。", .{version_id});
            return;
        };
        defer self.dirs.allocator.free(json_path);

        const file = std.fs.cwd().openFile(json_path, .{}) catch {
            self.logLine("[错误] 找不到版本 {s}，请确认已安装。", .{version_id});
            return;
        };
        file.close();

        const username_copy = self.allocator.dupe(u8, self.username.slice()) catch return;
        const version_copy = self.allocator.dupe(u8, version_id) catch {
            self.allocator.free(username_copy);
            return;
        };

        const args = self.allocator.create(WorkerArgs) catch {
            self.allocator.free(username_copy);
            self.allocator.free(version_copy);
            return;
        };
        args.* = .{ .app = self, .version_id = version_copy, .username = username_copy };

        self.progress.mutex.lock();
        self.progress.reset();
        self.progress.mutex.unlock();

        self.last_stage = null;
        self.log_scroll = 0;
        self.logLine("=== 启动 {s}（离线用户 {s}）===", .{ version_id, self.username.slice() });

        const thread = std.Thread.spawn(.{}, workerMain, .{args}) catch {
            self.logLine("[错误] 无法创建启动线程。", .{});
            self.allocator.free(username_copy);
            self.allocator.free(version_copy);
            self.allocator.destroy(args);
            return;
        };
        self.running = true;
        self.worker = thread;
        thread.detach();
        self.dirty = true;
    }

    fn pollWorker(self: *App) void {
        self.progress.mutex.lock();
        const stage = self.progress.stage;
        const finished = self.progress.finished;
        const ok = self.progress.ok;
        var message_buf: [256]u8 = undefined;
        const message = self.progress.message();
        const message_len = @min(message.len, message_buf.len);
        @memcpy(message_buf[0..message_len], message[0..message_len]);
        self.progress.mutex.unlock();

        if (self.last_stage == null or self.last_stage.? != stage) {
            self.last_stage = stage;
            if (self.running and stage != .idle) {
                const text = if (message_len > 0) message_buf[0..message_len] else stage.label();
                self.logLine("[{s}] {s}", .{ stage.label(), text });
            }
            self.dirty = true;
        }

        if (self.running and finished) {
            self.running = false;
            if (!ok) {
                self.logLine("[失败] 启动流程未完成。", .{});
            } else {
                self.logLine("[完成] 游戏进程已退出。", .{});
            }
            self.dirty = true;
        }
    }

    fn shutdown(self: *App) void {
        if (self.running) self.progress.requestCancel();
        self.renderer.deinit();
        self.progress.deinit(self.allocator);
        for (self.version_ids.items) |id| self.allocator.free(id);
        self.version_ids.deinit(self.allocator);
        self.dirs.deinit();
        self.allocator.destroy(self);
    }
};

fn workerMain(args: *WorkerArgs) void {
    const app = args.app;
    const allocator = app.allocator;
    defer {
        allocator.free(args.version_id);
        allocator.free(args.username);
        allocator.destroy(args);
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = mcl.pipeline.run(arena, allocator, &app.dirs, .{
        .version_id = args.version_id,
        .username = args.username,
    }, &app.progress) catch |err| {
        app.progress.mutex.lock();
        app.progress.stage = .failed;
        app.progress.setMessage("失败: {s}", .{@errorName(err)});
        app.progress.finished = true;
        app.progress.ok = false;
        app.progress.mutex.unlock();

        app.logLine("[错误] {s}", .{@errorName(err)});
        app.dirty = true;
        return;
    };

    app.progress.mutex.lock();
    app.progress.finished = true;
    app.progress.ok = true;
    app.progress.stage = .done;
    app.progress.mutex.unlock();

    app.logLine("[完成] 已启动 Minecraft。", .{});
    app.dirty = true;
}

// ------------------------------------------------------------------ wndproc

var g_app: ?*App = null;

fn lowordSigned(v: c.LPARAM) f32 {
    const raw: u16 = @truncate(@as(usize, @bitCast(v)));
    const signed: i16 = @bitCast(raw);
    return @floatFromInt(signed);
}

fn hiwordSigned(v: c.LPARAM) f32 {
    const raw: u16 = @truncate(@as(usize, @bitCast(v)) >> 16);
    const signed: i16 = @bitCast(raw);
    return @floatFromInt(signed);
}

fn wndProc(hwnd: c.HWND, msg: c.UINT, wparam: c.WPARAM, lparam: c.LPARAM) callconv(.winapi) c.LRESULT {
    const app = g_app;

    switch (msg) {
        c.WM_PAINT => {
            if (app) |state| {
                var ps: c.PAINTSTRUCT = undefined;
                _ = c.BeginPaint(hwnd, &ps);
                state.paint();
                _ = c.EndPaint(hwnd, &ps);
                return 0;
            }
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => {
            if (app) |state| state.dirty = true;
        },
        c.WM_MOUSEMOVE => {
            if (app) |state| state.onMouseMove(lowordSigned(lparam), hiwordSigned(lparam));
        },
        c.WM_LBUTTONDOWN => {
            if (app) |state| {
                _ = c.SetFocus(hwnd);
                state.onMouseDown(lowordSigned(lparam), hiwordSigned(lparam));
            }
        },
        c.WM_LBUTTONUP => {
            if (app) |state| state.onMouseUp(lowordSigned(lparam), hiwordSigned(lparam));
        },
        c.WM_MOUSEWHEEL => {
            if (app) |state| {
                const delta: i16 = @bitCast(@as(u16, @truncate((wparam >> 16) & 0xFFFF)));
                state.onWheel(delta);
            }
        },
        c.WM_KEYDOWN => {
            if (app) |state| state.onKeyDown(@intCast(wparam));
        },
        c.WM_CHAR => {
            if (app) |state| state.onChar(@intCast(wparam));
        },
        c.WM_SETFOCUS => {
            if (app) |state| {
                state.caret_on = true;
                state.caret_at = std.time.milliTimestamp();
                state.dirty = true;
            }
        },
        c.WM_NCDESTROY => {
            g_app = null;
        },
        else => {},
    }

    if (app) |state| {
        if (state.prev_proc) |prev| {
            return c.CallWindowProcW(prev, hwnd, msg, wparam, lparam);
        }
    }
    return c.DefWindowProcW(hwnd, msg, wparam, lparam);
}

// ----------------------------------------------------------------------- run

/// Design size of the surface, in logical (96 dpi) units.
const design_width: f32 = 960;
const design_height: f32 = 640;

/// capy creates the window at 960x640 *physical* pixels, but the surface is
/// painted in device pixels with every metric scaled by dpi/96 — so on a scaled
/// monitor the layout would overflow. Grow the window until the client area is
/// design_width*scale x design_height*scale, then centre it on the work area.
fn resizeToDesignSize(hwnd: c.HWND) void {
    const dpi = d2d.windowDpi(hwnd);
    const scale = @as(f32, @floatFromInt(dpi)) / 96.0;

    // Non-client sizes differ per DPI, so measure the delta instead of
    // computing it with AdjustWindowRectEx (which assumes the system DPI).
    var outer: c.RECT = undefined;
    var client: c.RECT = undefined;
    if (c.GetWindowRect(hwnd, &outer) == 0) return;
    if (c.GetClientRect(hwnd, &client) == 0) return;
    const frame_w = (outer.right - outer.left) - (client.right - client.left);
    const frame_h = (outer.bottom - outer.top) - (client.bottom - client.top);

    var width: i32 = @intFromFloat(design_width * scale);
    var height: i32 = @intFromFloat(design_height * scale);
    width += frame_w;
    height += frame_h;

    var work: c.RECT = .{ .left = 0, .top = 0, .right = width, .bottom = height };
    _ = c.SystemParametersInfoW(c.SPI_GETWORKAREA, 0, &work, 0);
    const avail_w = work.right - work.left;
    const avail_h = work.bottom - work.top;
    if (width > avail_w) width = avail_w;
    if (height > avail_h) height = avail_h;

    const x = work.left + @divTrunc(avail_w - width, 2);
    const y = work.top + @divTrunc(avail_h - height, 2);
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

/// capy hands back zigwin32's `*opaque{}` HWND (alignment 1) while cimport's
/// HWND is `[*c]HWND__` (alignment 4). Real USER handles are only 2-byte
/// aligned, so the implicit alignment check would panic on conversion; do it
/// with runtime safety off.
fn toHwnd(p: anytype) c.HWND {
    @setRuntimeSafety(false);
    return @ptrFromInt(@intFromPtr(p));
}
/// Optional overrides for the initial field values, so the GUI can be started
/// pre-filled: `EzMinecraftLauncher.exe 26.3 Notch`.
pub const Options = struct {
    version: []const u8 = "",
    username: []const u8 = "",
    root: ?[]const u8 = null,
};

pub fn run(allocator: std.mem.Allocator, options: Options) !void {
    const root = if (options.root) |dir|
        try allocator.dupe(u8, dir)
    else
        try mcl.paths.defaultRoot(allocator);
    defer allocator.free(root);

    const app = try allocator.create(App);
    app.* = .{
        .allocator = allocator,
        .dirs = undefined,
        .username = TextInput.init(if (options.username.len > 0) options.username else "Notch"),
        .version = TextInput.init(""),
    };
    app.dirs = try mcl.paths.GameDirs.init(allocator, root);

    {
        var ids = try app.dirs.listVersions(allocator, "26.");
        defer ids.deinit(allocator);
        for (ids.items) |id| {
            const copy = try allocator.dupe(u8, id);
            try app.version_ids.append(allocator, copy);
        }
    }
    if (options.version.len > 0) {
        app.version.set(options.version);
    } else if (app.version_ids.items.len > 0) {
        app.version.set(app.version_ids.items[0]);
    }

    try capy.init();
    var window = try capy.Window.init();
    window.setTitle("EzMinecraftLauncher");
    window.setPreferredSize(960, 640);
    window.show();

    const hwnd: c.HWND = toHwnd(window.peer.hwnd);
    app.hwnd = hwnd;
    app.renderer = try d2d.Renderer.init(hwnd);

    // The whole surface is drawn in physical pixels, so the client area has to
    // grow with the monitor DPI: 960x640 are logical (96 dpi) units.
    resizeToDesignSize(hwnd);

    const prev = c.SetWindowLongPtrW(hwnd, c.GWLP_WNDPROC, @intCast(@intFromPtr(&wndProc)));
    app.prev_proc = @ptrFromInt(@as(usize, @bitCast(prev)));

    // Dark title bar, matching the painted surface.
    const dwm = struct {
        extern "dwmapi" fn DwmSetWindowAttribute(
            hwnd: c.HWND,
            attr: u32,
            value: *const anyopaque,
            size: u32,
        ) callconv(.winapi) c.HRESULT;
    };
    var dark: c.BOOL = 1;
    _ = dwm.DwmSetWindowAttribute(hwnd, 20, &dark, @sizeOf(c.BOOL));

    g_app = app;
    app.logLine("就绪 · 配置文件目录 {s}", .{app.dirs.root});
    _ = c.SetFocus(hwnd);
    _ = c.InvalidateRect(hwnd, null, 0);

    while (capy.stepEventLoop(.Asynchronous)) {
        app.tick();
        std.Thread.sleep(4 * std.time.ns_per_ms);
    }

    if (!app.running) {
        g_app = null;
        app.shutdown();
    }
}
