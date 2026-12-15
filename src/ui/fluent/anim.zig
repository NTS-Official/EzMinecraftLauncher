//! Fluent motion: the WinUI 3 timing values and easing curves.
//!
//! Values come from the XAML theme dictionaries
//! (ControlNormalAnimationDuration = 250ms, ControlFastAnimationDuration =
//! 167ms, ControlFasterAnimationDuration = 83ms) and the "Timing and easing"
//! design guidance: entrances use cubic-bezier(0,0,0,1) (fast out, slow in),
//! exits use cubic-bezier(1,0,1,1) (slow out, fast in). Hover transitions use the faster track.

const std = @import("std");
const motion_tokens = @import("tokens.zig").motion;

/// ControlNormalAnimationDuration — dialog entrance and pane motion.
pub const normal_ms: i64 = motion_tokens.normal_ms;
/// ControlFastAnimationDuration — focus underline, selectors, toggles and flyouts.
pub const fast_ms: i64 = motion_tokens.fast_ms;
/// ControlFasterAnimationDuration — hover, press and fast state feedback.
pub const faster_ms: i64 = motion_tokens.faster_ms;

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
        while (i < 32) : (i += 1) {
            t = (low + high) / 2;
            const sample = self.xAt(t);
            if (@abs(sample - clamped) < 0.000001) break;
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
    pub fn begin(self: *Tween, now_ms: i64, from: f32, to: f32, duration_ms: i64, easing: Curve) void {
        self.* = .{
            .start_ms = now_ms,
            .duration_ms = @max(duration_ms, 1),
            .from = from,
            .to = to,
            .curve = easing,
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

// ---------------------------------------------------------------------------
// Keyframe tracks
//
// WinUI animations are Composition keyframe tracks: a duration, an optional
// delay, and values pinned at normalized times. A keyframe either interpolates
// from the previous keyframe (with the spline stored on the arriving keyframe)
// or holds the previous value until its own time (`step`, WinUI's
// DiscreteDoubleKeyFrame / StepEasingFunction). Every parameter below is taken
// from the WinUI control sources named in the comment above it.
// ---------------------------------------------------------------------------

/// Windows "show animations" turned off. WinUI does not shorten timings then:
/// it swaps to `*WithoutAnimation` states whose durations are zero while the
/// delays are kept. `Mode.reduced` reproduces that by snapping values, not by
/// scaling time.
pub const Mode = enum { full, reduced };

pub const Ease = union(enum) {
    linear,
    bezier: Curve,
    /// Holds the previous keyframe's value until this keyframe's time.
    step,
};

pub const Keyframe = struct {
    /// Normalized time in 0..1 across the track duration.
    at: f32,
    value: f32,
    ease: Ease = .linear,
};

pub const Track = struct {
    duration_ms: i64,
    delay_ms: i64 = 0,
    keys: []const Keyframe,

    pub fn endValue(self: Track) f32 {
        return if (self.keys.len == 0) 0 else self.keys[self.keys.len - 1].value;
    }

    /// Whether the track still has a value change ahead of it.
    pub fn running(self: Track, elapsed_ms: i64) bool {
        return elapsed_ms < self.delay_ms + self.duration_ms;
    }

    pub fn sample(self: Track, elapsed_ms: i64, mode: Mode) f32 {
        if (self.keys.len == 0) return 0;
        const local = elapsed_ms - self.delay_ms;
        if (mode == .reduced) {
            // Zero duration, original delay: hold the first value, then jump.
            return if (local <= 0) self.keys[0].value else self.endValue();
        }
        if (self.duration_ms <= 0) return self.endValue();
        if (local <= 0) return self.keys[0].value;
        const duration: f32 = @floatFromInt(self.duration_ms);
        const elapsed: f32 = @floatFromInt(local);
        return sampleAt(self.keys, @min(elapsed / duration, 1.0));
    }
};

pub fn sampleAt(keys: []const Keyframe, p: f32) f32 {
    if (keys.len == 0) return 0;
    if (p <= keys[0].at) return keys[0].value;
    var i: usize = 1;
    while (i < keys.len and p >= keys[i].at) : (i += 1) {}
    if (i >= keys.len) return keys[keys.len - 1].value;
    const next = keys[i];
    const prev = keys[i - 1];
    if (next.ease == .step) return prev.value;
    const span = next.at - prev.at;
    const segment = if (span <= 0) 1.0 else std.math.clamp((p - prev.at) / span, 0.0, 1.0);
    return switch (next.ease) {
        .linear => lerp(prev.value, next.value, segment),
        .bezier => |easing| lerp(prev.value, next.value, easing.at(segment)),
        .step => prev.value,
    };
}

pub fn lerp(from: f32, to: f32, t: f32) f32 {
    return from + (to - from) * t;
}

/// One dynamic scalar with a curve; used where WinUI stores the same timing in
/// template storyboards (control colors, knob sizes, thumb widths).
pub fn curved(from: f32, to: f32, elapsed_ms: i64, duration_ms: i64, easing: Curve) f32 {
    if (elapsed_ms <= 0) return from;
    if (elapsed_ms >= duration_ms) return to;
    const elapsed: f32 = @floatFromInt(elapsed_ms);
    const duration: f32 = @floatFromInt(duration_ms);
    return lerp(from, to, easing.at(elapsed / duration));
}

/// One dynamic discrete scalar: WinUI writes `DiscreteObjectKeyFrame
/// KeyTime="0"` for these, so the value is the target for the whole run.
pub fn stepped(to: f32) f32 {
    return to;
}

/// Named curves, all in CSS/WinUI control-point space.
pub const curve = struct {
    pub const linear = Curve{ .x1 = 0.0, .y1 = 0.0, .x2 = 1.0, .y2 = 1.0 };
    /// ControlFastOutSlowInKeySpline.
    pub const fast_out_slow_in = Curve{ .x1 = 0.0, .y1 = 0.0, .x2 = 0.0, .y2 = 1.0 };
    /// The exit curve used by WinUI's page-away transition.
    pub const exit_page = Curve{ .x1 = 0.7, .y1 = 0.0, .x2 = 1.0, .y2 = 0.5 };
    /// SplitView pane open/close spline.
    pub const split_view_pane = Curve{ .x1 = 0.0, .y1 = 0.35, .x2 = 0.15, .y2 = 1.0 };
    /// Entrance page movement spline.
    pub const entrance_page = Curve{ .x1 = 0.1, .y1 = 0.9, .x2 = 0.2, .y2 = 1.0 };
    /// NavigationView indicator grow spline (frame1).
    pub const indicator_grow = Curve{ .x1 = 0.9, .y1 = 0.1, .x2 = 1.0, .y2 = 0.2 };
    /// NavigationView indicator shrink/fade spline (frame2).
    pub const indicator_shrink = Curve{ .x1 = 0.1, .y1 = 0.9, .x2 = 0.2, .y2 = 1.0 };
    pub const hamburger_press = Curve{ .x1 = 0.167, .y1 = 0.167, .x2 = 0.0, .y2 = 1.0 };
    pub const hamburger_release_a = Curve{ .x1 = 0.85, .y1 = 0.0, .x2 = 0.75, .y2 = 1.0 };
    pub const hamburger_release_b = Curve{ .x1 = 0.35, .y1 = 0.0, .x2 = 0.0, .y2 = 1.0 };
    pub const gear_press = Curve{ .x1 = 0.167, .y1 = 0.167, .x2 = 1.0, .y2 = 1.0 };
    pub const gear_spin = Curve{ .x1 = 0.0, .y1 = 0.0, .x2 = 0.0, .y2 = 1.0 };
    pub const progress_ring = Curve{ .x1 = 0.167, .y1 = 0.167, .x2 = 0.833, .y2 = 0.833 };
    pub const progress_bar = Curve{ .x1 = 0.4, .y1 = 0.0, .x2 = 0.6, .y2 = 1.0 };
};

// ---------------------------------------------------------------------------
// Selection indicator — NavigationView::PlayIndicatorAnimations (600ms)
// ---------------------------------------------------------------------------

/// The navigation selection indicator replaces the old single travelling pill:
/// WinUI animates two separate bars. The outgoing bar stretches to cover the
/// distance, then at 200ms its position steps to the destination while its
/// height contracts and it fades out; the incoming bar grows in the same way
/// and stays opaque. Both are sampled with the same bar formula because
/// WinUI only differs in the target offset and the opacity keyframes.
pub const indicator = struct {
    pub const duration_ms: i64 = 600;
    /// WinUI pins the position/scale keyframes at 0.333 of the duration, which
    /// is the 200ms mark of the 600ms run.
    pub const pivot: f32 = 1.0 / 3.0;
    pub const switch_ms: i64 = 200;
    pub const width: f32 = 3;
    pub const height: f32 = 16;
    pub const radius: f32 = 2;

    pub const Bar = struct {
        top: f32,
        height: f32,
        alpha: f32,
    };

    /// `from_px`/`to_px` are the bar's top offsets for one visual (an outgoing
    /// visual runs from its item to the next, an incoming one from the previous
    /// item to its own).
    pub fn bar(from_px: f32, to_px: f32, outgoing: bool, elapsed_ms: i64) Bar {
        if (elapsed_ms <= 0) {
            return .{ .top = from_px, .height = height, .alpha = 1 };
        }
        const duration: f32 = @floatFromInt(duration_ms);
        const elapsed: f32 = @floatFromInt(@min(elapsed_ms, duration_ms));
        const p = elapsed / duration;

        const delta = @abs(to_px - from_px);
        const critical = delta / height + 1.0; // scale that spans the distance
        const scale = if (p < pivot)
            1.0 + (critical - 1.0) * curve.indicator_grow.at(p / pivot)
        else
            critical + (1.0 - critical) * curve.indicator_shrink.at((p - pivot) / (1.0 - pivot));

        // WinUI keys CenterPoint.Y to 0 when the bar moves down (from < to) and
        // to the full height when it moves up, so the leading edge grows first:
        // down pins the top edge, up pins the bottom edge. Offset steps at the
        // pivot at the same time, which keeps the pinned edge continuous.
        const moving_down = to_px > from_px;
        const position: f32 = if (p < pivot) from_px else to_px;
        const center: f32 = if (p < pivot)
            (if (moving_down) 0.0 else height)
        else
            (if (moving_down) height else 0.0);
        const settle = if (p < pivot) 0.0 else curve.indicator_shrink.at((p - pivot) / (1.0 - pivot));
        const alpha: f32 = if (!outgoing) 1.0 else 1.0 - settle;
        return .{
            .top = position + center * (1.0 - scale),
            .height = height * scale,
            .alpha = alpha,
        };
    }
};

// ---------------------------------------------------------------------------
// Page navigation — EntranceNavigationTransitionInfo (450ms)
// ---------------------------------------------------------------------------

pub const page = struct {
    pub const duration_ms: i64 = 450;

    pub const Transition = struct {
        opacity: Track,
        /// Vertical offset in DIP; positive moves the page down.
        translate: Track,
    };

    const fwd_in_opacity_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 1.0 / 3.0, .value = 1.0, .ease = .step },
    };
    const fwd_in_translate_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 140.0 },
        .{ .at = 1.0 / 3.0, .value = 140.0, .ease = .step },
        .{ .at = 1.0, .value = 0.0, .ease = .{ .bezier = curve.entrance_page } },
    };
    const out_opacity_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 1.0 },
        .{ .at = 1.0, .value = 0.0, .ease = .{ .bezier = curve.exit_page } },
    };
    const back_in_opacity_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 1.0 / 3.0, .value = 0.0, .ease = .step },
        .{ .at = 1.0, .value = 1.0, .ease = .{ .bezier = curve.fast_out_slow_in } },
    };
    const no_translate_keys = [_]Keyframe{.{ .at = 0.0, .value = 0.0 }};
    const back_out_translate_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 1.0, .value = 140.0, .ease = .{ .bezier = curve.entrance_page } },
    };

    /// Forward navigation: the incoming page is hidden for 150ms, then fades in
    /// while sliding the last 140 DIP; the outgoing page fades out immediately.
    pub const forward_in: Transition = .{
        .opacity = .{ .duration_ms = duration_ms, .keys = &fwd_in_opacity_keys },
        .translate = .{ .duration_ms = duration_ms, .keys = &fwd_in_translate_keys },
    };
    pub const forward_out: Transition = .{
        .opacity = .{ .duration_ms = 150, .keys = &out_opacity_keys },
        .translate = .{ .duration_ms = 150, .keys = &no_translate_keys },
    };
    /// Back navigation: the old page slides down and fades in 150ms; the new one
    /// starts fading in after 150ms and does not move.
    pub const back_in: Transition = .{
        .opacity = .{ .duration_ms = duration_ms, .keys = &back_in_opacity_keys },
        .translate = .{ .duration_ms = duration_ms, .keys = &no_translate_keys },
    };
    pub const back_out: Transition = .{
        .opacity = .{ .duration_ms = 150, .keys = &out_opacity_keys },
        .translate = .{ .duration_ms = 150, .keys = &back_out_translate_keys },
    };
};

