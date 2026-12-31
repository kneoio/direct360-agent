//! The agent's connected users and their status, shared by the job loops (one per user), the browser connect (which
//! adds a user) and the tray (which lists them). Kept in the pairing file.
const std = @import("std");
const Io = std.Io;
const config = @import("config.zig");
const log = @import("log.zig");

pub const max_accounts = 8;

pub const Status = enum {
    /// No user yet, or the server forgot this pairing: connect from the tray.
    unpaired,
    starting,
    /// Paired and taking jobs.
    ready,
    /// The server is not reached; the loop keeps trying.
    unreachable_server,
    /// The server refused this version: update.
    outdated,
    /// Cannot run jobs (a tool is missing, or the loop failed); `message` says why.
    stopped,
};

/// One connected user. Never freed: job threads and the tray keep pointers to it.
pub const Account = struct {
    server: []const u8,
    token: []const u8,
    web: []const u8,
    user_buf: [200]u8 = undefined,
    user_len: usize = 0,
    status: Status = .starting,
    message: [200]u8 = undefined,
    message_len: usize = 0,
    /// Disconnected, or replaced by a newer pairing of the same user: its job loop ends.
    removed: std.atomic.Value(bool) = .init(false),
    started: bool = false,

    pub fn user(a: *const Account) []const u8 {
        return a.user_buf[0..a.user_len];
    }

    fn setUser(a: *Account, v: []const u8) void {
        a.user_len = @min(a.user_buf.len, v.len);
        @memcpy(a.user_buf[0..a.user_len], v[0..a.user_len]);
    }
};

fn rank(status: Status) u8 {
    return switch (status) {
        .ready => 0,
        .starting, .unreachable_server => 1,
        .unpaired, .outdated, .stopped => 2,
    };
}

pub const Snapshot = struct {
    status: Status,
    message: [200]u8 = undefined,
    message_len: usize = 0,

    pub fn messageSlice(s: *const Snapshot) []const u8 {
        return s.message[0..s.message_len];
    }
};

