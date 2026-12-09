//! Calls to the Direct360 server's local-worker API (direct360-server: src/localWorkers.js and the
//! `/local-worker/*` routes). One `Api` per thread: each has its own HTTP client.
const std = @import("std");
const Io = std.Io;

pub const Response = struct {
    status: u16,
    body: []u8,

    pub fn deinit(r: Response, gpa: std.mem.Allocator) void {
        gpa.free(r.body);
    }
};

/// The longest a call may take. The job poll waits up to 25 s on the server (POLL_WAIT_MS), so this leaves room for a
/// slow network, and the large uploads go through the renderer, not here.
pub const call_timeout_ms: u64 = 60_000;

pub const Api = struct {
    gpa: std.mem.Allocator,
    io: Io,
    server: []const u8,
    token: []const u8,
    client: std.http.Client,

    pub fn init(gpa: std.mem.Allocator, io: Io, server: []const u8, token: []const u8) Api {
        return .{ .gpa = gpa, .io = io, .server = server, .token = token, .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(api: *Api) void {
        api.client.deinit();
    }

    /// GET or POST `path` on the server; `json` is the request body (POST) or null (GET). The caller frees the body.
    /// Fails with `error.Timeout` when the server has not answered within `call_timeout_ms`: std.http.Client has no
    /// timeout of its own, and on a bad network a handshake can wait forever while the server takes the helper as gone.
    pub fn call(api: *Api, path: []const u8, json: ?[]const u8) !Response {
        return api.callWithin(path, json, call_timeout_ms);
    }

    pub fn callWithin(api: *Api, path: []const u8, json: ?[]const u8, timeout_ms: u64) !Response {
        const url = try std.fmt.allocPrint(api.gpa, "{s}{s}", .{ api.server, path });
        defer api.gpa.free(url);
        var auth_buf: [160]u8 = undefined;
        const auth = try std.fmt.bufPrint(&auth_buf, "Bearer {s}", .{api.token});
        var body: Io.Writer.Allocating = .init(api.gpa);
        defer body.deinit();
        const Race = union(enum) { fetch: FetchError!std.http.Status, timer: Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var race: Io.Select(Race) = .init(api.io, &buf);
        try race.concurrent(.fetch, fetchInto, .{ api, url, json, auth, &body.writer });
        race.concurrent(.timer, sleepMs, .{ api.io, timeout_ms }) catch |err| {
            while (race.cancel()) |_| {}
            return err;
        };
        const first = race.await() catch |err| {
            while (race.cancel()) |_| {}
            return err;
        };
        while (race.cancel()) |_| {}
        const status = switch (first) {
            .timer => return error.Timeout,
            .fetch => |r| try r,
        };
        return .{ .status = @intFromEnum(status), .body = try body.toOwnedSlice() };
    }

    const FetchError = std.http.Client.FetchError;

    fn fetchInto(api: *Api, url: []const u8, json: ?[]const u8, auth: []const u8, out: *Io.Writer) FetchError!std.http.Status {
        const res = try api.client.fetch(.{
            .location = .{ .url = url },
            .method = if (json == null) .GET else .POST,
            .payload = json,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .authorization = if (api.token.len > 0) .{ .override = auth } else .omit,
            },
            .response_writer = out,
            // A fresh connection per call: on a kept-alive one, std.http.Client waits forever after a 204 (no job).
            .keep_alive = false,
        });
        return res.status;
    }

    fn sleepMs(io: Io, ms: u64) Io.Cancelable!void {
        return io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
    }

    /// POST a value as JSON; fails with `error.NotPaired` on 401 and `error.ServerRefused` on any other non-2xx.
    pub fn post(api: *Api, path: []const u8, value: anytype) !Response {
        const json = try std.json.Stringify.valueAlloc(api.gpa, value, .{ .emit_null_optional_fields = true });
        defer api.gpa.free(json);
        return api.postRaw(path, json);
    }

    pub fn postRaw(api: *Api, path: []const u8, json: []const u8) !Response {
        const r = try api.call(path, json);
        return checked(api.gpa, r);
    }

    pub fn get(api: *Api, path: []const u8) !Response {
        return checked(api.gpa, try api.call(path, null));
    }
};

fn checked(gpa: std.mem.Allocator, r: Response) !Response {
    if (r.status >= 200 and r.status < 300) return r;
    defer r.deinit(gpa);
    if (r.status == 401) return error.NotPaired;
    if (r.status == 426) {
        std.log.err("{s}", .{serverError(r.body)});
        return error.Outdated;
    }
    std.log.err("server answered {d}: {s}", .{ r.status, serverError(r.body) });
    return error.ServerRefused;
}

/// The `error` text of a JSON error body, or the body itself.
pub fn serverError(body: []const u8) []const u8 {
    const key = "\"error\":\"";
    const at = std.mem.indexOf(u8, body, key) orelse return body;
    const rest = body[at + key.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '"') orelse rest.len;
    return rest[0..end];
}

test "a server error body gives its message" {
    try std.testing.expectEqualStrings("this code is not valid", serverError("{\"error\":\"this code is not valid\"}"));
    try std.testing.expectEqualStrings("plain", serverError("plain"));
}

test "a call the server never answers fails with Timeout instead of waiting forever" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    // The kernel completes the connection on the listener's behalf; nothing ever reads or answers.
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(base);
    var api = Api.init(gpa, io, base, "token");
    defer api.deinit();
    try std.testing.expectError(error.Timeout, api.callWithin("/local-worker/jobs/next", null, 300));
}

fn answerOnce(io: Io, server: *Io.net.Server) !void {
    var stream = try server.accept(io);
    defer stream.close(io);
    var rbuf: [4096]u8 = undefined;
    var reader = stream.reader(io, &rbuf);
    // Read the request head up to the blank line.
    while (true) {
        const line = try reader.interface.takeDelimiterInclusive('\n');
        if (line.len <= 2) break;
    }
    var wbuf: [256]u8 = undefined;
    var writer = stream.writer(io, &wbuf);
    try writer.interface.writeAll("HTTP/1.1 200 OK\r\ncontent-length: 11\r\nconnection: close\r\n\r\n{\"ok\":true}");
    try writer.interface.flush();
}

test "a call the server answers in time returns its status and body" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var answer = try io.concurrent(answerOnce, .{ io, &server });
    defer answer.cancel(io) catch {};
    const base = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    defer gpa.free(base);
    var api = Api.init(gpa, io, base, "token");
    defer api.deinit();
    const r = try api.callWithin("/local-worker/stats", "{}", 5000);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), r.status);
    try std.testing.expectEqualStrings("{\"ok\":true}", r.body);
}