// ---------------------------------------------------------------------------
// SplitView pane — 200ms open / 100ms close
// ---------------------------------------------------------------------------

pub const pane = struct {
    const open_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 1.0, .value = 1.0, .ease = .{ .bezier = curve.split_view_pane } },
    };
    pub const open = Track{ .duration_ms = 200, .keys = &open_keys };
    pub const close = Track{ .duration_ms = 100, .keys = &open_keys };
};

// ---------------------------------------------------------------------------
// Flyout / popup
// ---------------------------------------------------------------------------

pub const popup = struct {
    /// The placement offset WinUI applies through PopupThemeTransition.
    pub const offset: f32 = 14;

    const open_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 1.0, .value = 1.0, .ease = .{ .bezier = curve.fast_out_slow_in } },
    };
    const close_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 1.0 },
        .{ .at = 1.0, .value = 0.0, .ease = .{ .bezier = curve.linear } },
    };
    pub const open_track = Track{ .duration_ms = fast_ms, .keys = &open_keys };
    pub const close_track = Track{ .duration_ms = fast_ms, .keys = &close_keys };
};

// ---------------------------------------------------------------------------
// ScrollBar — auto-hiding expanded state
// ---------------------------------------------------------------------------

pub const scrollbar = struct {
    pub const collapsed_width: f32 = 8;
    pub const expanded_width: f32 = 12;
    pub const rest_offset: f32 = 2;
    pub const min_thumb: f32 = 30;
    pub const expand_delay_ms: i64 = 400;
    pub const collapse_delay_ms: i64 = 500;
    pub const idle_ms: i64 = 2000;
    pub const contract_at_ms: i64 = 2100;

    const expand_opacity_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 1.0, .value = 1.0, .ease = .linear },
    };
    const collapse_opacity_keys = [_]Keyframe{
        .{ .at = 0.0, .value = 1.0 },
        .{ .at = 1.0, .value = 0.0, .ease = .linear },
    };
    const width_keys = [_]Keyframe{
        .{ .at = 0.0, .value = collapsed_width },
        .{ .at = 1.0, .value = expanded_width, .ease = .{ .bezier = curve.fast_out_slow_in } },
    };
    const reverse_width_keys = [_]Keyframe{
        .{ .at = 0.0, .value = expanded_width },
        .{ .at = 1.0, .value = collapsed_width, .ease = .{ .bezier = curve.fast_out_slow_in } },
    };
    const offset_keys = [_]Keyframe{
        .{ .at = 0.0, .value = rest_offset },
        .{ .at = 1.0, .value = 0.0, .ease = .{ .bezier = curve.fast_out_slow_in } },
    };

    pub const expand_opacity = Track{ .duration_ms = 83, .delay_ms = expand_delay_ms, .keys = &expand_opacity_keys };
    pub const collapse_opacity = Track{ .duration_ms = 83, .delay_ms = collapse_delay_ms, .keys = &collapse_opacity_keys };
    pub fn expandWidth() Track {
        return .{ .duration_ms = 167, .delay_ms = expand_delay_ms, .keys = &width_keys };
    }
    pub fn collapseWidth() Track {
        return .{ .duration_ms = 167, .delay_ms = collapse_delay_ms, .keys = &reverse_width_keys };
    }
    pub fn expandOffset() Track {
        return .{ .duration_ms = 167, .delay_ms = expand_delay_ms, .keys = &offset_keys };
    }
};

