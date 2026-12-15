//! Vanilla Minecraft version JSON parsing (1.x era shapes through 26.x).
//!
//! Mirrors the semantics of Prism Launcher's `launcher/minecraft/Rule.cpp`,
//! `RuntimeContext.h`, `GradleSpecifier.h` and `Library.cpp`:
//!   - `os.name` / `os.arch` / `os.version` rules (os.version is a small
//!     regex subset; rules defer when the OS version is unknown)
//!   - legacy `natives` maps (with `${arch}` substitution) resolving to
//!     `downloads.classifiers` artifacts or derived gradle paths
//!   - no library-level `extract` handling here beyond the exclude list
//!     capture; the natives executor applies it
//!   - modern `arguments` and legacy `minecraftArguments` both normalize
//!     into `jvm_args` / `game_args` argument entries
//!
//! The result is loader-neutral data (see `launch_plan.zig`): nothing in the
//! download or launch machinery should have to look at Mojang JSON fields.
//!
//! Slices returned by `parse` point into the arena the caller passes in, so
//! there is no separate deinit: free the arena and everything goes away.

const std = @import("std");
const builtin = @import("builtin");
const jsonz = @import("jsonz");
const manifest = @import("version_manifest.zig");

pub const Error = error{
    NotAnObject,
    MissingField,
    WrongType,
    InvalidRule,
};

pub const Os = enum { windows, linux, osx, unknown };

pub const Arch = enum { x86_64, aarch64, x86, unknown };

pub const Target = struct {
    os: Os,
    arch: Arch,
    /// OS version string for `os.version` rules (regex). Empty means unknown:
    /// any rule naming it defers rather than matching.
    os_version: []const u8 = "",

    pub fn current() Target {
        // Windows 10 and 11 both expose kernel 10.0. The official profiles
        // use ^10\. to select the old LWJGL Windows compatibility arguments.
        const version = if (builtin.os.tag == .windows and std.os.windows.peb().OSMajorVersion == 10) "10.0" else "";
        return .{ .os = currentOs(), .arch = currentArch(), .os_version = version };
    }

    /// Copy with a known OS version string (test helper).
    pub fn withVersion(self: Target, v: []const u8) Target {
        var copy = self;
        copy.os_version = v;
        return copy;
    }

    /// Prism's `RuntimeContext::getClassifier()`, e.g. "windows-x86_64".
    pub fn classifier(self: Target) []const u8 {
        return switch (self.os) {
            .windows => switch (self.arch) {
                .aarch64 => "windows-arm64",
                else => "windows-x86_64",
            },
            .linux => switch (self.arch) {
                .aarch64 => "linux-arm64",
                else => "linux-x86_64",
            },
            .osx => switch (self.arch) {
                .aarch64 => "osx-arm64",
                else => "osx-x86_64",
            },
            .unknown => "unknown",
        };
    }

    /// The classifier suffix 26.x uses for this platform's native jars,
    /// e.g. "natives-windows" or "natives-windows-arm64".
    pub fn nativeClassifier(self: Target) []const u8 {
        return switch (self.os) {
            .windows => switch (self.arch) {
                .aarch64 => "natives-windows-arm64",
                else => "natives-windows",
            },
            .linux => switch (self.arch) {
                .aarch64 => "natives-linux-arm64",
                else => "natives-linux",
            },
            .osx => switch (self.arch) {
                .aarch64 => "natives-macos-arm64",
                else => "natives-macos",
            },
            .unknown => "natives-unknown",
        };
    }
};

pub fn currentOs() Os {
    return switch (builtin.target.os.tag) {
        .windows => .windows,
        .linux => .linux,
        .macos => .osx,
        else => .unknown,
    };
}

pub fn currentArch() Arch {
    return switch (builtin.target.cpu.arch) {
        .x86_64 => .x86_64,
        .aarch64 => .aarch64,
        .x86 => .x86,
        else => .unknown,
    };
}

/// "windows" / "linux" / "osx", as spelled in version JSON.
pub fn osName(os: Os) []const u8 {
    return switch (os) {
        .windows => "windows",
        .linux => "linux",
        .osx => "osx",
        .unknown => "unknown",
    };
}

/// "x86" / "x86_64" / "arm64", as spelled in `os.arch` rules (Mojang uses
/// the JVM-reported `os.arch` values; 64-bit JVMs report `x86_64` on Windows
/// and `aarch64` on ARM).
pub fn archName(arch: Arch) []const u8 {
    return switch (arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        .x86 => "x86",
        .unknown => "unknown",
    };
}

/// JVM bitness for `${arch}` substitution in legacy `natives` classifier
/// patterns: "32" or "64".
pub fn archBits(arch: Arch) []const u8 {
    return switch (arch) {
        .x86 => "32",
        else => "64",
    };
}

// ---------------------------------------------------------------------------
// Minimal regex subset for os.version rules
// ---------------------------------------------------------------------------

/// Matches Mojang's `os.version` regexes. The manifests only ever use a
/// small subset (literals, `.`, `\\.`, `^` / `$` anchors, `[a-b]` classes,
/// `*` / `+` quantifiers), so a compact backtracking matcher covers them
/// without pulling in a regex library. Unknown escapes make the pattern
/// non-matching rather than silently literal.
pub fn matchPattern(pattern: []const u8, text: []const u8) bool {
    // Anchored patterns only try offset 0; otherwise every offset is tried.
    if (pattern.len > 0 and pattern[0] == '^') {
        return matchHere(pattern[1..], text);
    }
    var start: usize = 0;
    while (true) {
        if (matchHere(pattern, text[start..])) return true;
        if (start == text.len) return false;
        start += 1;
    }
}

fn matchHere(pattern: []const u8, text: []const u8) bool {
    if (pattern.len == 0) return true; // end of pattern: accept
    if (pattern[0] == '$' and pattern.len == 1) return text.len == 0;

    // Quantifier on the current atom. The quantifier marker sits directly
    // after the atom, so for multi-char atoms (`[0-9]+`, `\d+`) its offset is
    // `atom_len`, not 1.
    const atom_len = atomLen(pattern);
    if (atom_len == 0) return false; // malformed atom (e.g. trailing backslash)
    const quantified = pattern.len > atom_len and
        (pattern[atom_len] == '*' or pattern[atom_len] == '+');
    const min: usize = if (quantified and pattern[atom_len] == '+') 1 else 0;

    if (quantified) {
        // Greedy: consume as many matching atoms as possible, then backtrack.
        var count: usize = 0;
        var consumed: usize = 0;
        while (matchAtom(pattern[0..atom_len], text[consumed..])) |n| {
            count += 1;
            consumed += n;
            if (consumed >= text.len and n == 0) break;
            if (n == 0) break; // zero-width atom would loop forever
        }
        if (count < min) return false;
        // Continuation starts after the quantifier marker, which sits one
        // whole atom past the start — not a fixed offset of 2.
        var used = consumed;
        while (true) {
            if (matchHere(pattern[atom_len + 1 ..], text[used..])) return true;
            if (used == 0 or count == 0) return false;
            used -= lastAtomLen(pattern[0..atom_len], text[0..used]) orelse return false;
            count -= 1;
        }
    }

    if (matchAtom(pattern[0..atom_len], text)) |n| {
        return matchHere(pattern[atom_len..], text[n..]);
    }
    return false;
}

