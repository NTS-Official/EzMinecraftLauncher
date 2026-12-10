//! WinHTTP transport for the concurrent download scheduler (Windows only).
//!
//! One shared `HINTERNET` session per transport instance, HTTP/2 enabled so a
//! single TLS connection multiplexes the whole asset batch, per-host
//! connection handles cached for the transport's lifetime, and plain
//! synchronous request handles — no async callback state machine. TLS uses the
//! system certificate store, which is the same store `std.http.Client`
//! rescans into its own bundle elsewhere in the codebase.
//!
//! The entry points below are the minimal set of `winhttp` externs the core
//! needs; none of them is referenced on non-Windows targets.

const std = @import("std");
const core_io = @import("../base/io.zig");
const win_fs = @import("../base/win_fs.zig");
const scheduler = @import("scheduler.zig");

const w = std.os.windows;

// ---------------------------------------------------------------------------
// winhttp constants (winhttp.h)
// ---------------------------------------------------------------------------

const WINHTTP_ACCESS_TYPE_DEFAULT_PROXY: w.DWORD = 0;
const WINHTTP_FLAG_SECURE: w.DWORD = 0x00800000;
/// `WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL` / `WINHTTP_PROTOCOL_FLAG_HTTP2`.
const WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL: w.DWORD = 133;
const WINHTTP_PROTOCOL_FLAG_HTTP2: w.DWORD = 0x2;
/// `WINHTTP_OPTION_MAX_CONNS_PER_SERVER`: raise the per-host cap so HTTP/2
/// fallback (or a server without h2) still gets real parallelism.
const WINHTTP_OPTION_MAX_CONNS_PER_SERVER: w.DWORD = 105;
const WINHTTP_QUERY_STATUS_CODE: w.DWORD = 19;
const WINHTTP_QUERY_FLAG_NUMBER: w.DWORD = 0x20000000;
const WINHTTP_QUERY_RAW_HEADERS_CRLF: w.DWORD = 22;

/// Tells `WinHttpSendRequest` that `lpszHeaders` is NUL-terminated.
const send_request_headers_nul: w.DWORD = 0xFFFFFFFF;

/// Connection / send / receive timeouts, in milliseconds. Generous enough for
/// slow mirrors, bounded enough that a dead connection cannot stall a worker.
const timeout_resolve_ms: c_int = 10_000;
const timeout_connect_ms: c_int = 15_000;
const timeout_send_ms: c_int = 15_000;
const timeout_receive_ms: c_int = 30_000;

const user_agent = [_]u16{ 'E', 'z', 'M', 'i', 'n', 'e', 'c', 'r', 'a', 'f', 't', 'L', 'a', 'u', 'n', 'c', 'h', 'e', 'r', 0 };
const get_verb = [_]u16{ 'G', 'E', 'T', 0 };

// ---------------------------------------------------------------------------
// Extern declarations (winhttp)
// ---------------------------------------------------------------------------

pub extern "winhttp" fn WinHttpOpen(
    lpszAgent: ?[*:0]const w.WCHAR,
    dwAccessType: w.DWORD,
    lpszProxy: ?[*:0]const w.WCHAR,
    lpszProxyBypass: ?[*:0]const w.WCHAR,
    dwFlags: w.DWORD,
) callconv(.winapi) ?w.HANDLE;

pub extern "winhttp" fn WinHttpSetOption(
    hInternet: w.HANDLE,
    dwOption: w.DWORD,
    lpBuffer: *anyopaque,
    dwBufferLength: w.DWORD,
) callconv(.winapi) w.BOOL;

pub extern "winhttp" fn WinHttpSetTimeouts(
    hInternet: w.HANDLE,
    nResolveTimeout: c_int,
    nConnectTimeout: c_int,
    nSendTimeout: c_int,
    nReceiveTimeout: c_int,
) callconv(.winapi) w.BOOL;

pub extern "winhttp" fn WinHttpConnect(
    hSession: w.HANDLE,
    lpszServerName: [*:0]const w.WCHAR,
    nServerPort: w.WORD,
    dwReserved: w.DWORD,
) callconv(.winapi) ?w.HANDLE;

pub extern "winhttp" fn WinHttpOpenRequest(
    hConnect: w.HANDLE,
    lpszVerb: [*:0]const w.WCHAR,
    lpszObjectName: [*:0]const w.WCHAR,
    lpszVersion: ?[*:0]const w.WCHAR,
    lpszReferrer: ?[*:0]const w.WCHAR,
    lppszAcceptTypes: ?[*:null]?[*:0]const w.WCHAR,
    dwFlags: w.DWORD,
) callconv(.winapi) ?w.HANDLE;