// ---------------------------------------------------------------------------
// ToggleSwitch
// ---------------------------------------------------------------------------

pub const button = struct {
    pub const pressed_scale: f32 = 0.975;

    /// Pure geometry; the caller provides the eased press/release sample.
    pub fn scale(press_fraction: f32) f32 {
        return lerp(1, pressed_scale, std.math.clamp(press_fraction, 0, 1));
    }
};

pub const toggle = struct {
    /// Center-to-center travel of the knob at its normal size.
    pub const travel: f32 = 20;
    pub const knob_normal: f32 = 12;
    pub const knob_hover: f32 = 14;
    pub const knob_width_pressed: f32 = 17;
    pub const knob_height_pressed: f32 = 14;
    pub const radius: f32 = 10;
    pub const track_width: f32 = 40;
    pub const track_height: f32 = 20;
};

// ---------------------------------------------------------------------------
// ProgressRing / ProgressBar (indeterminate loops)
// ---------------------------------------------------------------------------

pub const progress_ring = struct {
    pub const duration_ms: i64 = 2000;

    pub const Frame = struct {
        rotation_deg: f32,
        trim_start: f32,
        trim_end: f32,
    };

    pub fn frame(elapsed_ms: i64) Frame {
        const phase: f32 = @floatFromInt(@mod(@max(elapsed_ms, 0), duration_ms));
        const p = phase / @as(f32, @floatFromInt(duration_ms));
        if (p <= 0.5) {
            const q = curve.progress_ring.at(p * 2.0);
            return .{
                .rotation_deg = 450.0 * q,
                .trim_start = 0.0,
                .trim_end = lerp(0.0001, 0.5, q),
            };
        }
        const q = curve.progress_ring.at((p - 0.5) * 2.0);
        return .{
            .rotation_deg = 450.0 + 450.0 * q,
            .trim_start = 0.5 * q,
            .trim_end = 0.5,
        };
    }
};

