//! Direct360 agent: runs a Direct360 user's heavy video jobs (stitch, camera grid, preview copy, telemetry,
//! renders) on their own computer instead of the cloud. It takes the same jobs a cloud worker takes from the
//! Direct360 server and runs them with the worker pipeline (worker/render.js) and the computer's own ffmpeg.
//!
//! On Windows, and on Linux with a desktop, started without a command it is the tray app: an icon with a menu,
//! connecting in the browser (on Windows no console window). Elsewhere, or with --headless, it runs in the terminal:
//!
//!   direct360-helper-agent pair ABCD-EFGH     pair with the code from Settings → Processing
//!   direct360-helper-agent connect            pair in the browser instead
//!   direct360-helper-agent                    keep it running
//!   direct360-helper-agent info               what this computer reports
//!   direct360-helper-agent log                the last lines of the log file
//!
//! Options: --server <url>, --ffmpeg <folder with ffmpeg and ffprobe>, --worker <path to render.js>,
//! --node <path to node>, --verbose, --headless (no tray), --no-log (no log file; while testing it is on by default).
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Api = @import("api.zig").Api;
const agent = @import("agent.zig");
const config = @import("config.zig");
const job = @import("job.zig");
const receiver = @import("receiver.zig");
const jobs = @import("jobs.zig");
const log = @import("log.zig");
const machine = @import("machine.zig");
const platform = @import("platform.zig");
const sess = @import("session.zig");
const connect = @import("connect.zig");
/// The tray of this system (macOS has none yet: there the agent always runs in the terminal).
const tray_ui = if (builtin.os.tag == .windows) @import("tray_windows.zig") else @import("tray_linux.zig");

const usage =
    \\Usage: direct360-helper-agent [pair <code> | connect | info | log] [--server <url>] [--ffmpeg <folder>] [--worker <render.js>] [--node <node>] [--verbose] [--headless] [--no-log]
    \\
;

const Options = struct {
    command: enum { run, pair, connect, info, log, version } = .run,
    code: ?[]const u8 = null,
    server: ?[]const u8 = null,
    ffmpeg_dir: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    node: ?[]const u8 = null,
    verbose: bool = false,
    log_file: bool = true,
    headless: bool = false,
};

pub fn parseArgs(args: []const []const u8) !Options {
    var o: Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const value = struct {
            fn next(list: []const []const u8, at: *usize) ![]const u8 {
                at.* += 1;
                if (at.* >= list.len) return error.MissingValue;
                return list[at.*];
            }
        };
        if (std.mem.eql(u8, a, "--server")) {
            o.server = std.mem.trimEnd(u8, try value.next(args, &i), "/");
        } else if (std.mem.eql(u8, a, "--ffmpeg")) {
            o.ffmpeg_dir = try value.next(args, &i);
        } else if (std.mem.eql(u8, a, "--worker")) {
            o.worker = try value.next(args, &i);
        } else if (std.mem.eql(u8, a, "--node")) {
            o.node = try value.next(args, &i);
        } else if (std.mem.eql(u8, a, "--verbose")) {
            o.verbose = true;
        } else if (std.mem.eql(u8, a, "--headless")) {
            o.headless = true;
        } else if (std.mem.eql(u8, a, "connect")) {
            o.command = .connect;
        } else if (std.mem.eql(u8, a, "--no-log")) {
            o.log_file = false;
        } else if (std.mem.eql(u8, a, "log")) {
            o.command = .log;
        } else if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
            o.command = .version;
        } else if (std.mem.eql(u8, a, "pair")) {
            o.command = .pair;
            o.code = try value.next(args, &i);
        } else if (std.mem.eql(u8, a, "info")) {
            o.command = .info;
        } else {
            return error.UnknownArgument;
        }
    }
    return o;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// render.js: --worker, else worker/render.js next to the agent, one folder up, or in the current folder.
fn findRenderJs(arena: std.mem.Allocator, io: Io, given: ?[]const u8) !?[]const u8 {
    if (given) |p| return if (exists(io, p)) p else null;
    const exe_dir = std.process.executableDirPathAlloc(io, arena) catch "";
    const candidates = [_][]const u8{
        try std.fs.path.join(arena, &.{ exe_dir, "worker", "render.js" }),
        try std.fs.path.join(arena, &.{ exe_dir, "..", "worker", "render.js" }),
        "worker/render.js",
    };
    for (candidates) |c| if (exists(io, c)) return c;
    return null;
}