/// A copy of one connected user for the tray.
pub const Line = struct {
    account: *Account,
    text: [240]u8 = undefined,
    len: usize = 0,
    user_len: usize = 0,

    /// The user, and what is wrong with the connection when something is.
    pub fn slice(l: *const Line) []const u8 {
        return l.text[0..l.len];
    }

    pub fn user(l: *const Line) []const u8 {
        return l.text[0..l.user_len];
    }
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    accounts: [max_accounts]*Account = undefined,
    count: usize = 0,
    /// Where a first user connects.
    server: []const u8,
    web: []const u8,
    /// The pairing file; empty: nothing is saved.
    path: []const u8,
    /// Set when no job can run at all.
    fatal: ?[]const u8 = null,
    added: std.atomic.Value(u64) = .init(0),

    /// `cfg`'s strings must live as long as the session. `server` overrides every saved one.
    pub fn init(gpa: std.mem.Allocator, cfg: config.Config, path: []const u8, server: ?[]const u8) !Session {
        var s: Session = .{ .gpa = gpa, .server = server orelse cfg.server, .web = cfg.web, .path = path };
        if (cfg.token.len > 0) try s.append(s.server, cfg.token, cfg.web, "");
        for (cfg.accounts) |a| {
            if (a.token.len > 0 and s.count < max_accounts) try s.append(server orelse a.server, a.token, a.web, a.user);
        }
        return s;
    }

    fn append(s: *Session, server: []const u8, token: []const u8, web: []const u8, user: []const u8) !void {
        const a = try s.gpa.create(Account);
        a.* = .{ .server = try s.gpa.dupe(u8, server), .token = try s.gpa.dupe(u8, token), .web = try s.gpa.dupe(u8, web) };
        a.setUser(user);
        s.accounts[s.count] = a;
        s.count += 1;
    }

    fn drop(s: *Session, i: usize) void {
        s.accounts[i].removed.store(true, .release);
        std.mem.copyForwards(*Account, s.accounts[i .. s.count - 1], s.accounts[i + 1 .. s.count]);
        s.count -= 1;
    }

    /// Adds a user's pairing; an earlier one of the same user on the same server is replaced.
    pub fn add(s: *Session, io: Io, server: []const u8, token: []const u8, web: []const u8, user: []const u8) !void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        var i: usize = 0;
        while (i < s.count) {
            const a = s.accounts[i];
            if (user.len > 0 and std.mem.eql(u8, a.user(), user) and std.mem.eql(u8, a.server, server)) s.drop(i) else i += 1;
        }
        if (s.count == max_accounts) return error.TooManyUsers;
        try s.append(server, token, web, user);
        _ = s.added.fetchAdd(1, .acq_rel);
        s.save(io) catch |err| log.say(io, "the pairing could not be saved ({s}); it lasts until the agent quits", .{@errorName(err)});
    }

    /// Forgets a user. False when the pairing file could not be written without it.
    pub fn remove(s: *Session, io: Io, account: *Account) bool {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        for (0..s.count) |i| {
            if (s.accounts[i] != account) continue;
            s.drop(i);
            s.save(io) catch |err| {
                log.say(io, "disconnecting failed: the pairing could not be saved ({s})", .{@errorName(err)});
                return false;
            };
            return true;
        }
        return true;
    }

    /// The email the server gave for a connected user.
    pub fn setUser(s: *Session, io: Io, account: *Account, user: []const u8) void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        if (account.removed.load(.acquire) or std.mem.eql(u8, account.user(), user)) return;
        account.setUser(user);
        s.save(io) catch |err| log.say(io, "the pairing could not be saved ({s})", .{@errorName(err)});
    }

    fn save(s: *Session, io: Io) !void {
        if (s.path.len == 0) return;
        var list: [max_accounts]config.Account = undefined;
        for (s.accounts[0..s.count], 0..) |a, i| list[i] = .{ .server = a.server, .token = a.token, .web = a.web, .user = a.user() };
        try config.save(s.gpa, io, s.path, .{ .server = s.server, .web = s.web, .accounts = list[0..s.count] });
    }

    /// A user with no job loop yet, marked as having one.
    pub fn takeNew(s: *Session, io: Io) ?*Account {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        for (s.accounts[0..s.count]) |a| {
            if (a.started) continue;
            a.started = true;
            return a;
        }
        return null;
    }

    pub fn setStatus(s: *Session, io: Io, account: *Account, status: Status, message: []const u8) void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        account.status = status;
        account.message_len = @min(account.message.len, message.len);
        @memcpy(account.message[0..account.message_len], message[0..account.message_len]);
    }

    pub fn stop(s: *Session, io: Io, why: []const u8) void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        s.fatal = why;
    }

    /// The agent as a whole: ready while any user is, else what the first user's connection says.
    pub fn snapshot(s: *Session, io: Io) Snapshot {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        if (s.fatal) |why| {
            var out: Snapshot = .{ .status = .stopped, .message_len = @min(200, why.len) };
            @memcpy(out.message[0..out.message_len], why[0..out.message_len]);
            return out;
        }
        if (s.count == 0) return .{ .status = .unpaired };
        var a = s.accounts[0];
        // Ready first, then one still trying, then what was refused.
        for (s.accounts[0..s.count]) |b| if (rank(b.status) < rank(a.status)) {
            a = b;
        };
        return .{ .status = a.status, .message = a.message, .message_len = a.message_len };
    }

    /// The connected users, into `out`.
    pub fn lines(s: *Session, io: Io, out: *[max_accounts]Line) []Line {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        for (s.accounts[0..s.count], 0..) |a, i| {
            const l = &out[i];
            l.* = .{ .account = a };
            const user = if (a.user_len > 0) a.user() else "Direct360 user";
            const note = switch (a.status) {
                .unpaired => " · connect again",
                .unreachable_server => " · server not reached",
                .outdated => " · update needed",
                .stopped => " · stopped",
                .starting, .ready => "",
            };
            l.user_len = user.len;
            const text = std.fmt.bufPrint(&l.text, "{s}{s}", .{ user, note }) catch user;
            l.len = text.len;
        }
        return out[0..s.count];
    }

    /// The server a new connection pairs with when nothing else says it.
    pub fn defaultServer(s: *Session, io: Io) []const u8 {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        return if (s.count > 0) s.accounts[0].server else s.server;
    }

    pub fn defaultWeb(s: *Session, io: Io) []const u8 {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        return if (s.count > 0) s.accounts[0].web else s.web;
    }

    /// The site to open (the page that connected this agent says it; else the server without /api), into `buf`.
    pub fn webBase(s: *Session, io: Io, buf: []u8) []const u8 {
        const web = s.defaultWeb(io);
        const base = if (web.len > 0) web else trimApi(s.defaultServer(io));
        const n = @min(buf.len, base.len);
        @memcpy(buf[0..n], base[0..n]);
        return buf[0..n];
    }
};

pub fn trimApi(server: []const u8) []const u8 {
    const s = std.mem.trimEnd(u8, server, "/");
    return if (std.mem.endsWith(u8, s, "/api")) s[0 .. s.len - 4] else s;
}

test "users are added, replaced by the same user and removed; an older pairing is kept" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var s = try Session.init(arena.allocator(), .{ .token = "old" }, "", null);
    var buf: [100]u8 = undefined;
    try std.testing.expectEqualStrings("https://direct360.app", s.webBase(io, &buf));
    const first = s.takeNew(io).?;
    try std.testing.expect(s.takeNew(io) == null);
    s.setUser(io, first, "a@x.pt");
    try s.add(io, first.server, "b", "", "b@x.pt");
    try s.add(io, first.server, "a2", "", "a@x.pt");
    try std.testing.expect(first.removed.load(.acquire));
    var out: [max_accounts]Line = undefined;
    const lines = s.lines(io, &out);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("b@x.pt", lines[0].user());
    try std.testing.expect(s.remove(io, lines[0].account));
    try std.testing.expectEqual(@as(usize, 1), s.count);
}