fn atomLen(pattern: []const u8) usize {
    return switch (pattern[0]) {
        '\\' => if (pattern.len < 2) 0 else 2,
        '[' => if (std.mem.findScalar(u8, pattern[1..], ']')) |close| close + 2 else 0,
        else => 1,
    };
}

/// Matches one atom against the start of `text`; returns consumed length.
fn matchAtom(atom: []const u8, text: []const u8) ?usize {
    if (text.len == 0 and !(atom.len == 1 and atom[0] == '$')) return null;
    return switch (atom[0]) {
        '\\' => switch (atom[1]) {
            '.', '\\' => if (text[0] == atom[1]) 1 else null,
            'd' => if (std.ascii.isDigit(text[0])) 1 else null,
            'w' => if (std.ascii.isAlphanumeric(text[0]) or text[0] == '_') 1 else null,
            else => null, // unsupported escape: never matches
        },
        '.' => 1,
        '[' => if (matchClass(atom, text[0])) 1 else null,
        '^' => if (false) null else null, // anchor handled by caller; unreachable here
        else => if (text[0] == atom[0]) 1 else null,
    };
}

/// Length the last consumed atom took inside `text`, for backtracking a
/// quantifier one step.
fn lastAtomLen(atom: []const u8, text: []const u8) ?usize {
    if (text.len == 0) return null;
    return switch (atom[0]) {
        '\\', '.' => 1,
        '[' => if (matchClass(atom, text[text.len - 1])) 1 else null,
        else => if (text[text.len - 1] == atom[0]) 1 else null,
    };
}

fn matchClass(class: []const u8, c: u8) bool {
    var body = class[1 .. class.len - 1];
    var negate = false;
    if (body.len > 0 and body[0] == '^') {
        negate = true;
        body = body[1..];
    }
    var matched = false;
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '\\' and i + 1 < body.len) {
            if (body[i + 1] == c) matched = true;
            i += 2;
            continue;
        }
        if (i + 2 < body.len and body[i + 1] == '-') {
            if (body[i] <= c and c <= body[i + 2]) matched = true;
            i += 3;
            continue;
        }
        if (body[i] == c) matched = true;
        i += 1;
    }
    return matched != negate;
}

// ---------------------------------------------------------------------------
// Rules
// ---------------------------------------------------------------------------

pub const Rule = struct {
    allow: bool,
    os_name: ?[]const u8 = null,
    os_arch: ?[]const u8 = null,
    os_version: ?[]const u8 = null,
    /// A rule mentioning `features` cannot be evaluated here (feature support
    /// is out of scope), so the entry carrying it is dropped entirely.
    has_features: bool = false,
};

/// Prism's `Rule::apply`: returns null when the rule defers (does not match
/// the current OS), otherwise the rule's action.
pub fn ruleResult(rule: Rule, target: Target) ?bool {
    if (rule.os_name) |name| {
        if (!std.mem.eql(u8, name, osName(target.os))) return null;
    }
    if (rule.os_arch) |arch| {
        if (!std.mem.eql(u8, arch, archName(target.arch))) return null;
    }
    if (rule.os_version) |pattern| {
        // Unknown OS version defers: the rule cannot be evaluated, so it must
        // not decide the outcome either way.
        if (target.os_version.len == 0) return null;
        if (!matchPattern(pattern, target.os_version)) return null;
    }
    return rule.allow;
}

/// Prism's `Library::isActive` rule part: no rules means allow; otherwise the
/// last non-deferring rule wins and it must be an allow.
pub fn rulesAllow(rules: []const Rule, target: Target) bool {
    if (rules.len == 0) return true;
    var result = false; // Prism starts from Rule::Disallow
    for (rules) |rule| {
        if (ruleResult(rule, target)) |value| result = value;
    }
    return result;
}

pub fn rulesHaveFeatures(rules: []const Rule) bool {
    for (rules) |rule| {
        if (rule.has_features) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Gradle coordinates
// ---------------------------------------------------------------------------

pub const Gradle = struct {
    group: []const u8,
    artifact: []const u8,
    version: []const u8,
    classifier: ?[]const u8 = null,
    extension: ?[]const u8 = null,

    /// `artifact-version[-classifier].extension`
    pub fn fileName(self: Gradle, allocator: std.mem.Allocator) ![]const u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);
        try buf.appendSlice(allocator, self.artifact);
        try buf.append(allocator, '-');
        try buf.appendSlice(allocator, self.version);
        if (self.classifier) |c| {
            try buf.append(allocator, '-');
            try buf.appendSlice(allocator, c);
        }
        try buf.append(allocator, '.');
        try buf.appendSlice(allocator, self.extension orelse "jar");
        return buf.toOwnedSlice(allocator);
    }

    /// `group/artifact/version/fileName`, the on-disk layout under libraries/.
    /// Separators are platform-native, like Prism's `FS::PathCombine`.
    pub fn toPath(self: Gradle, allocator: std.mem.Allocator) ![]const u8 {
        const name = try self.fileName(allocator);
        defer allocator.free(name);

        var group_dir = std.ArrayList(u8).empty;
        defer group_dir.deinit(allocator);
        for (self.group) |ch| {
            try group_dir.append(allocator, if (ch == '.') std.Io.Dir.path.sep else ch);
        }

        return std.Io.Dir.path.join(allocator, &.{
            group_dir.items,
            self.artifact,
            self.version,
            name,
        });
    }

    /// `group/artifact/version/fileName` with `/` separators, the layout used
    /// inside library download URLs (and in Mojang's own `path` hints).
    pub fn toPathForward(self: Gradle, arena: std.mem.Allocator) ![]const u8 {
        const name = try self.fileName(arena);
        defer arena.free(name);

        var group_dir = std.ArrayList(u8).empty;
        defer group_dir.deinit(arena);
        for (self.group) |ch| {
            try group_dir.append(arena, if (ch == '.') '/' else ch);
        }

        return std.mem.concat(arena, u8, &.{
            group_dir.items, "/", self.artifact, "/", self.version, "/", name,
        });
    }
};