pub extern "winhttp" fn WinHttpSendRequest(
    hRequest: w.HANDLE,
    lpszHeaders: ?[*:0]const w.WCHAR,
    dwHeadersLength: w.DWORD,
    lpOptional: ?*const anyopaque,
    dwOptionalLength: w.DWORD,
    dwTotalLength: w.DWORD,
    dwContext: usize,
) callconv(.winapi) w.BOOL;

pub extern "winhttp" fn WinHttpReceiveResponse(
    hRequest: w.HANDLE,
    lpReserved: ?*anyopaque,
) callconv(.winapi) w.BOOL;

pub extern "winhttp" fn WinHttpQueryHeaders(
    hRequest: w.HANDLE,
    dwInfoLevel: w.DWORD,
    lpszName: ?[*:0]const w.WCHAR,
    lpBuffer: *anyopaque,
    lpdwBufferLength: *w.DWORD,
    lpdwIndex: ?*w.DWORD,
) callconv(.winapi) w.BOOL;

pub extern "winhttp" fn WinHttpReadData(
    hRequest: w.HANDLE,
    lpBuffer: [*]u8,
    dwNumberOfBytesToRead: w.DWORD,
    lpdwNumberOfBytesRead: ?*w.DWORD,
) callconv(.winapi) w.BOOL;

pub extern "winhttp" fn WinHttpCloseHandle(
    hInternet: w.HANDLE,
) callconv(.winapi) w.BOOL;

// ---------------------------------------------------------------------------
// URL splitting
// ---------------------------------------------------------------------------

const ParsedUrl = struct {
    https: bool,
    host: []const u8,
    port: u16,
    path: []const u8,
};

/// Minimal `scheme://host[:port]/path` splitter; Mojang URLs are plain ASCII.
pub fn parseUrl(url: []const u8) ?ParsedUrl {
    const https_prefix = "https://";
    const http_prefix = "http://";

    var https = false;
    var rest = url;
    if (std.mem.startsWith(u8, url, https_prefix)) {
        https = true;
        rest = url[https_prefix.len..];
    } else if (std.mem.startsWith(u8, url, http_prefix)) {
        rest = url[http_prefix.len..];
    } else {
        return null;
    }

    const path_start = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..path_start];
    var path = rest[path_start..];
    if (path.len == 0) path = "/";

    var host = authority;
    var port: u16 = if (https) 443 else 80;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
        host = authority[0..colon];
        port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return null;
    }
    if (host.len == 0 or host.len > 255) return null;
    // The object path is passed to WinHttpOpenRequest verbatim; a control
    // character here would be sent to the server unfiltered.
    for (path) |c| {
        if (c < 0x21 or c > 0x7e) return null;
    }
    return .{ .https = https, .host = host, .port = port, .path = path };
}

// ---------------------------------------------------------------------------
// Transport
// ---------------------------------------------------------------------------

const Connection = struct {
    host: []const u8, // owned by the transport's allocator
    port: u16,
    handle: w.HANDLE,
};