pub const progress_bar = struct {
    pub const duration_ms: i64 = 2000;

    /// Translations of the two indeterminate indicators as a fraction of the
    /// track width: the 40% bar runs -100% -> 300% over 1.5s, the 60% bar runs
    /// -150% -> 166% over 0.75s.
    pub fn indicators(elapsed_ms: i64) [2]f32 {
        const phase = @mod(@max(elapsed_ms, 0), duration_ms);
        const first = if (phase >= 1500) 3.0 else lerp(-1.0, 3.0, curve.progress_bar.at(@as(f32, @floatFromInt(phase)) / 1500.0));
        const second = if (phase >= 750) 1.66 else lerp(-1.5, 1.66, curve.progress_bar.at(@as(f32, @floatFromInt(phase)) / 750.0));
        return .{ first, second };
    }
};

// ---------------------------------------------------------------------------
// AnimatedIcon — hamburger and settings gear
// ---------------------------------------------------------------------------

pub const icon = struct {
    /// The hamburger's three 15x1 bars. The AnimatedIcon source squashes the
    /// shafts and slides the round caps inwards while pressed, then bounces
    /// slightly past the resting length when released.
    pub const hamburger = struct {
        pub const rest_length: f32 = 15;
        pub const pressed_length: f32 = 7.82;
        pub const overshoot_length: f32 = 15.72;
        pub const press_ms: i64 = 150;
        pub const release_ms: i64 = 317;

        pub fn pressLength(elapsed_ms: i64) f32 {
            return curved(rest_length, pressed_length, elapsed_ms, press_ms, curve.hamburger_press);
        }

        /// Length of one bar; `pressed_from` is the length when the release
        /// starts (the press may have been interrupted).
        pub fn releaseLength(pressed_from: f32, elapsed_ms: i64) f32 {
            if (elapsed_ms >= release_ms) return rest_length;
            if (elapsed_ms <= 0) return pressed_from;
            const overshoot_at = @divTrunc(release_ms * 18, 100);
            if (elapsed_ms <= overshoot_at) {
                const t: f32 = @floatFromInt(elapsed_ms);
                const span: f32 = @floatFromInt(overshoot_at);
                return lerp(pressed_from, overshoot_length, curve.hamburger_release_a.at(t / span));
            }
            const t: f32 = @floatFromInt(elapsed_ms - overshoot_at);
            const span: f32 = @floatFromInt(release_ms - overshoot_at);
            return lerp(overshoot_length, rest_length, curve.hamburger_release_b.at(t / span));
        }
    };

    /// Settings gear: rotates -20 degrees while pressed, then spins a full turn
    /// on release and resets to zero once the spin lands.
    pub const gear = struct {
        pub const pressed_deg: f32 = -20;
        pub const press_ms: i64 = 150;
        pub const spin_ms: i64 = 650;

        pub const State = union(enum) { idle, pressed: i64, spinning: i64 };

        pub fn running(state: State, now: i64, motion: Mode) bool {
            if (motion == .reduced) return false;
            return switch (state) {
                .idle => false,
                .pressed => |start| now - start < press_ms,
                .spinning => |start| now - start < spin_ms,
            };
        }

        pub fn fraction(state: State, now: i64, motion: Mode) f32 {
            const angle = switch (state) {
                .idle => return 0,
                .pressed => |start| if (motion == .reduced) pressed_deg else pressAngle(@max(0, now - start)),
                .spinning => |start| if (running(state, now, motion)) spinAngle(@max(0, now - start)) else return 0,
            };
            return angle / 360;
        }

        pub fn pressAngle(elapsed_ms: i64) f32 {
            return curved(0.0, pressed_deg, elapsed_ms, press_ms, curve.gear_press);
        }

        pub fn spinAngle(elapsed_ms: i64) f32 {
            return curved(pressed_deg, 360.0, elapsed_ms, spin_ms, curve.gear_spin);
        }
    };
};