/// Parses `group:artifact:version[:classifier][@extension]` exactly like
/// Prism's `GradleSpecifier`. Returns slices into `name`.
pub fn parseGradle(name: []const u8) !Gradle {
    var rest = name;
    var extension: ?[]const u8 = null;
    if (std.mem.findScalar(u8, rest, '@')) |at| {
        extension = rest[at + 1 ..];
        rest = rest[0..at];
        if (extension.?.len == 0) extension = null;
    }

    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, rest, ':');
    while (it.next()) |part| {
        if (count == parts.len) return Error.InvalidRule;
        parts[count] = part;
        count += 1;
    }
    if (count < 3) return Error.InvalidRule;

    return .{
        .group = parts[0],
        .artifact = parts[1],
        .version = parts[2],
        .classifier = if (count >= 4 and parts[3].len > 0) parts[3] else null,
        .extension = extension,
    };
}

// ---------------------------------------------------------------------------
// Libraries
// ---------------------------------------------------------------------------

pub const ClassifierArtifact = struct {
    /// The classifier key inside `downloads.classifiers`, e.g.
    /// `natives-windows-${arch}` (before substitution) or a concrete name.
    classifier: []const u8,
    path_hint: ?[]const u8 = null,
    url: ?[]const u8 = null,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
};

pub const OsNativesEntry = struct {
    /// Key from the legacy `natives` map: "linux" / "osx" / "windows".
    os: []const u8,
    /// Classifier pattern, possibly containing `${arch}`.
    classifier: []const u8,
};

/// One resolved natives bundle for the current target, ready to be turned
/// into a download task plus an extraction job by any executor.
pub const NativeArtifact = struct {
    url: []const u8,
    /// Path relative to `libraries/`.
    rel_path: []const u8,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
    /// `extract.exclude` prefixes from the library entry; empty when absent.
    exclude: []const []const u8 = &.{},
};

pub const Library = struct {
    name: []const u8,
    gradle: Gradle,
    /// Classifier-only downloads do not imply a plain Maven jar.
    has_artifact: bool = true,
    rules: []const Rule = &.{},
    /// `downloads.artifact.path`, when Mojang provides it. Preferred over the
    /// derived gradle path because it is authoritative.
    path_hint: ?[]const u8 = null,
    url: ?[]const u8 = null,
    sha1: ?[]const u8 = null,
    size: ?u64 = null,
    /// The library's own repository base (`"url"` field), used by pre-1.6-era
    /// libraries that carry no `downloads` block. Empty means the official
    /// repository.
    url_base: []const u8 = "",
    /// `downloads.classifiers`, for legacy natives bundles.
    classifiers: []const ClassifierArtifact = &.{},
    /// Legacy `natives` map entries (`{ "windows": "natives-windows" }`).
    /// Empty when the library has no map.
    natives_map: []const OsNativesEntry = &.{},
    /// `extract.exclude` prefixes for the natives extraction.
    extract_exclude: []const []const u8 = &.{},

    /// True when the entry carries a legacy `natives` map, i.e. the natives
    /// live in a separate classifier artifact that has to be unzipped into
    /// the natives folder before java starts (Prism's `Library::isNative()`).
    /// 26.x has no such maps: its `natives-windows` artifacts are ordinary
    /// classpath jars whose DLLs LWJGL extracts itself.
    pub fn hasNativesMap(self: Library) bool {
        return self.natives_map.len != 0;
    }

    pub fn isActive(self: Library, target: Target) bool {
        if (!rulesAllow(self.rules, target)) return false;
        if (self.nativeClassifier()) |classifier| {
            // 26.x ships x86_64 and arm64 natives with identical rules, so the
            // classifier suffix is the only way to tell them apart.
            if (!std.mem.eql(u8, classifier, target.nativeClassifier())) return false;
        }
        return true;
    }

    /// The `natives-<x>` classifier when this artifact is a natives bundle.
    pub fn nativeClassifier(self: Library) ?[]const u8 {
        const classifier = self.gradle.classifier orelse return null;
        if (!std.mem.startsWith(u8, classifier, "natives-")) return null;
        return classifier;
    }

    /// Path relative to `libraries/`. Caller owns the result.
    pub fn relativePath(self: Library, allocator: std.mem.Allocator) ![]const u8 {
        if (self.path_hint) |hint| return allocator.dupe(u8, hint);
        return self.gradle.toPath(allocator);
    }

    /// The name to place on the classpath. Caller owns the result.
    pub fn fileName(self: Library, allocator: std.mem.Allocator) ![]const u8 {
        if (self.path_hint) |hint| {
            return allocator.dupe(u8, std.Io.Dir.path.basename(hint));
        }
        return self.gradle.fileName(allocator);
    }

    /// Download URL for the classpath artifact. When the JSON gives one it is
    /// authoritative; otherwise it is derived from the library's repository
    /// base (pre-1.6-era libraries) over the gradle path with `/` separators.
    pub fn artifactUrl(self: Library, allocator: std.mem.Allocator) !?[]const u8 {
        if (!self.has_artifact) return null;
        if (self.url) |u| return u;
        if (self.path_hint) |hint| {
            return try self.joinUrlBase(allocator, hint);
        }
        const path = try self.gradle.toPathForward(allocator);
        defer allocator.free(path);
        return try self.joinUrlBase(allocator, path);
    }

    fn joinUrlBase(self: Library, allocator: std.mem.Allocator, tail: []const u8) ![]const u8 {
        const base = if (self.url_base.len > 0) self.url_base else "https://libraries.minecraft.net/";
        return try std.mem.concat(allocator, u8, &.{ base, if (base.len > 0 and base[base.len - 1] != '/') "/" else "", tail });
    }

    /// The gradle specifier with `classifier` appended, allocated in `arena`.
    fn gradleWithClassifier(self: Library, arena: std.mem.Allocator, classifier: []const u8) !Gradle {
        const name = try std.mem.concat(arena, u8, &.{
            self.gradle.group, ":", self.gradle.artifact, ":", self.gradle.version, ":", classifier,
        });
        var gradle = try parseGradle(name);
        gradle.extension = self.gradle.extension;
        return gradle;
    }
};