/// The last `n` lines of `text`.
pub fn lastLines(text: []const u8, n: usize) []const u8 {
    var count: usize = 0;
    var i = std.mem.trimEnd(u8, text, "\n").len;
    while (i > 0) : (i -= 1) {
        if (text[i - 1] == '\n') {
            count += 1;
            if (count == n) return text[i..];
        }
    }
    return text;
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    platform.attachParentConsole();
    const gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();
    const env = init.environ_map;
    const args = try init.minimal.args.toSlice(arena);
    const opts = parseArgs(args) catch fail("{s}", .{usage});
    // Linux: the tray needs a desktop session (an X11 or Wayland display).
    const desktop = builtin.os.tag == .windows or env.get("DISPLAY") != null or env.get("WAYLAND_DISPLAY") != null;
    const tray_app = (builtin.os.tag == .windows or builtin.os.tag == .linux) and opts.command == .run and !opts.headless and desktop;

    if (opts.command == .version) {
        std.debug.print("direct360-helper-agent {s}\n", .{machine.version});
        return;
    }
    if (tray_app and !platform.firstInstance()) {
        tray_ui.pokeRunningCopy();
        return;
    }

    const home = env.get("HOME") orelse env.get("USERPROFILE");
    const log_path = if (home) |h| try std.fs.path.join(arena, &.{ h, log.file_name }) else null;
    if (opts.command == .log) {
        const p = log_path orelse fail("No home folder (HOME / USERPROFILE), so there is no log file.", .{});
        const text = Io.Dir.cwd().readFileAlloc(io, p, arena, .unlimited) catch fail("No log yet ({s}).", .{p});
        std.debug.print("{s}\n{s}", .{ p, lastLines(text, 80) });
        return;
    }
    if (opts.log_file) if (log_path) |p| log.openFile(io, p);
    if (tray_app) log.say(io, "Direct360 Helper Agent {s} started (tray)", .{machine.version});

    // A release bundles node/, ffmpeg/ and worker/ beside the agent (and aria2/ on Windows); each is used when present,
    // unless given.
    const exe_suffix = if (builtin.os.tag == .windows) ".exe" else "";
    const exe_dir = std.process.executableDirPathAlloc(io, arena) catch ".";
    const bundled_ffmpeg = try std.fs.path.join(arena, &.{ exe_dir, "ffmpeg" });
    const bundled_node = try std.fs.path.join(arena, &.{ exe_dir, "node", "node" ++ exe_suffix });
    const ffmpeg_dir: ?[]const u8 = opts.ffmpeg_dir orelse
        (if (exists(io, try std.fs.path.join(arena, &.{ bundled_ffmpeg, "ffmpeg" ++ exe_suffix }))) bundled_ffmpeg else null);
    const node = opts.node orelse (if (exists(io, bundled_node)) bundled_node else "node");

    // ffmpeg: that folder, else the one on PATH. render.js reads D360_FFMPEG / D360_FFPROBE.
    const ffmpeg = if (ffmpeg_dir) |d| try std.fs.path.join(arena, &.{ d, "ffmpeg" ++ exe_suffix }) else "ffmpeg";
    const ffprobe = if (ffmpeg_dir) |d| try std.fs.path.join(arena, &.{ d, "ffprobe" ++ exe_suffix }) else "ffprobe";
    try env.put("D360_FFMPEG", ffmpeg);
    try env.put("D360_FFPROBE", ffprobe);
    // render.js also calls `ffmpeg` by name in places: the chosen folder goes first on PATH.
    if (ffmpeg_dir) |d| {
        const sep = if (builtin.os.tag == .windows) ";" else ":";
        const old = env.get("PATH") orelse "";
        try env.put("PATH", try std.mem.concat(arena, u8, &.{ d, if (old.len > 0) sep else "", old }));
    }
    // aria2c: the bundled one (Windows) first on PATH, as render.js runs `aria2c` by name; else the system's.
    const bundled_aria2 = try std.fs.path.join(arena, &.{ exe_dir, "aria2" });
    const bundled_aria2c = try std.fs.path.join(arena, &.{ bundled_aria2, "aria2c" ++ exe_suffix });
    const aria2c = if (exists(io, bundled_aria2c)) bundled_aria2c else "aria2c";
    if (exists(io, bundled_aria2c)) {
        const sep = if (builtin.os.tag == .windows) ";" else ":";
        const old = env.get("PATH") orelse "";
        try env.put("PATH", try std.mem.concat(arena, u8, &.{ bundled_aria2, if (old.len > 0) sep else "", old }));
    }
    const render_js = try findRenderJs(arena, io, opts.worker);
    // Originals the jobs download stay in ~/.direct360-agent-cache (the most recently used, up to 20 GB), so the next
    // job on the same footage (a rebuild, a render) starts at once instead of downloading it again.
    if (home) |h| if (env.get("D360_SOURCE_CACHE_DIR") == null)
        try env.put("D360_SOURCE_CACHE_DIR", try std.fs.path.join(arena, &.{ h, ".direct360-agent-cache" }));
    if (env.get("D360_SOURCE_CACHE_MAX_GB") == null) try env.put("D360_SOURCE_CACHE_MAX_GB", "20");
    // A .360 the page hands to this agent on the computer (receiver.zig) waits in ~/.direct360-agent-uploads for its
    // stitch; the stitch job removes it once the stitched master is in the cloud.
    if (home) |h| if (env.get("D360_LOCAL_UPLOADS") == null)
        try env.put("D360_LOCAL_UPLOADS", try std.fs.path.join(arena, &.{ h, ".direct360-agent-uploads" }));

    // What is missing to run jobs, as one sentence: the terminal stops with it, the tray shows it.
    const missing: ?[]const u8 = if (machine.output(arena, io, &.{ ffmpeg, "-hide_banner", "-version" }) == null)
        try std.fmt.allocPrint(arena, "ffmpeg was not found ({s}). Install ffmpeg, or pass --ffmpeg <folder that has ffmpeg and ffprobe>.", .{ffmpeg})
    else if (machine.output(arena, io, &.{ ffprobe, "-hide_banner", "-version" }) == null)
        try std.fmt.allocPrint(arena, "ffprobe was not found ({s}). It comes with ffmpeg; pass --ffmpeg <folder> if it is elsewhere.", .{ffprobe})
    else if (render_js == null)
        "worker/render.js was not found. Pass --worker <path to render.js> (it is in kneoio/direct360-pipeline)."
    else if (machine.output(arena, io, &.{ node, "--version" }) == null)
        try std.fmt.allocPrint(arena, "Node.js was not found ({s}); the job pipeline still runs on Node. Install Node 20+ or pass --node <path>.", .{node})
    else
        null;
    if (missing) |m| if (!tray_app) fail("{s}", .{m});

    // GoPro telemetry: GPMF2JSON, else worker/gpmf/gpmf2json beside render.js.
    var gpmf: ?[]const u8 = env.get("GPMF2JSON");
    if (gpmf == null) if (render_js) |r| {
        const beside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(r) orelse ".", "gpmf", "gpmf2json" ++ exe_suffix });
        if (exists(io, beside)) {
            gpmf = beside;
            try env.put("GPMF2JSON", beside);
        }
    };
    // The bundled gpu-stitch (Windows), else D360_GPU_STITCH or the one on PATH. render.js runs the same one.
    const bundled_gpu = try std.fs.path.join(arena, &.{ exe_dir, "gpu-stitch", "gpu-stitch" ++ exe_suffix });
    const gpu_stitch = env.get("D360_GPU_STITCH") orelse (if (exists(io, bundled_gpu)) bundled_gpu else "gpu-stitch");
    try env.put("D360_GPU_STITCH", gpu_stitch);
    const info = try machine.collect(arena, io, .{ .ffmpeg = ffmpeg, .ffprobe = ffprobe, .gpmf = gpmf, .aria2c = aria2c }, gpu_stitch, env.get("COMPUTERNAME"));

    // The graphics card, tried once at start and chosen for every job from then on (worker/cardcheck.js).
    const card: machine.Card = if (missing != null) .{} else blk: {
        const check = try std.fs.path.join(arena, &.{ std.fs.path.dirname(render_js.?) orelse ".", "cardcheck.js" });
        break :blk machine.parseCard(arena, machine.output(arena, io, &.{ node, check }) orelse "");
    };
    if (card.card) |c| {
        if (card.vulkan) try env.put("D360_CARD", c);
        if (!info.gpuStitch) try env.put("D360_STITCH_CARD", c);
        try env.put("D360_GPU_FFMPEG", ffmpeg);
        if (env.get("D360_GPU_PARALLEL") == null) try env.put("D360_GPU_PARALLEL", "2");
    }

    if (opts.command == .info) {
        const text = try std.json.Stringify.valueAlloc(arena, info, .{ .whitespace = .indent_2 });
        std.debug.print("{s}\n", .{text});
        return;
    }

    const cfg_path = (try config.path(arena, env)) orelse fail("No home folder (HOME / USERPROFILE) to keep the pairing in.", .{});
    try env.put("D360_AGENT_CONFIG", cfg_path);
    var cfg = try config.load(arena, io, cfg_path);
    if (opts.server) |s| cfg.server = s;
    var session = try sess.Session.init(gpa, cfg, cfg_path, opts.server);

    if (opts.command == .pair) {
        var api = Api.init(gpa, io, cfg.server, "");
        defer api.deinit();
        const r = api.post("/local-worker/pair", .{ .code = opts.code.?, .info = info }) catch |err| switch (err) {
            error.ServerRefused => fail("Pairing failed: the code is not valid or has expired; get a new one in Direct360 → Settings → Processing.", .{}),
            error.Outdated => fail("This agent is too old for the server; update it.", .{}),
            else => fail("Pairing failed: {s}", .{@errorName(err)}),
        };
        defer r.deinit(gpa);
        const Paired = struct { token: []const u8, user: ?[]const u8 = null };
        const paired = try std.json.parseFromSliceLeaky(Paired, arena, r.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        try session.add(io, cfg.server, paired.token, cfg.web, paired.user orelse "");
        log.say(io, "Paired with {s}. Now start the agent: direct360-helper-agent", .{cfg.server});
        return;
    }

    var connector: connect.Connector = .{ .gpa = gpa, .io = io, .session = &session, .info = &info };
    if (opts.command == .connect) {
        connector.start();
        while (connector.active.load(.acquire)) io.sleep(.fromMilliseconds(200), .awake) catch break;
        if (session.added.load(.acquire) == 0) fail("Not connected.", .{});
        return;
    }

    if (!tray_app and session.count == 0) fail("This agent is not paired yet. In Direct360, open Settings → Processing for a code, then run:\n  direct360-helper-agent pair <code>\nor connect in the browser: direct360-helper-agent connect", .{});
    log.say(io, "ffmpeg {s}, {d} threads, {d:.0} GB, hardware encoders: {s}", .{
        if (info.ffmpeg.len > 0) info.ffmpeg else "?",
        info.cpuThreads,
        info.memoryGb,
        if (info.encoders.len > 0) try std.mem.join(arena, ", ", info.encoders) else "none",
    });
    log.say(io, "graphics card: {s}", .{card.card orelse "none this agent can use"});
    log.say(io, ".360 videos are converted on the {s}", .{if (info.gpuStitch) "graphics card" else if (card.card != null) "processor, with the graphics card decoding and encoding" else "processor"});
    log.say(io, "exports are rendered on the {s}", .{if (card.card != null and card.vulkan) "graphics card (Vulkan and its encoder)" else "processor"});
    if (!info.overlay) log.say(io, "warning: this ffmpeg has no libass (`ass` filter); renders with the info overlay will fail", .{});
    if (!info.gpmf) log.say(io, "warning: gpmf2json is missing; GoPro telemetry will fail (build it in worker/gpmf)", .{});
    if (!info.aria2c) log.say(io, "warning: aria2 is not installed; sources download over one connection, which is slower. Install it: {s}", .{machine.aria2Install()});
    if (opts.log_file) if (log_path) |p| log.say(io, "log file: {s}", .{p});

    var table: jobs.Table = .{};
    var active = std.atomic.Value(u32).init(0);
    var ctx: job.Ctx = .{
        .gpa = gpa,
        .io = io,
        .server = cfg.server,
        .token = "",
        .env = env,
        .node = node,
        .render_js = render_js orelse "",
        .gpu_stitch = info.gpuStitch,
        .card_render = card.card != null and card.vulkan,
        .verbose = opts.verbose,
        .table = &table,
        .active = &active,
    };

    platform.endChildrenWithAgent();
    // The local receiver (worker/receive.js beside render.js): the page on this computer hands a .360 to it.
    if (missing == null) if (render_js) |r| {
        const receive_js = try std.fs.path.join(arena, &.{ std.fs.path.dirname(r) orelse ".", "receive.js" });
        if (exists(io, receive_js)) {
            const t = try std.Thread.spawn(.{}, receiver.keep, .{ &ctx, receive_js });
            t.detach();
        } else log.say(io, "warning: worker/receive.js is missing; the page cannot hand files to this agent", .{});
    };
    if (tray_app) {
        if (missing) |m| {
            log.say(io, "cannot run jobs: {s}", .{m});
            session.stop(io, m);
        } else {
            const loop = try std.Thread.spawn(.{}, superviseTray, .{ &ctx, &info, &session });
            loop.detach();
        }
        if (session.count == 0) connector.start();
        var t: tray_ui.Tray = .{
            .gpa = gpa,
            .io = io,
            .session = &session,
            .table = &table,
            .connector = &connector,
            .log_path = if (opts.log_file) log_path else null,
            .exe_path = std.process.executablePathAlloc(io, arena) catch ("direct360-helper-agent" ++ exe_suffix),
            .show_log = true,
        };
        if (builtin.os.tag == .linux) {
            t.home = home orelse "";
            t.cache_home = env.get("XDG_CACHE_HOME");
            t.config_home = env.get("XDG_CONFIG_HOME");
        }
        tray_ui.run(&t) catch |err| {
            log.say(io, "the tray icon could not be shown: {s}", .{@errorName(err)});
            if (builtin.os.tag == .linux) fail("The tray icon could not be shown ({s}). Install it with: sudo apt install libayatana-appindicator3-1\nor run the agent in the terminal: direct360-helper-agent --headless", .{@errorName(err)});
            fail("The tray icon could not be shown: {s}", .{@errorName(err)});
        };
        std.process.exit(0);
    }

    agent.supervise(&ctx, &info, &session, true) catch |err| switch (err) {
        error.NotPaired => fail("This agent is no longer paired. Pair it again from Settings → Processing.", .{}),
        error.Outdated => fail("This agent is too old for the server; update it.", .{}),
        else => fail("The agent stopped: {s}", .{@errorName(err)}),
    };
}