test "track interpolates across keyframes and settles on the last value" {
    const keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 0.5, .value = 10.0, .ease = .linear },
        .{ .at = 1.0, .value = 20.0, .ease = .linear },
    };
    const track = Track{ .duration_ms = 1000, .keys = &keys };
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), track.sample(0, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), track.sample(500, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), track.sample(1000, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), track.sample(1500, .full), 0.001);
    try std.testing.expect(!track.running(1000));
    try std.testing.expect(track.running(999));
}

test "step keyframes hold the previous value until their own time" {
    const keys = [_]Keyframe{
        .{ .at = 0.0, .value = 0.0 },
        .{ .at = 0.333, .value = 1.0, .ease = .step },
    };
    const track = Track{ .duration_ms = 450, .keys = &keys };
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), track.sample(100, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), track.sample(149, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), track.sample(150, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), track.sample(450, .full), 0.001);
}

test "reduced mode keeps the delay and snaps the value" {
    const track = anim_scrollbar_probe;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), track.sample(0, .reduced), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), track.sample(400, .reduced), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), track.sample(401, .reduced), 0.001);
}

const anim_scrollbar_probe = scrollbar.expand_opacity;

test "indicator spans the distance at the pivot and fades while contracting" {
    // Moving down from y=0 to y=80 over a 16px high bar.
    const mid = indicator.bar(0, 80, true, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), mid.top, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 96.0), mid.height, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), mid.alpha, 0.001);
    const late = indicator.bar(0, 80, true, 400);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), late.top + (late.height - 16.0), 0.5);
    try std.testing.expect(late.alpha < 1.0);
    const done = indicator.bar(0, 80, true, 600);
    try std.testing.expectApproxEqAbs(@as(f32, 80.0), done.top, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 16.0), done.height, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), done.alpha, 0.001);
    // The incoming bar never fades.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), indicator.bar(-80, 0, false, 400).alpha, 0.001);
}