/// Resolves `lib`'s legacy natives bundle for `target`; all returned strings
/// live in `arena`. Returns null when the library has no `natives` map or no
/// map entry for the current OS.
pub fn nativeArtifact(lib: Library, target: Target, arena: std.mem.Allocator) !?NativeArtifact {
    if (!lib.hasNativesMap()) return null;

    // The map key must match the current OS, else this library simply has
    // no natives here.
    var pattern: ?[]const u8 = null;
    for (lib.natives_map) |entry| {
        if (std.mem.eql(u8, entry.os, osName(target.os))) pattern = entry.classifier;
    }
    const classifier_pattern = pattern orelse return null;

    // `${arch}` substitution, as Prism's classifier handling does.
    const arch_bits = archBits(target.arch);
    const classifier = if (std.mem.find(u8, classifier_pattern, "${arch}")) |at|
        try std.mem.concat(arena, u8, &.{
            classifier_pattern[0..at],
            arch_bits,
            classifier_pattern[at + "${arch}".len ..],
        })
    else
        classifier_pattern;

    // Authoritative `downloads.classifiers` entry first: its fields are
    // copied straight into the result.
    for (lib.classifiers) |candidate| {
        if (!std.mem.eql(u8, candidate.classifier, classifier)) continue;
        if (candidate.url == null) return null;
        const rel = candidate.path_hint orelse blk: {
            const derived = try lib.gradleWithClassifier(arena, classifier);
            break :blk try derived.toPathForward(arena);
        };
        return .{
            .url = candidate.url.?,
            .rel_path = rel,
            .sha1 = candidate.sha1,
            .size = candidate.size,
            .exclude = lib.extract_exclude,
        };
    }

    // Fall back to a derived gradle artifact over the library's base URL.
    const derived = try lib.gradleWithClassifier(arena, classifier);
    const rel = try derived.toPathForward(arena);
    return .{
        .url = try lib.joinUrlBase(arena, rel),
        .rel_path = rel,
        .sha1 = null,
        .size = null,
        .exclude = lib.extract_exclude,
    };
}

// ---------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------

pub const ArgEntry = struct {
    /// One or more argument strings; a single JSON string is a one-element list.
    values: []const []const u8,
    rules: []const Rule = &.{},
};

/// Expands argument entries: entries whose rules reference `features` are
/// dropped, the rest are kept when their rules allow the target.
pub fn collectArgs(
    allocator: std.mem.Allocator,
    entries: []const ArgEntry,
    target: Target,
) !std.ArrayList([]const u8) {
    var out = std.ArrayList([]const u8).empty;
    errdefer out.deinit(allocator);
    for (entries) |entry| {
        if (rulesHaveFeatures(entry.rules)) continue;
        if (!rulesAllow(entry.rules, target)) continue;
        for (entry.values) |value| try out.append(allocator, value);
    }
    return out;
}

// ---------------------------------------------------------------------------
// Version
// ---------------------------------------------------------------------------

pub const Version = struct {
    id: []const u8,
    type_: []const u8,
    main_class: []const u8,
    assets: []const u8,
    asset_index_id: []const u8,
    asset_index_url: ?[]const u8 = null,
    /// SHA-1 of the index JSON itself, as published by Mojang; used to detect
    /// and repair a stale/corrupted local `assets/indexes/<id>.json`.
    asset_index_sha1: ?[]const u8 = null,
    asset_index_size: ?u64 = null,
    client_url: ?[]const u8 = null,
    client_sha1: ?[]const u8 = null,
    client_size: ?u64 = null,
    java_major: ?u32 = null,
    java_component: ?[]const u8 = null,
    libraries: []const Library = &.{},
    jvm_args: []const ArgEntry = &.{},
    game_args: []const ArgEntry = &.{},
    /// Legacy single-string game arguments (`minecraftArguments`), kept for
    /// diagnostics; they are already expanded into `game_args` at parse time.
    minecraft_arguments: ?[]const u8 = null,
    /// Default JVM arguments injected when the JSON has no modern `arguments`
    /// block, matching the fixed set Mojang's old launcher applied.
    /// Prism builds the same list in `MinecraftInstance::getJVMArguments`.
    legacy_jvm_args: []const ArgEntry = &.{},
    log_arg: ?[]const u8 = null,
    log_url: ?[]const u8 = null,
    log_sha1: ?[]const u8 = null,
    log_size: ?u64 = null,
    log_file_id: ?[]const u8 = null,

    /// Active libraries in JSON order (the main jar is added separately, last).
    pub fn activeLibraries(
        self: Version,
        allocator: std.mem.Allocator,
        target: Target,
    ) !std.ArrayList(*const Library) {
        var out = std.ArrayList(*const Library).empty;
        errdefer out.deinit(allocator);
        for (self.libraries) |*lib| {
            if (lib.isActive(target)) try out.append(allocator, lib);
        }
        return out;
    }

    /// Legacy natives bundles for `target` in first-seen path order.
    /// All strings live in `arena`.
    pub fn nativeArtifacts(
        self: Version,
        arena: std.mem.Allocator,
        target: Target,
    ) !std.ArrayList(NativeArtifact) {
        var out = std.ArrayList(NativeArtifact).empty;
        errdefer out.deinit(arena);
        // LaunchWrapper versions repeat JInput; unzip each destination once.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(arena);
        for (self.libraries) |lib| {
            if (!lib.isActive(target)) continue;
            const artifact = try nativeArtifact(lib, target, arena) orelse continue;
            if ((try seen.getOrPut(arena, artifact.rel_path)).found_existing) continue;
            try out.append(arena, artifact);
        }
        return out;
    }
};

fn field(obj: jsonz.dom.Node, key: []const u8) ?jsonz.dom.Node {
    return obj.get(key);
}

fn str(obj: jsonz.dom.Node, key: []const u8) ?[]const u8 {
    const value = field(obj, key) orelse return null;
    return value.asString();
}

fn uint(obj: jsonz.dom.Node, key: []const u8) ?u64 {
    const value = field(obj, key) orelse return null;
    return value.asNumber(.u64);
}

fn parseRules(arena: std.mem.Allocator, value: jsonz.dom.Node) ![]const Rule {
    var array = value.arrayIterator() catch return Error.WrongType;
    var rules = std.ArrayList(Rule).empty;
    while (array.next()) |item| {
        const action = str(item, "action") orelse return Error.InvalidRule;
        const allow = if (std.mem.eql(u8, action, "allow"))
            true
        else if (std.mem.eql(u8, action, "disallow"))
            false
        else
            return Error.InvalidRule;

        var rule = Rule{ .allow = allow };
        if (field(item, "os")) |os_obj| {
            rule.os_name = str(os_obj, "name");
            rule.os_arch = str(os_obj, "arch");
            rule.os_version = str(os_obj, "version");
        }
        if (field(item, "features") != null) rule.has_features = true;
        try rules.append(arena, rule);
    }
    return rules.toOwnedSlice(arena);
}

fn parseArgs(
    arena: std.mem.Allocator,
    value: jsonz.dom.Node,
) ![]const ArgEntry {
    var array = value.arrayIterator() catch return Error.WrongType;
    var entries = std.ArrayList(ArgEntry).empty;
    while (array.next()) |item| {
        if (item.asString()) |string_value| {
            const vals = try arena.alloc([]const u8, 1);
            vals[0] = string_value;
            try entries.append(arena, .{ .values = vals });
            continue;
        }
        if (!item.isObject()) return Error.WrongType;

        const value_field = field(item, "value") orelse return Error.MissingField;
        var vals = std.ArrayList([]const u8).empty;
        if (value_field.asString()) |string_value| {
            try vals.append(arena, string_value);
        } else {
            var values = value_field.arrayIterator() catch return Error.WrongType;
            while (values.next()) |entry| {
                const string_value = entry.asString() orelse return Error.WrongType;
                try vals.append(arena, string_value);
            }
        }
        var rules: []const Rule = &.{};
        if (field(item, "rules")) |rule_node| rules = try parseRules(arena, rule_node);
        try entries.append(arena, .{
            .values = try vals.toOwnedSlice(arena),
            .rules = rules,
        });
    }
    return entries.toOwnedSlice(arena);
}

