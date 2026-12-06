//! The local receiver: the pipeline's worker/receive.js on Node, kept running beside the jobs. The Direct360 page on
//! this computer hands a .360 to it on 127.0.0.1 instead of uploading it to the cloud, and the stitch job reads it from
//! D360_LOCAL_UPLOADS; only the stitched master and the preview go up. It reads the pairing from the agent's pairing
//! file itself (D360_AGENT_CONFIG), so connecting again needs no restart.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const job = @import("job.zig");
const log = @import("log.zig");

/// Runs receive.js and starts it again when it stops (waiting longer each time it stops quickly). Never returns.
pub fn keep(ctx: *const job.Ctx, receive_js: []const u8) void {
    const io = ctx.io;
    var wait_s: u64 = 5;
    while (true) {
        const started = Io.Clock.awake.now(io);
        runOnce(ctx, receive_js) catch |err| log.say(io, "the local receiver could not start ({s})", .{@errorName(err)});
        const ran_s = @divTrunc(started.durationTo(Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_s);
        wait_s = if (ran_s > 60) 5 else @min(300, wait_s * 2);
        io.sleep(.fromSeconds(@intCast(wait_s)), .awake) catch return;
    }
}

fn runOnce(ctx: *const job.Ctx, receive_js: []const u8) !void {
    const io = ctx.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ ctx.node, receive_js },
        .environ_map = ctx.env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
        .pgid = if (builtin.os.tag == .windows) null else 0,
        .create_no_window = true,
    });
    if (builtin.os.tag != .windows) job.receiver_group.store(child.id.?, .release);
    defer if (builtin.os.tag != .windows) job.receiver_group.store(0, .release);
    // Its lines (what it took, what it refused, a port in use) go to the agent's log.
    var buf: [4096]u8 = undefined;
    var reader = child.stderr.?.reader(io, &buf);
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = reader.interface.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            else => break,
        };
        const text = std.mem.trimEnd(u8, line, "\r\n");
        if (text.len > 0) log.say(io, "{s}", .{text});
    }
    const term = child.wait(io) catch return;
    switch (term) {
        .exited => |code| log.say(io, "the local receiver stopped (exit {d})", .{code}),
        else => log.say(io, "the local receiver stopped", .{}),
    }
}