test "indicator leads with the destination-facing edge" {
    // Downward (from < to): CenterPoint stays 0, so the top edge is pinned at
    // the old row while the bottom edge stretches toward the destination.
    const down = indicator.bar(0, 80, true, 150);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), down.top, 0.001);
    try std.testing.expect(down.top + down.height > 16.0);
    // Upward (from > to): CenterPoint starts at the bar height, so the bottom
    // edge is pinned at the old bottom while the top edge stretches up.
    const up = indicator.bar(80, 0, true, 150);
    try std.testing.expectApproxEqAbs(@as(f32, 96.0), up.top + up.height, 0.01);
    try std.testing.expect(up.top < 80.0);
    // At the pivot the two keyframe sets meet: the stretched bar covers the
    // old row through the destination row on both directions.
    const down_pivot = indicator.bar(0, 80, true, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), down_pivot.top, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 96.0), down_pivot.top + down_pivot.height, 0.01);
    const up_pivot = indicator.bar(80, 0, true, 200);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), up_pivot.top, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 96.0), up_pivot.top + up_pivot.height, 0.01);
}

test "page entrance hides the incoming page for 150ms then fades it in" {
    const t = page.forward_in;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), t.opacity.sample(0, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), t.opacity.sample(149, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), t.opacity.sample(150, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 140.0), t.translate.sample(150, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), t.translate.sample(450, .full), 0.001);
    try std.testing.expect(page.forward_out.opacity.sample(150, .full) <= 0.001);
}