fn parseLibraries(arena: std.mem.Allocator, value: jsonz.dom.Node) ![]const Library {
    var array = value.arrayIterator() catch return Error.WrongType;
    var libs = std.ArrayList(Library).empty;
    while (array.next()) |item| {
        const name = str(item, "name") orelse return Error.MissingField;
        const gradle = parseGradle(name) catch continue;

        var lib = Library{ .name = name, .gradle = gradle };
        if (str(item, "url")) |base| lib.url_base = base;
        if (field(item, "rules")) |rules| lib.rules = try parseRules(arena, rules);
        if (field(item, "extract")) |extract| {
            if (field(extract, "exclude")) |exclude| {
                var list = std.ArrayList([]const u8).empty;
                var it = exclude.arrayIterator() catch return Error.WrongType;
                while (it.next()) |entry| {
                    const prefix = entry.asString() orelse return Error.WrongType;
                    try list.append(arena, prefix);
                }
                lib.extract_exclude = try list.toOwnedSlice(arena);
            }
        }
        if (field(item, "natives")) |natives_map| {
            // Legacy map: `"<os>": "<classifier>"`. Empty or non-object maps
            // count as no map at all.
            if (natives_map.isObject() and (natives_map.len() catch 0) != 0) {
                var entries = std.ArrayList(OsNativesEntry).empty;
                var map = natives_map.objectIterator() catch return Error.WrongType;
                while (map.next()) |kv| {
                    const classifier = kv.value.asString() orelse return Error.WrongType;
                    try entries.append(arena, .{ .os = kv.key, .classifier = classifier });
                }
                lib.natives_map = try entries.toOwnedSlice(arena);
            }
        }
        if (field(item, "downloads")) |downloads| {
            if (!downloads.isObject()) return Error.WrongType;
            const main_jar = field(downloads, "artifact");
            lib.has_artifact = main_jar != null;
            if (main_jar) |artifact| {
                if (!artifact.isObject()) return Error.WrongType;
                lib.path_hint = str(artifact, "path");
                lib.url = str(artifact, "url");
                lib.sha1 = str(artifact, "sha1");
                lib.size = uint(artifact, "size");
            }
            if (field(downloads, "classifiers")) |classifiers| {
                var list = std.ArrayList(ClassifierArtifact).empty;
                var map = classifiers.objectIterator() catch return Error.WrongType;
                while (map.next()) |kv| {
                    var artifact = ClassifierArtifact{ .classifier = kv.key };
                    artifact.path_hint = str(kv.value, "path");
                    artifact.url = str(kv.value, "url");
                    artifact.sha1 = str(kv.value, "sha1");
                    artifact.size = uint(kv.value, "size");
                    try list.append(arena, artifact);
                }
                lib.classifiers = try list.toOwnedSlice(arena);
            }
        } else {
            // Only plain coordinates without download metadata imply a derived jar.
            lib.has_artifact = !lib.hasNativesMap();
        }
        try libs.append(arena, lib);
    }
    return libs.toOwnedSlice(arena);
}

/// The fixed JVM argument set Mojang's old launcher applied to versions
/// without a modern `arguments` block.
fn legacyJvmEntries(arena: std.mem.Allocator) ![]const ArgEntry {
    var entries = std.ArrayList(ArgEntry).empty;
    errdefer entries.deinit(arena);
    const fixed = [_][]const u8{
        "-Djava.library.path=${natives_directory}",
        "-cp",
        "${classpath}",
        "-Dminecraft.launcher.brand=${launcher_name}",
        "-Dminecraft.launcher.version=${launcher_version}",
    };
    for (fixed) |value| {
        const vals = try arena.alloc([]const u8, 1);
        vals[0] = value;
        try entries.append(arena, .{ .values = vals });
    }
    return entries.toOwnedSlice(arena);
}

/// Splits a legacy `minecraftArguments` string into game argument entries:
/// whitespace-separated tokens, no rules.
fn parseLegacyGameArgs(arena: std.mem.Allocator, arguments: []const u8) ![]const ArgEntry {
    var entries = std.ArrayList(ArgEntry).empty;
    errdefer entries.deinit(arena);
    var it = std.mem.tokenizeAny(u8, arguments, " \t");
    while (it.next()) |token| {
        const vals = try arena.alloc([]const u8, 1);
        vals[0] = token;
        try entries.append(arena, .{ .values = vals });
    }
    return entries.toOwnedSlice(arena);
}

