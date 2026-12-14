//! Fold requests raised by one input dispatch into one ElementSoundPlayer cue.
const std = @import("std");
const sound = @import("win32").sound;
pub const Cue = sound.Cue;
pub const Failure = struct { cue: Cue, reason: sound.PlayError };
pub const State = struct {
    pending: ?Cue = null,
    worker: ?std.Io.Future(void) = null,
    inbox: Inbox = .{},
};

// Single-slot mailbox: rapid interactions supersede stale sounds. Only the worker
// owns the player. The lock never spans filesystem or WinMM calls.
const Inbox = struct {
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Event = .unset,
    latest: ?Cue = null,
    failure: ?Failure = null,
};

fn playRequested(inbox: *Inbox, io: std.Io) void {
    var player: sound.Player = .{};
    defer sound.deinit(&player);
    while (true) {
        inbox.ready.wait(io) catch return; // canceled on mute or window shutdown
        const cue = take: {
            inbox.mutex.lock(io) catch return;
            defer inbox.mutex.unlock(io);
            inbox.ready.reset();
            const cue = inbox.latest orelse continue;
            inbox.latest = null;
            break :take cue;
        };
        sound.play(&player, cue, io) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                // Hand errors back to the host without waking up an idle UI or logging across threads.
                inbox.mutex.lockUncancelable(io);
                defer inbox.mutex.unlock(io);
                inbox.failure = .{ .cue = cue, .reason = err };
            },
        };
    }
}

fn rank(cue: Cue) u8 {
    return switch (cue) {
        .focus => 0,
        .invoke => 1,
        .show, .hide => 2,
        .move_previous, .move_next => 3,
        .go_back => 4,
    };
}

/// WinUI gives the most specific interaction priority, breaking ties with the latest request.
pub fn request(state: *State, cue: Cue) void {
    if (state.pending) |current| if (rank(current) > rank(cue)) return;
    state.pending = cue;
}

/// Call after input, never from paint. The state must remain at a stable address until deinit.
/// File reads and PlaySound run on one lazily started task, not on the window thread.
/// Returns a previous playback failure, if any. Starting the task can fail synchronously.
pub fn flush(state: *State, io: std.Io, mode: enum { muted, enabled }) std.Io.ConcurrentError!?Failure {
    if (mode == .muted) return deinit(state, io);
    const cue = state.pending orelse return null;
    state.pending = null;
    if (state.worker == null) state.worker = try io.concurrent(playRequested, .{ &state.inbox, io });
    // Only the small cue slot is protected. Shutdown runs on this same dispatch thread.
    state.inbox.mutex.lockUncancelable(io);
    defer state.inbox.mutex.unlock(io);
    state.inbox.latest = cue;
    state.inbox.ready.set(io);
    defer state.inbox.failure = null;
    return state.inbox.failure;
}

/// Cancel the wait and join before releasing the host's storage. Idempotent.
pub fn deinit(state: *State, io: std.Io) ?Failure {
    if (state.worker) |*worker| worker.cancel(io);
    defer state.* = .{};
    return state.inbox.failure;
}

test "a back action wins over closing a menu, invoking an item and moving focus" {
    var state: State = .{};
    defer _ = deinit(&state, std.testing.io);
    request(&state, .focus);
    request(&state, .invoke);
    request(&state, .show);
    request(&state, .hide);
    try std.testing.expectEqual(Cue.hide, state.pending.?);
    request(&state, .go_back);
    request(&state, .move_previous);
    request(&state, .invoke);
    try std.testing.expectEqual(Cue.go_back, state.pending.?);
    try std.testing.expect(try flush(&state, std.testing.io, .muted) == null);
    try std.testing.expect(state.pending == null and state.worker == null);
    try std.testing.expect(try flush(&state, std.testing.io, .enabled) == null);
}
