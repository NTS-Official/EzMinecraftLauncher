//! Opt-in integration check. Download checksum-verified metadata into a temporary
//! directory only; never write to a player's game, install Java, or spawn a game.
const std = @import("std");
const mc = @import("emcl");
const manifest = mc.version_manifest;
const Task = mc.scheduler.DownloadTask;
const gpa = std.testing.allocator;

fn fetchMetadata(transport: mc.scheduler.HttpTransport, tasks: []const Task) !void {
    const batch = try mc.scheduler.run(gpa, tasks, transport, .{});
    if (batch.first_failure) |failed| {
        std.log.err("metadata: {s} ({s})", .{ failed.task.url, @errorName(failed.err) });
        return failed.err;
    }
    try std.testing.expectEqual(tasks.len, batch.succeeded);
}

test "Mojang vanilla release profiles produce complete Windows x64 launch plans" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const root = try mc.io_fs.Dir.fromRaw(tmp.dir).realpathAlloc(arena, ".");
    var dirs = try mc.paths.GameDirs.init(arena, root);
    const transport = try mc.scheduler.defaultTransport(gpa);
    defer transport.deinit(gpa);
    const catalog = try manifest.fetchCatalog(gpa, arena, mc.installer.default_manifest_url);
    var ids: std.ArrayList([]const u8) = .empty;
    var profiles: std.ArrayList(Task) = .empty;
    for (catalog.entries) |entry| {
        if (entry.kind != .release) continue;
        if (!std.mem.startsWith(u8, entry.id, "1.") and !std.mem.startsWith(u8, entry.id, "26.")) continue;
        try std.testing.expect(manifest.isVanillaEntry(entry));
        try ids.append(arena, entry.id);
        try profiles.append(arena, .{
            .url = entry.url,
            .dest_path = try dirs.versionJson(entry.id),
            .expected_sha1 = mc.assets.decodeHexSha1(entry.sha1 orelse return error.NoDigest) orelse return error.BadDigest,
            .required = true,
        });
    }
    try std.testing.expect(ids.items.len != 0 and std.mem.startsWith(u8, ids.items[0], "26."));
    try std.testing.expectEqualStrings("1.0", ids.items[ids.items.len - 1]);
    try fetchMetadata(transport, profiles.items);
    const local = try manifest.listInstalled(arena, &dirs);
    try std.testing.expectEqual(ids.items.len, local.items.len);
    var indexes: std.array_hash_map.Auto([20]u8, Task) = .empty;
    var components: std.StringHashMapUnmanaged(u32) = .empty;
    for (ids.items) |id| {
        errdefer std.log.err("version: {s}", .{id});
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const profile = try mc.pipeline.readVersion(a, &dirs, id);
        try std.testing.expectEqualStrings(id, profile.id);
        const plan = try mc.launch_plan.planLaunch(a, &dirs, profile, id, root, .{ .os = .windows, .arch = .x86_64, .os_version = "10.0" });
        const component = plan.java_component orelse return error.NoComponent;
        const major = plan.java_major orelse return error.NoMajorVersion;
        const slot = try components.getOrPut(arena, component);
        if (slot.found_existing) {
            try std.testing.expectEqual(slot.value_ptr.*, major);
        } else {
            slot.key_ptr.* = try arena.dupe(u8, component);
            slot.value_ptr.* = major;
        }
        const client = plan.client orelse return error.NoClient;
        try std.testing.expect(client.sha1 != null and client.size != null);
        if (plan.native_plan == .extract) {
            for (plan.native_plan.extract) |jar| try std.testing.expect(jar.url.len > 0 and jar.sha1 != null);
        }
        try std.testing.expect(plan.classpath.len > 0 and plan.main_class.len > 0);
        for (plan.classpath) |jar| try std.testing.expect(jar.url != null and jar.sha1 != null);
        try std.testing.expect(plan.jvm_args.len != 0 and plan.game_args.len != 0);
        var unknown: std.ArrayList([]const u8) = .empty;
        for ([_][]const []const u8{ plan.jvm_args, plan.game_args }) |args| {
            _ = try mc.args.expandAll(a, args, .{}, &unknown);
        }
        try std.testing.expectEqual(0, unknown.items.len);
        const assets = plan.assets;
        const hash = mc.assets.decodeHexSha1(assets.index_sha1 orelse return error.NoDigest) orelse return error.BadDigest;
        if (indexes.contains(hash)) continue;
        try std.testing.expect(manifest.isSafeVersionId(assets.index_id));
        try indexes.put(arena, hash, .{
            .url = try arena.dupe(u8, assets.index_url orelse return error.NoAssetIndex),
            .dest_path = try dirs.assetIndexJson(assets.index_id),
            .expected_sha1 = hash,
            .expected_size = assets.index_size,
            .required = true,
        });
    }
    try fetchMetadata(transport, indexes.values());
    for (indexes.values()) |task| {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const bytes = try mc.io_fs.cwd().readFileAlloc(a, task.dest_path, 64 * 1024 * 1024);
        const index = try mc.assets.parse(a, bytes);
        const missing = try mc.assets.collectMissing(a, index, dirs.assets_objects);
        try std.testing.expect(missing.len > 0 and missing.len <= index.objects.len);
        if (index.is_virtual or index.map_to_resources) {
            const with_paths = try mc.assets.parseWithPathedObjects(a, bytes);
            try std.testing.expectEqual(index.objects.len, with_paths.paths.len);
        }
    }
    const runtimes = try mc.download.fetchBody(gpa, mc.runtime.all_manifest_url, 8 * 1024 * 1024);
    defer gpa.free(runtimes);
    var entries = components.iterator();
    while (entries.next()) |entry| {
        var plan = try mc.runtime.fetchPlan(gpa, entry.key_ptr.*, .{ .platform = .windows_x64, .index_json = runtimes });
        defer plan.deinit();
        var has_release = false;
        var has_executable = false;
        for (plan.files) |file| {
            if (file.size == 0) continue;
            if (std.mem.eql(u8, file.path, "release")) has_release = true;
            if (std.mem.eql(u8, file.path, "bin/javaw.exe")) has_executable = true;
        }
        try std.testing.expect(has_release and has_executable);
    }
}