/// Parses a version JSON document. All returned memory lives in `arena`.
pub fn parse(arena: std.mem.Allocator, json_bytes: []const u8) !Version {
    const document = try jsonz.dom.parse(arena, json_bytes, .{});
    // The returned slices borrow strings from this document. It lives inside
    // the caller's arena, so do not deinit it before that arena is released.
    const root = document.root();

    const id = str(root, "id") orelse return Error.MissingField;
    const main_class = str(root, "mainClass") orelse return Error.MissingField;

    const kind = str(root, "type");
    var version = Version{
        .id = id,
        .type_ = kind orelse "release",
        .main_class = main_class,
        .assets = str(root, "assets") orelse "",
        .asset_index_id = "",
    };

    if (field(root, "assetIndex")) |index| {
        version.asset_index_id = str(index, "id") orelse version.assets;
        version.asset_index_url = str(index, "url");
        version.asset_index_sha1 = str(index, "sha1");
        version.asset_index_size = uint(index, "size");
    } else {
        version.asset_index_id = version.assets;
    }

    if (field(root, "downloads")) |downloads| {
        if (field(downloads, "client")) |client| {
            version.client_url = str(client, "url");
            version.client_sha1 = str(client, "sha1");
            version.client_size = uint(client, "size");
        }
    }

    if (field(root, "javaVersion")) |java| {
        if (!java.isObject()) return Error.WrongType;
        if (field(java, "majorVersion")) |major| {
            version.java_major = major.asNumber(.u32) orelse return Error.WrongType;
        }
        if (field(java, "component")) |component| {
            version.java_component = component.asString() orelse return Error.WrongType;
        }
    } else if (std.mem.eql(u8, kind orelse "", "release") and
        std.mem.startsWith(u8, id, "1.6.") and manifest.isVanillaRelease(id))
    {
        // The 1.6 releases omit javaVersion. Do not use the display default
        // for an absent type to infer a runtime for a local profile.
        version.java_major = 8;
        version.java_component = "jre-legacy";
    }

    if (field(root, "libraries")) |libs| version.libraries = try parseLibraries(arena, libs);

    if (field(root, "arguments")) |arguments| {
        if (field(arguments, "jvm")) |jvm| version.jvm_args = try parseArgs(arena, jvm);
        if (field(arguments, "game")) |game| version.game_args = try parseArgs(arena, game);
    } else if (str(root, "minecraftArguments")) |legacy_args| {
        // Pre-1.13 shape: one flat string, no per-argument rules, no modern
        // JVM block. Normalize exactly like Prism's legacy profile does.
        version.minecraft_arguments = legacy_args;
        version.game_args = try parseLegacyGameArgs(arena, legacy_args);
        version.legacy_jvm_args = try legacyJvmEntries(arena);
        version.jvm_args = version.legacy_jvm_args;
    }

    if (field(root, "logging")) |logging| {
        if (field(logging, "client")) |client| {
            version.log_arg = str(client, "argument");
            if (field(client, "file")) |file| {
                version.log_file_id = str(file, "id");
                version.log_url = str(file, "url");
                version.log_sha1 = str(file, "sha1");
                version.log_size = uint(file, "size");
            }
        }
    }

    return version;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const sample_json =
    \\{
    \\  "id": "26.3",
    \\  "type": "release",
    \\  "mainClass": "net.minecraft.client.main.Main",
    \\  "assets": "34",
    \\  "assetIndex": {
    \\    "id": "34",
    \\    "sha1": "0c8f43b2",
    \\    "size": 1234,
    \\    "totalSize": 484894038,
    \\    "url": "https://piston-meta.mojang.com/v1/packages/x/34.json"
    \\  },
    \\  "downloads": {
    \\    "client": {
    \\      "sha1": "abc123",
    \\      "size": 41483720,
    \\      "url": "https://piston-data.mojang.com/v1/objects/abc123/client.jar"
    \\    }
    \\  },
    \\  "javaVersion": { "component": "java-runtime-epsilon", "majorVersion": 25 },
    \\  "libraries": [
    \\    { "name": "com.example:plain:1.0" },
    \\    {
    \\      "name": "com.example:winonly:1.0",
    \\      "rules": [{ "action": "allow", "os": { "name": "windows" } }]
    \\    },
    \\    {
    \\      "name": "org.lwjgl:lwjgl:3.4.3:natives-windows",
    \\      "rules": [{ "action": "allow", "os": { "name": "windows" } }],
    \\      "downloads": {
    \\        "artifact": {
    \\          "path": "org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar",
    \\          "sha1": "deadbeef",
    \\          "size": 100,
    \\          "url": "https://libraries.minecraft.net/org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar"
    \\        }
    \\      }
    \\    },
    \\    {
    \\      "name": "org.lwjgl:lwjgl:3.4.3:natives-windows-arm64",
    \\      "rules": [{ "action": "allow", "os": { "name": "windows" } }]
    \\    }
    \\  ],
    \\  "arguments": {
    \\    "jvm": [
    \\      { "rules": [{ "action": "allow", "os": { "name": "osx" } }], "value": "-XstartOnFirstThread" },
    \\      "-Djava.library.path=${natives_directory}",
    \\      "-cp",
    \\      "${classpath}"
    \\    ],
    \\    "game": [
    \\      "--username",
    \\      "${auth_player_name}",
    \\      { "rules": [{ "action": "allow", "features": { "is_demo_user": true } }], "value": "--demo" }
    \\    ]
    \\  },
    \\  "logging": {
    \\    "client": {
    \\      "argument": "-Dlog4j.configurationFile=${path}",
    \\      "file": {
    \\        "id": "client-1.21.2.xml",
    \\        "sha1": "39384bd1",
    \\        "size": 1073,
    \\        "url": "https://piston-data.mojang.com/v1/objects/39384bd1/client-1.21.2.xml"
    \\      },
    \\      "type": "log4j2-xml"
    \\    }
    \\  }
    \\}
;

test "parse extracts the top-level version fields" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const version = try parse(arena_state.allocator(), sample_json);
    try std.testing.expectEqualStrings("26.3", version.id);
    try std.testing.expectEqualStrings("release", version.type_);
    try std.testing.expectEqualStrings("net.minecraft.client.main.Main", version.main_class);
    try std.testing.expectEqualStrings("34", version.assets);
    try std.testing.expectEqualStrings("34", version.asset_index_id);
    try std.testing.expectEqualStrings("0c8f43b2", version.asset_index_sha1.?);
    try std.testing.expectEqual(@as(u64, 1234), version.asset_index_size.?);
    try std.testing.expectEqual(@as(u32, 25), version.java_major.?);
    try std.testing.expectEqualStrings("java-runtime-epsilon", version.java_component.?);
    try std.testing.expectEqual(@as(u64, 41483720), version.client_size.?);
    try std.testing.expectEqual(@as(usize, 4), version.libraries.len);
    try std.testing.expectEqualStrings("client-1.21.2.xml", version.log_file_id.?);
}

test "gradle specifier parses and formats like Prism" {
    const a = std.testing.allocator;

    const plain = try parseGradle("org.lwjgl:lwjgl:3.4.3");
    try std.testing.expectEqualStrings("org.lwjgl", plain.group);
    try std.testing.expectEqualStrings("lwjgl", plain.artifact);
    try std.testing.expectEqualStrings("3.4.3", plain.version);
    try std.testing.expect(plain.classifier == null);

    const name = try plain.fileName(a);
    defer a.free(name);
    try std.testing.expectEqualStrings("lwjgl-3.4.3.jar", name);

    const path = try plain.toPath(a);
    defer a.free(path);
    try std.testing.expectEqualStrings(
        "org\\lwjgl\\lwjgl\\3.4.3\\lwjgl-3.4.3.jar",
        path,
    );

    const natives = try parseGradle("org.lwjgl:lwjgl:3.4.3:natives-windows");
    try std.testing.expectEqualStrings("natives-windows", natives.classifier.?);
    const natives_name = try natives.fileName(a);
    defer a.free(natives_name);
    try std.testing.expectEqualStrings("lwjgl-3.4.3-natives-windows.jar", natives_name);

    const zipped = try parseGradle("com.example:thing:1.0@zip");
    try std.testing.expectEqualStrings("zip", zipped.extension.?);
    const zip_name = try zipped.fileName(a);
    defer a.free(zip_name);
    try std.testing.expectEqualStrings("thing-1.0.zip", zip_name);

    try std.testing.expectError(Error.InvalidRule, parseGradle("only:two"));
}