/// A scheduler `HttpTransport` built on WinHTTP. The session and the per-host
/// connection handles live for the transport's lifetime and are shared by
/// every scheduler worker; request handles are created and consumed within a
/// single `fetch` call.
pub const Transport = struct {
    allocator: std.mem.Allocator,
    session: w.HANDLE,
    mutex: core_io.Mutex,
    conns: std.ArrayListUnmanaged(Connection),

    pub fn init(allocator: std.mem.Allocator) !Transport {
        const session = WinHttpOpen(
            @ptrCast(&user_agent),
            WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
            null,
            null,
            0,
        ) orelse return error.Unexpected;
        errdefer _ = WinHttpCloseHandle(session);

        // HTTP/2: one connection streams the whole asset batch.
        var protocol: w.DWORD = WINHTTP_PROTOCOL_FLAG_HTTP2;
        _ = WinHttpSetOption(
            session,
            WINHTTP_OPTION_ENABLE_HTTP_PROTOCOL,
            @ptrCast(&protocol),
            @sizeOf(w.DWORD),
        );
        // Keep the per-host cap comfortably above the worker count so a
        // server without HTTP/2 still parallelizes.
        var max_conns: w.DWORD = 16;
        _ = WinHttpSetOption(
            session,
            WINHTTP_OPTION_MAX_CONNS_PER_SERVER,
            @ptrCast(&max_conns),
            @sizeOf(w.DWORD),
        );
        _ = WinHttpSetTimeouts(
            session,
            timeout_resolve_ms,
            timeout_connect_ms,
            timeout_send_ms,
            timeout_receive_ms,
        );

        return .{
            .allocator = allocator,
            .session = session,
            .mutex = .{},
            .conns = .empty,
        };
    }

    pub fn deinit(self: *Transport) void {
        for (self.conns.items) |conn| {
            _ = WinHttpCloseHandle(conn.handle);
            self.allocator.free(conn.host);
        }
        self.conns.deinit(self.allocator);
        _ = WinHttpCloseHandle(self.session);
    }

    /// Returns (creating and caching if needed) the connection handle for
    /// `host:port`. Connection creation is mutex-guarded; the returned handle
    /// is then used concurrently by every worker.
    fn getConnection(self: *Transport, host: []const u8, port: u16) !w.HANDLE {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.conns.items) |conn| {
            if (conn.port == port and std.mem.eql(u8, conn.host, host)) return conn.handle;
        }

        var host_buf: [256]w.WCHAR = undefined;
        const host_w = win_fs.utf16Path(&host_buf, host) catch return scheduler.Error.InvalidUrl;
        const handle = WinHttpConnect(self.session, host_w, port, 0) orelse {
            return scheduler.Error.Network;
        };
        errdefer _ = WinHttpCloseHandle(handle);

        const host_copy = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(host_copy);
        try self.conns.append(self.allocator, .{ .host = host_copy, .port = port, .handle = handle });
        return handle;
    }

    /// Builds the extra request headers (Range / If-None-Match /
    /// If-Modified-Since) into `buf` as a NUL-terminated UTF-16 CRLF block.
    /// Returns null when nothing is to be added.
    fn buildExtraHeaders(buf: []w.WCHAR, opts: scheduler.RequestOpts) ?[*:0]const w.WCHAR {
        var end: usize = 0;
        if (opts.range_start) |start| {
            var value_buf: [48]u8 = undefined;
            const value = std.fmt.bufPrint(&value_buf, "Range: bytes={d}-\r\n", .{start}) catch return null;
            end = appendAscii(buf, end, value);
        }
        if (opts.if_none_match.len > 0) {
            end = appendAscii(buf, end, "If-None-Match: ");
            end = appendAscii(buf, end, opts.if_none_match);
            end = appendAscii(buf, end, "\r\n");
        }
        if (opts.if_modified_since.len > 0) {
            end = appendAscii(buf, end, "If-Modified-Since: ");
            end = appendAscii(buf, end, opts.if_modified_since);
            end = appendAscii(buf, end, "\r\n");
        }
        if (end == 0) return null;
        if (end >= buf.len) return null;
        buf[end] = 0;
        return @ptrCast(buf[0..end :0].ptr);
    }

    fn appendAscii(buf: []w.WCHAR, start: usize, text: []const u8) usize {
        var end = start;
        for (text) |c| {
            if (end >= buf.len) break;
            buf[end] = c;
            end += 1;
        }
        return end;
    }

    /// Queries the raw CRLF header block and parses it into `scratch`.
    fn queryHead(req_handle: w.HANDLE, status: u16, scratch: []u8) scheduler.ResponseHead {
        var head = scheduler.ResponseHead{ .status = status };
        if (scratch.len == 0) return head;

        var raw_buf: [4096]w.WCHAR = undefined;
        var raw_len: w.DWORD = @sizeOf(@TypeOf(raw_buf));
        if (!WinHttpQueryHeaders(
            req_handle,
            WINHTTP_QUERY_RAW_HEADERS_CRLF,
            null,
            @ptrCast(&raw_buf),
            &raw_len,
            null,
        ).toBool()) return head;

        // Find the NUL terminator: the buffer-length semantics differ between
        // Windows versions, but the string itself is always NUL-terminated.
        var raw_wlen: usize = 0;
        while (raw_wlen < raw_buf.len and raw_buf[raw_wlen] != 0) raw_wlen += 1;
        if (raw_wlen == 0) return head;

        const max_utf8 = @min(scratch.len, 4 * raw_wlen);
        const written = std.unicode.utf16LeToUtf8(scratch[0..max_utf8], raw_buf[0..raw_wlen]) catch return head;
        head = scheduler.parseRawHeaders(scratch[0..written]);
        head.status = status;
        return head;
    }

    /// Streams one request's response body into the sink's worker buffer.
    pub fn fetch(self: *Transport, req: *const scheduler.FetchRequest, sink: *scheduler.FileSink) !scheduler.ResponseHead {
        const parsed = parseUrl(req.url) orelse return scheduler.Error.InvalidUrl;
        const conn = try self.getConnection(parsed.host, parsed.port);

        var path_buf: [1024]w.WCHAR = undefined;
        const path_w = win_fs.utf16Path(&path_buf, parsed.path) catch return scheduler.Error.InvalidUrl;

        var header_buf: [1024]w.WCHAR = undefined;
        const extra_headers = buildExtraHeaders(&header_buf, req.opts);

        // Request creation touches the shared connection handle's table, so
        // it happens under the same lock that guards connection creation.
        self.mutex.lock();
        const request = WinHttpOpenRequest(
            conn,
            @ptrCast(&get_verb),
            path_w,
            null,
            null,
            null,
            if (parsed.https) WINHTTP_FLAG_SECURE else 0,
        );
        self.mutex.unlock();
        const req_handle = request orelse return scheduler.Error.Network;
        defer _ = WinHttpCloseHandle(req_handle);

        if (!WinHttpSendRequest(
            req_handle,
            extra_headers,
            if (extra_headers != null) send_request_headers_nul else 0,
            null,
            0,
            0,
            0,
        ).toBool()) return scheduler.Error.Network;
        if (!WinHttpReceiveResponse(req_handle, null).toBool()) return scheduler.Error.Network;

        var status: w.DWORD = 0;
        var status_len: w.DWORD = @sizeOf(w.DWORD);
        if (!WinHttpQueryHeaders(
            req_handle,
            WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
            null,
            @ptrCast(&status),
            &status_len,
            null,
        ).toBool()) return scheduler.Error.Network;

        const head = queryHead(req_handle, @intCast(status), req.header_scratch);

        if (req.on_head) |on_head| {
            try on_head(head, req.on_head_ctx);
        } else {
            // Legacy semantics for callers without an on_head hook.
            if (head.status >= 500) return scheduler.Error.HttpServer;
            if (head.status != 200) return scheduler.Error.HttpStatus;
        }

        while (true) {
            if (sink.isCancelled()) return scheduler.Error.Cancelled;
            var bytes_read: w.DWORD = 0;
            if (!WinHttpReadData(
                req_handle,
                sink.scratch.ptr,
                @intCast(sink.scratch.len),
                &bytes_read,
            ).toBool()) return scheduler.Error.Network;
            if (bytes_read == 0) break;
            try sink.write(sink.scratch[0..bytes_read]);
        }
        return head;
    }
};