fn superviseTray(ctx: *const job.Ctx, info: *const machine.Info, session: *sess.Session) void {
    agent.supervise(ctx, info, session, false) catch |err| session.stop(ctx.io, @errorName(err));
}

test "command line: pair with a code, options with values" {
    const o = try parseArgs(&.{ "agent", "pair", "ABCD-EFGH", "--server", "http://x/api/", "--verbose" });
    try std.testing.expectEqual(.pair, o.command);
    try std.testing.expectEqualStrings("ABCD-EFGH", o.code.?);
    try std.testing.expectEqualStrings("http://x/api", o.server.?);
    try std.testing.expect(o.verbose);
    try std.testing.expectError(error.MissingValue, parseArgs(&.{ "agent", "pair" }));
    try std.testing.expectError(error.UnknownArgument, parseArgs(&.{ "agent", "fly" }));
    try std.testing.expect(!(try parseArgs(&.{ "agent", "--no-log" })).log_file);
    try std.testing.expectEqual(.log, (try parseArgs(&.{ "agent", "log" })).command);
}

test "the log command shows the last lines" {
    try std.testing.expectEqualStrings("c\nd\n", lastLines("a\nb\nc\nd\n", 2));
    try std.testing.expectEqualStrings("a\nb\n", lastLines("a\nb\n", 5));
}

test {
    _ = @import("api.zig");
    _ = @import("config.zig");
    _ = @import("cpu.zig");
    _ = @import("jobs.zig");
    _ = @import("job.zig");
    _ = @import("machine.zig");
    _ = @import("session.zig");
    _ = @import("connect.zig");
}