test "rules follow Prism's last-non-deferring-wins semantics" {
    const windows = Target{ .os = .windows, .arch = .x86_64 };
    const linux = Target{ .os = .linux, .arch = .x86_64 };

    // No rules at all is an implicit allow.
    try std.testing.expect(rulesAllow(&.{}, windows));

    const allow_windows = [_]Rule{.{ .allow = true, .os_name = "windows" }};
    try std.testing.expect(rulesAllow(&allow_windows, windows));
    try std.testing.expect(!rulesAllow(&allow_windows, linux));

    const disallow_osx = [_]Rule{.{ .allow = false, .os_name = "osx" }};
    // On Windows the rule defers, leaving the initial "disallow" in place.
    try std.testing.expect(!rulesAllow(&disallow_osx, windows));

    // A later allow overrides an earlier disallow.
    const override = [_]Rule{
        .{ .allow = false },
        .{ .allow = true, .os_name = "windows" },
    };
    try std.testing.expect(rulesAllow(&override, windows));

    const features_only = [_]Rule{.{ .allow = true, .has_features = true }};
    try std.testing.expect(rulesHaveFeatures(&features_only));
}

test "natives are selected by classifier suffix, not rules alone" {
    const windows = Target{ .os = .windows, .arch = .x86_64 };
    const arm = Target{ .os = .windows, .arch = .aarch64 };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), sample_json);

    // Every library here allows "os.name == windows", so rule evaluation alone
    // cannot distinguish the two natives bundles.
    try std.testing.expect(version.libraries[2].isActive(windows));
    try std.testing.expect(!version.libraries[3].isActive(windows));
    try std.testing.expect(version.libraries[3].isActive(arm));
    try std.testing.expect(!version.libraries[2].isActive(arm));

    try std.testing.expectEqualStrings("natives-windows", version.libraries[2].nativeClassifier().?);
    try std.testing.expect(version.libraries[0].nativeClassifier() == null);
}

test "legacy natives maps are told apart from 26.x classifier artifacts" {
    const a = std.testing.allocator;
    const json =
        \\{
        \\  "id": "legacy",
        \\  "mainClass": "net.minecraft.client.main.Main",
        \\  "libraries": [
        \\    {
        \\      "name": "org.lwjgl.lwjgl:lwjgl:2.9.4",
        \\      "natives": { "windows": "natives-windows", "osx": "natives-osx" }
        \\    },
        \\    { "name": "org.lwjgl:lwjgl:3.4.3:natives-windows" },
        \\    { "name": "org.lwjgl:lwjgl:3.4.3", "natives": {} }
        \\  ]
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), json);

    try std.testing.expectEqual(@as(usize, 3), version.libraries.len);
    // The first one must be unzipped into the natives folder...
    try std.testing.expect(version.libraries[0].hasNativesMap());
    try std.testing.expectEqual(@as(usize, 2), version.libraries[0].natives_map.len);
    // ...while 26.x's `:natives-windows` artifact is just a classpath jar, and
    // an empty map counts as no map at all.
    try std.testing.expect(!version.libraries[1].hasNativesMap());
    try std.testing.expect(!version.libraries[2].hasNativesMap());
}

