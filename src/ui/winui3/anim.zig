//! Fluent motion: the WinUI 3 timing values and easing curves.
//!
//! Values come from the XAML theme dictionaries
//! (ControlNormalAnimationDuration = 250ms, ControlFastAnimationDuration =
//! 167ms, ControlFasterAnimationDuration = 83ms) and the "Timing and easing"
//! design guidance: entrances use cubic-bezier(0,0,0,1) (fast out, slow in),
//! exits use cubic-bezier(1,0,1,1) (slow out, fast in). Hover backgrounds are
//! discrete (instant) in WinUI, so nothing here is used for them.

const std = @import("std");

/// ControlNormalAnimationDuration — page entrances, flyouts, pane motion.
pub const normal_ms: i64 = 250;
/// ControlFastAnimationDuration — focus underline, flyout close.
pub const fast_ms: i64 = 167;
/// ControlFasterAnimationDuration — toggle knob, fast state feedback.
pub const faster_ms: i64 = 83;

/// Cubic-bezier timing function with the same parameter space as CSS.
pub const Curve = struct {
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,

    /// The standard WinUI entrance curve: fast out, slow in.
    pub const fast_out_slow_in: Curve = .{ .x1 = 0.0, .y1 = 0.0, .x2 = 0.0, .y2 = 1.0 };
    /// The standard WinUI exit curve: slow out, fast in.
    pub const slow_out_fast_in: Curve = .{ .x1 = 1.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0 };
    pub const linear: Curve = .{ .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0 };

    /// Progress at normalized time `x` (0..1). The x axis is monotonic for
    /// control-point xs inside [0,1], so bisection converges; Newton gets stuck
    /// on the degenerate x1 == x2 == 0 curve, which is exactly the default one.
    pub fn at(self: Curve, x: f32) f32 {
        const clamped = std.math.clamp(x, 0.0, 1.0);
        if (clamped <= 0.0) return 0.0;
        if (clamped >= 1.0) return 1.0;

        var low: f32 = 0.0;
        var high: f32 = 1.0;
        var t: f32 = clamped;
        var i: usize = 0;
        while (i < 24) : (i += 1) {
            t = (low + high) / 2;
            const sample = self.xAt(t);
            if (@abs(sample - clamped) < 0.0005) break;
            if (sample < clamped) low = t else high = t;
        }
        return self.yAt(t);
    }

    fn xAt(self: Curve, t: f32) f32 {
        const u: f32 = 1.0 - t;
        return 3 * u * u * t * self.x1 + 3 * u * t * t * self.x2 + t * t * t;
    }

    fn yAt(self: Curve, t: f32) f32 {
        const u: f32 = 1.0 - t;
        return 3 * u * u * t * self.y1 + 3 * u * t * t * self.y2 + t * t * t;
    }
};

/// One animated scalar moving from `from` to `to`. A settled tween (never
/// begun, or already past its duration) reports `to` for free, so fresh
/// fields need no special casing at the paint sites.
pub const Tween = struct {
    start_ms: i64 = 0,
    duration_ms: i64 = 0,
    from: f32 = 0,
    to: f32 = 0,
    curve: Curve = .fast_out_slow_in,

    /// Starts a run from `from` to `to`; a zero duration would never settle,
    /// so it is floored at 1ms.
    pub fn begin(self: *Tween, now_ms: i64, from: f32, to: f32, duration_ms: i64, curve: Curve) void {
        self.* = .{
            .start_ms = now_ms,
            .duration_ms = @max(duration_ms, 1),
            .from = from,
            .to = to,
            .curve = curve,
        };
    }

    /// Snap to `value` immediately — used to seed the initial state.
    pub fn set(self: *Tween, new_value: f32) void {
        self.* = .{ .from = new_value, .to = new_value };
    }

    pub fn settled(self: Tween, now_ms: i64) bool {
        return now_ms - self.start_ms >= self.duration_ms;
    }

    pub fn value(self: Tween, now_ms: i64) f32 {
        if (self.duration_ms <= 0 or self.settled(now_ms)) return self.to;
        const elapsed: f32 = @floatFromInt(now_ms - self.start_ms);
        const duration: f32 = @floatFromInt(self.duration_ms);
        const x = elapsed / duration;
        return self.from + (self.to - self.from) * self.curve.at(x);
    }
};

test "curve fixes the endpoints" {
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), Curve.fast_out_slow_in.at(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), Curve.fast_out_slow_in.at(1.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), Curve.slow_out_fast_in.at(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), Curve.slow_out_fast_in.at(1.0), 0.001);
}

test "fast-out-slow-in accelerates early and decelerates late" {
    // A quarter of the time gets most of the distance; three quarters gets
    // almost all of it. Linear would land at exactly 0.25 / 0.75.
    const early = Curve.fast_out_slow_in.at(0.25);
    const late = Curve.fast_out_slow_in.at(0.75);
    try std.testing.expect(early > 0.55);
    try std.testing.expect(late > 0.97);
    try std.testing.expect(early < late);
}

test "slow-out-fast-in mirrors the entrance curve" {
    const early = Curve.slow_out_fast_in.at(0.25);
    try std.testing.expect(early < 0.1);
}

test "tween interpolates and settles" {
    var tween: Tween = .{};
    try std.testing.expectEqual(@as(f32, 0.0), tween.value(1000));

    tween.begin(1000, 0.0, 1.0, 100, .linear);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), tween.value(1050), 0.01);
    try std.testing.expect(!tween.settled(1050));
    try std.testing.expect(tween.settled(1100));
    try std.testing.expectEqual(@as(f32, 1.0), tween.value(1100));

    // Reversing mid-flight starts from the current position.
    const from = tween.value(1080);
    tween.begin(1080, from, 0.0, 100, .fast_out_slow_in);
    try std.testing.expect(tween.value(1090) < from);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tween.value(1300), 0.001);
}