// -- scheduler.HttpTransport vtable glue -----------------------------------

fn fetchVtable(ptr: *anyopaque, req: *const scheduler.FetchRequest, sink: *scheduler.FileSink) anyerror!scheduler.ResponseHead {
    const self: *Transport = @ptrCast(@alignCast(ptr));
    return self.fetch(req, sink);
}

fn deinitVtable(ptr: *anyopaque, allocator: std.mem.Allocator) void {
    const self: *Transport = @ptrCast(@alignCast(ptr));
    self.deinit();
    allocator.destroy(self);
}

/// Wraps a `Transport` into the scheduler's type-erased transport boundary.
pub fn httpTransport(allocator: std.mem.Allocator) !scheduler.HttpTransport {
    const t = try allocator.create(Transport);
    errdefer allocator.destroy(t);
    t.* = try Transport.init(allocator);
    return .{ .ptr = t, .fetchFn = fetchVtable, .deinitFn = deinitVtable };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "parseUrl splits scheme, host, port and path" {
    const https = parseUrl("https://piston-meta.mojang.com/v1/packages/x/34.json").?;
    try testing.expect(https.https);
    try testing.expectEqualStrings("piston-meta.mojang.com", https.host);
    try testing.expectEqual(@as(u16, 443), https.port);
    try testing.expectEqualStrings("/v1/packages/x/34.json", https.path);

    const http = parseUrl("http://localhost:8080/root.bin").?;
    try testing.expect(!http.https);
    try testing.expectEqual(@as(u16, 8080), http.port);
    try testing.expectEqualStrings("/root.bin", http.path);

    const no_path = parseUrl("https://example.com").?;
    try testing.expectEqualStrings("/", no_path.path);
}

test "parseUrl rejects garbage" {
    try testing.expect(parseUrl("ftp://example.com/x") == null);
    try testing.expect(parseUrl("example.com/x") == null);
    try testing.expect(parseUrl("https:///x") == null);
    try testing.expect(parseUrl("https://example.com/x\ny") == null);
    try testing.expect(parseUrl("https://example.com:99999/x") == null);
}