test "legacy minecraftArguments normalizes into game args with fixed jvm defaults" {
    const a = std.testing.allocator;
    const json =
        \\{
        \\  "id": "1.7.10",
        \\  "mainClass": "net.minecraft.client.main.Main",
        \\  "minecraftArguments": "--username ${auth_player_name} --version 1.7.10",
        \\  "libraries": []
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const version = try parse(arena, json);

    try std.testing.expectEqualStrings(
        "--username ${auth_player_name} --version 1.7.10",
        version.minecraft_arguments.?,
    );
    try std.testing.expectEqual(@as(usize, 4), version.game_args.len);
    try std.testing.expectEqualStrings("--version", version.game_args[2].values[0]);
    try std.testing.expectEqualStrings("1.7.10", version.game_args[3].values[0]);
    // Fixed legacy JVM set: library path, classpath, launcher brand/version.
    try std.testing.expectEqual(@as(usize, 5), version.jvm_args.len);
    try std.testing.expectEqual(version.jvm_args.len, version.legacy_jvm_args.len);
    try std.testing.expectEqualStrings("-cp", version.jvm_args[1].values[0]);

    const windows = Target{ .os = .windows, .arch = .x86_64 };
    var jvm = try collectArgs(a, version.jvm_args, windows);
    defer jvm.deinit(a);
    try std.testing.expectEqual(@as(usize, 5), jvm.items.len);
    var game = try collectArgs(a, version.game_args, windows);
    defer game.deinit(a);
    try std.testing.expectEqual(@as(usize, 4), game.items.len);
}

test "os.arch and os.version rules defer or match" {
    const windows = Target{ .os = .windows, .arch = .x86_64 };
    const windows_unknown_version = Target{ .os = .windows, .arch = .x86_64, .os_version = "" };

    // A bare os.arch rule matches the current arch only.
    try std.testing.expectEqual(
        @as(?bool, true),
        ruleResult(.{ .allow = true, .os_arch = "x86_64" }, windows),
    );
    try std.testing.expectEqual(
        @as(?bool, null),
        ruleResult(.{ .allow = true, .os_arch = "x86" }, windows),
    );

    // os.version is a regex; unknown OS version defers, known matches.
    try std.testing.expectEqual(
        @as(?bool, null),
        ruleResult(.{ .allow = true, .os_version = "^10\\." }, windows_unknown_version),
    );
    const win10 = Target{ .os = .windows, .arch = .x86_64, .os_version = "10.0.19045" };
    try std.testing.expectEqual(
        @as(?bool, true),
        ruleResult(.{ .allow = true, .os_version = "^10\\." }, win10),
    );
    try std.testing.expectEqual(
        @as(?bool, null),
        ruleResult(.{ .allow = true, .os_version = "^10\\." }, win10.withVersion("7")),
    );
}

test "the pattern subset covers Mojang's os.version regexes" {
    try std.testing.expect(matchPattern("^10\\.", "10.0.19045"));
    try std.testing.expect(!matchPattern("^10\\.", "6.1.7601"));
    try std.testing.expect(matchPattern("1[0-9]\\.[0-9]+", "10.0"));
    try std.testing.expect(!matchPattern("1[0-9]\\.[0-9]+", "9.0"));
    try std.testing.expect(matchPattern("^10$", "10"));
    try std.testing.expect(matchPattern("\\d+", "abc123"));
    try std.testing.expect(!matchPattern("\\d+", "abc"));
}

test "nativeArtifact resolves classifiers map entries and ${arch} patterns" {
    const a = std.testing.allocator;
    const json =
        \\{
        \\  "id": "1.7.10",
        \\  "mainClass": "net.minecraft.client.main.Main",
        \\  "libraries": [
        \\    {
        \\      "name": "tv.twitch:twitch-platform:5.16",
        \\      "url": "https://libraries.minecraft.net/",
        \\      "natives": { "linux": "natives-linux", "windows": "natives-windows-${arch}" },
        \\      "extract": { "exclude": [ "META-INF/" ] },
        \\      "downloads": {
        \\        "classifiers": {
        \\          "natives-windows-32": {
        \\            "url": "https://libraries.minecraft.net/tv/twitch/twitch-platform/5.16/twitch-platform-5.16-natives-windows-32.jar",
        \\            "path": "tv/twitch/twitch-platform/5.16/twitch-platform-5.16-natives-windows-32.jar",
        \\            "sha1": "abc",
        \\            "size": 123
        \\          }
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const version = try parse(arena, json);
    const lib = version.libraries[0];
    try std.testing.expect((try lib.artifactUrl(arena)) == null);
    try std.testing.expect(lib.hasNativesMap());

    // 64-bit target: the pattern expands to `natives-windows-64`, which is not
    // in the classifiers map, so a derived fallback URL is produced.
    const x64 = Target{ .os = .windows, .arch = .x86_64 };
    const artifact64 = (try nativeArtifact(lib, x64, arena)).?;
    try std.testing.expectEqualStrings(
        "https://libraries.minecraft.net/tv/twitch/twitch-platform/5.16/twitch-platform-5.16-natives-windows-64.jar",
        artifact64.url,
    );
    try std.testing.expectEqualStrings(
        "tv/twitch/twitch-platform/5.16/twitch-platform-5.16-natives-windows-64.jar",
        artifact64.rel_path,
    );
    try std.testing.expectEqual(@as(usize, 1), artifact64.exclude.len);
    try std.testing.expectEqualStrings("META-INF/", artifact64.exclude[0]);

    // 32-bit target: the pattern expands to the mapped classifier and the
    // authoritative entry wins.
    const x86 = Target{ .os = .windows, .arch = .x86 };
    const artifact32 = (try nativeArtifact(lib, x86, arena)).?;
    try std.testing.expectEqualStrings("abc", artifact32.sha1.?);
    try std.testing.expectEqual(@as(?u64, 123), artifact32.size);

    // Non-windows targets have no natives bundle at all.
    const linux = Target{ .os = .linux, .arch = .x86_64 };
    try std.testing.expect((try nativeArtifact(lib, linux, arena)) != null); // linux map entry exists
    try std.testing.expectEqualStrings("natives-linux", blk: {
        const derived = try lib.gradleWithClassifier(arena, "natives-linux");
        break :blk derived.classifier.?;
    });
}

test "argument expansion drops feature-gated and non-matching entries" {
    const a = std.testing.allocator;
    const windows = Target{ .os = .windows, .arch = .x86_64 };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), sample_json);

    var jvm = try collectArgs(a, version.jvm_args, windows);
    defer jvm.deinit(a);
    // -XstartOnFirstThread is osx-only, so three entries survive.
    try std.testing.expectEqual(@as(usize, 3), jvm.items.len);
    try std.testing.expectEqualStrings("-Djava.library.path=${natives_directory}", jvm.items[0]);

    var game = try collectArgs(a, version.game_args, windows);
    defer game.deinit(a);
    // The --demo entry is feature-gated and must be dropped.
    try std.testing.expectEqual(@as(usize, 2), game.items.len);
    try std.testing.expectEqualStrings("--username", game.items[0]);
    try std.testing.expectEqualStrings("${auth_player_name}", game.items[1]);
}

test "library relative path prefers the JSON path hint" {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const version = try parse(arena_state.allocator(), sample_json);

    const hinted = try version.libraries[2].relativePath(a);
    defer a.free(hinted);
    try std.testing.expectEqualStrings(
        "org/lwjgl/lwjgl/3.4.3/lwjgl-3.4.3-natives-windows.jar",
        hinted,
    );
    const derived = try version.libraries[1].relativePath(a);
    defer a.free(derived);
    try std.testing.expectEqualStrings("com\\example\\winonly\\1.0\\winonly-1.0.jar", derived);
}

test "parsed x86 JVM rules exclude both scalar and array arguments on Windows x64" {
    const json =
        \\{"id":"26.4","mainClass":"Main","arguments":{"jvm":[
        \\  {"rules":[{"action":"allow","os":{"arch":"x86"}}],"value":"-Xss1M"},
        \\  {"rules":[{"action":"allow","os":{"arch":"x86"}}],"value":["-XX:+UnlockDiagnosticVMOptions","-XX:-UseBASE64Intrinsics"]},
        \\  "-cp","${classpath}"
        \\]}}
    ;
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const v = try parse(arena, json);
    const x64 = try collectArgs(arena, v.jvm_args, .{ .os = .windows, .arch = .x86_64 });
    const x86 = try collectArgs(arena, v.jvm_args, .{ .os = .windows, .arch = .x86 });
    try std.testing.expectEqual(2, x64.items.len);
    try std.testing.expectEqualStrings("-cp", x64.items[0]);
    try std.testing.expectEqual(5, x86.items.len);
}

test "1.6 releases without javaVersion use Java 8" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{ "1.6.1", "1.6.2", "1.6.4" }) |id| {
        const json = try arena.print(
            \\{{"id":"{s}","type":"release","mainClass":"net.minecraft.client.main.Main"}}
        , .{id});
        const v = try parse(arena, json);
        try std.testing.expectEqual(@as(?u32, 8), v.java_major);
        try std.testing.expectEqualStrings("jre-legacy", v.java_component.?);
    }
}

test "no Java default for previews, custom ids or incomplete metadata" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    for ([_][]const u8{
        \\{"id":"1.6.4","type":"snapshot","mainClass":"Test"}
        ,
        \\{"id":"1.6.4-custom","type":"release","mainClass":"Test"}
        ,
        \\{"id":"1.6.4","mainClass":"Test"}
        ,
        \\{"id":"1.21.11","type":"release","mainClass":"Test"}
        ,
        \\{"id":"26.4","type":"release","mainClass":"Test"}
        ,
        \\{"id":"1.6.4","type":"release","mainClass":"Test","javaVersion":{}}
        ,
    }) |json| {
        const v = try parse(arena, json);
        try std.testing.expect(v.java_major == null);
        try std.testing.expect(v.java_component == null);
    }
}

test "explicit Java components win and invalid major versions return a typed error" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const v = try parse(arena,
        \\{"id":"1.18.2","type":"release","mainClass":"Main","javaVersion":{"majorVersion":17,"component":"java-runtime-beta"}}
    );
    try std.testing.expectEqual(@as(?u32, 17), v.java_major);
    try std.testing.expectEqualStrings("java-runtime-beta", v.java_component.?);
    try std.testing.expectError(Error.WrongType, parse(arena,
        \\{"id":"1.6.4","type":"release","mainClass":"Main","javaVersion":{"majorVersion":4294967296}}
    ));
}