test "pane opens in 200ms and closes in 100ms" {
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), pane.open.sample(200, .full), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), pane.close.sample(100, .full), 0.001);
    const half = pane.open.sample(100, .full);
    try std.testing.expect(half > 0.5);
    try std.testing.expect(half < 1.0);
}

test "hamburger squashes on press and overshoots on release" {
    try std.testing.expectApproxEqAbs(icon.hamburger.pressed_length, icon.hamburger.pressLength(150), 0.01);
    try std.testing.expect(icon.hamburger.pressLength(75) < icon.hamburger.rest_length);
    try std.testing.expect(icon.hamburger.releaseLength(icon.hamburger.pressed_length, 60) > icon.hamburger.rest_length);
    try std.testing.expectApproxEqAbs(icon.hamburger.rest_length, icon.hamburger.releaseLength(icon.hamburger.pressed_length, 317), 0.01);
}

test "gear presses to -20 degrees and spins a full turn" {
    try std.testing.expectApproxEqAbs(@as(f32, -20.0), icon.gear.pressAngle(150), 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 360.0), icon.gear.spinAngle(650), 0.01);
    try std.testing.expect(icon.gear.spinAngle(300) > 0.0);
    const spin: icon.gear.State = .{ .spinning = 20 };
    try std.testing.expect(icon.gear.running(spin, 669, .full));
    try std.testing.expectEqual(@as(f32, 0), icon.gear.fraction(spin, 670, .full));
    try std.testing.expectEqual(@as(f32, 0), icon.gear.fraction(spin, 20, .reduced));
}

test "progress ring and bar loop on their source periods" {
    const ring = progress_ring.frame(1000);
    try std.testing.expectApproxEqAbs(@as(f32, 450.0), ring.rotation_deg, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), ring.trim_end, 0.01);
    try std.testing.expect(progress_ring.frame(1990).rotation_deg > 895.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), progress_ring.frame(2000).rotation_deg, 0.001);

    const bars = progress_bar.indicators(1500);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), bars[0], 0.01);
    try std.testing.expect(progress_bar.indicators(1999)[0] == 3.0);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), progress_bar.indicators(2000)[0], 0.001);
}

test "button press scales linearly from normal to the clamped pressed size" {
    try std.testing.expectEqual(@as(f32, 1), button.scale(-1));
    try std.testing.expectApproxEqAbs(@as(f32, 0.9875), button.scale(0.5), 0.00001);
    try std.testing.expectEqual(@as(f32, 0.975), button.scale(2));
}
