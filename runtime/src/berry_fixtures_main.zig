//! runs every .be fixture in a directory through the vendored interpreter, on the host.
//!
//! a fixture passes when it loads and runs without raising — berry's own `assert` is what the
//! fixtures use. two conventions:
//!
//!   name.fail.be    must FAIL. this is the harness testing itself: a harness that cannot detect a
//!                   failing script is worse than none, because it reports success forever.
//!   name.expected   when present beside name.be, the text the fixture must print, exactly.
//!
//! this is the only place the vendored c is exercised by `zig build`. `src/root.zig` deliberately
//! cannot reach it, so `zig build test` stays pure zig and needs no c toolchain.
const std = @import("std");
const berry = @import("berry/vm.zig");
const berry_api = @import("berry/api.zig");
const messages = @import("ipc/messages.zig");

/// what the fixture under test printed. a fixed buffer rather than a list: the sink is a bare
/// function pointer with nowhere to carry an allocator, and a fixture that prints more than this
/// is a fixture with a bug.
var capture_buf: [16 * 1024]u8 = undefined;
var capture_len: usize = 0;

fn collect(text: []const u8) void {
    const room = capture_buf.len - capture_len;
    const n = @min(text.len, room);
    @memcpy(capture_buf[capture_len..][0..n], text[0..n]);
    capture_len += n;
}

fn captured() []const u8 {
    return capture_buf[0..capture_len];
}

/// a deterministic clock: every reading is one millisecond after the last.
///
/// the watchdog is only ever asked the time from inside berry's observability hook, which fires
/// every 32,768 instructions, so "a millisecond per reading" makes the budget below mean "stop
/// after about fifty hook visits". that is worth more than a wall clock here: the test cannot
/// flake on a loaded machine, and it cannot pass by accident on a fast one. a fixture that never
/// reaches the hook never advances this clock at all, so it can never be stopped by it.
/// berryd uses the real monotonic clock; what is under test is the deadline, not the clock.
var fake_now_ns: u64 = 0;

fn steppingClock() u64 {
    // only the instruction heartbeat moves time here; see `berry.after_native`
    if (berry.after_native) return fake_now_ns;
    fake_now_ns += std.time.ns_per_ms;
    return fake_now_ns;
}

const fixture_budget_ns: u64 = 50 * std.time.ns_per_ms;

/// exercising a script walks a great many more instructions than loading one, so it gets a great
/// many more hook visits before the watchdog is entitled to an opinion.
const exercise_budget_ns: u64 = 40 * fixture_budget_ns;

/// what a script meets on the device, fired at whatever it registered.
///
/// the button vocabulary is the real one: press, release and long on all four buttons, detents on
/// the rotary, and no `click` -- a click is a request for two edges, never an edge of its own. the
/// payloads are deliberately wrong as often as they are right, because a topic a script subscribed
/// to is a topic anything on the broker can publish to.
const exercise_source =
    \\import string
    \\def ex_topic_for(f)
    \\  var parts = string.split(f, '/')
    \\  var out = ''
    \\  var i = 0
    \\  while i < size(parts)
    \\    var seg = parts[i]
    \\    if seg == '+' || seg == '#' seg = 'x' end
    \\    if i > 0 out += '/' end
    \\    out += seg
    \\    i += 1
    \\  end
    \\  return out
    \\end
    \\var ex_topics = []
    \\for k : tc002._handlers.keys()
    \\  if string.startswith(k, 'mqtt:') ex_topics.push(k[5..size(k) - 1]) end
    \\end
    \\ex_topics.push('tc002/state')
    \\var ex_payloads = ['', 'x', '0', '1', '42', '-7', '3.5', 'on', 'off', 'true',
    \\  '{"value":21,"unit":"c"}', '{"value":"warm"}', '{}', '[1,2,3]', 'null',
    \\  '99999999999', 'not json {', 'a b c', '0.0.0.0']
    \\for c : ['left', 'middle', 'right', 'knob']
    \\  _tc002_dispatch('button', c, 'press', 0)
    \\  _tc002_dispatch('button', c, 'release', 0)
    \\  _tc002_dispatch('button', c, 'press', 0)
    \\  _tc002_dispatch('button', c, 'long', 0)
    \\  _tc002_dispatch('button', c, 'release', 0)
    \\end
    \\var spin = 0
    \\while spin < 6
    \\  _tc002_dispatch('button', 'rotary', 'cw', 1)
    \\  _tc002_dispatch('button', 'rotary', 'ccw', 2)
    \\  spin += 1
    \\end
    \\for t : ex_topics
    \\  for p : ex_payloads
    \\    _tc002_dispatch('mqtt', ex_topic_for(t), p, t)
    \\  end
    \\end
    \\for p : ex_payloads
    \\  _tc002_dispatch('ntfy', '', p, 0)
    \\end
    \\var frame = 0
    \\while frame < 120
    \\  _tc002_tick(16)
    \\  frame += 1
    \\end
    \\var slow = 0
    \\while slow < 5
    \\  _tc002_tick(1000)
    \\  slow += 1
    \\end
    \\_tc002_tick(3600000)
;

/// what the fixtures asked the device to do. a script cannot see this, which is the point: the
/// fixture calls tc002.scene('art') and the harness checks a set_base actually left the building.
var emitted: [64]messages.Kind = undefined;
var emitted_len: usize = 0;

fn record(msg: messages.Message) void {
    if (emitted_len == emitted.len) return;
    emitted[emitted_len] = std.meta.activeTag(msg);
    emitted_len += 1;
}

fn emittedCount(kind: messages.Kind) usize {
    var n: usize = 0;
    for (emitted[0..emitted_len]) |k| {
        if (k == kind) n += 1;
    }
    return n;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var args = init.minimal.args.iterate();
    _ = args.next(); // argv[0]
    const dir_path = args.next() orelse {
        std.debug.print("usage: berry-fixtures <directory of .be files> [--exercise]\n", .{});
        std.process.exit(2);
    };

    // the shipped scripts are not fixtures. they register handlers and return, so merely running
    // one proves it compiles and nothing more -- and a script that works on the bench but raises
    // on the first button press is exactly the failure a user meets first. --exercise fires the
    // events the device really produces at whatever the script registered, with payloads it did
    // not ask for, because anything on the broker can publish to a topic a script subscribed to.
    var exercise = false;
    while (args.next()) |a| {
        if (std.mem.eql(u8, a, "--exercise")) exercise = true;
    }

    berry.sink = collect;
    berry.clock = steppingClock;
    berry.heapInit(256);

    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".be")) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    var failed: usize = 0;
    for (names.items) |name| {
        const must_fail = std.mem.endsWith(u8, name, ".fail.be");
        const source = try dir.readFileAlloc(io, name, arena, .limited(64 * 1024));

        capture_len = 0;
        const before = berry.alloc_calls;

        var vm = berry.Vm.init() orelse {
            std.debug.print("  {s}: the vm would not start\n", .{name});
            failed += 1;
            continue;
        };
        // the same bindings berryd installs, with the messages recorded instead of sent
        emitted_len = 0;
        berry_api.emit = record;
        berry_api.reset();
        berry_api.register(&vm);
        var prelude_buf: [256]u8 = undefined;
        var message_buf: [512]u8 = undefined;
        var shaken_buf: [512]u8 = undefined;
        const prelude_status = vm.run("prelude", berry_api.prelude);
        if (prelude_status != .ok) {
            std.debug.print("  {s}: the prelude would not run: {s}\n", .{ name, vm.failureText(prelude_status, &prelude_buf) });
            failed += 1;
            vm.deinit();
            continue;
        }
        const status = vm.runFor(name, source, fixture_budget_ns);
        const message = vm.failureText(status, &message_buf);

        // the prelude catches a raising handler rather than letting it out, so the only evidence
        // is what it printed. that is the thing to look for: silence here is the pass.
        var shaken: ?[]const u8 = null;
        if (exercise and status == .ok and !must_fail) {
            const exercised = vm.runFor("exercise", exercise_source, exercise_budget_ns);
            if (exercised != .ok) {
                shaken = vm.failureText(exercised, &shaken_buf);
            } else if (std.mem.indexOf(u8, captured(), "handler for ") != null) {
                shaken = "a handler raised while it was being exercised";
            } else if (std.mem.indexOf(u8, captured(), "timer failed:") != null) {
                shaken = "a timer raised while it was being exercised";
            }
        }

        if (must_fail) {
            if (status == .ok) {
                std.debug.print("  {s}: PASSED, but the name says it must fail\n", .{name});
                failed += 1;
            } else {
                std.debug.print("  {s}: failed as it should ({s})\n", .{ name, message });
            }
        } else if (status != .ok) {
            std.debug.print("  {s}: {s}\n", .{ name, message });
            if (capture_len > 0) std.debug.print("    output: {s}\n", .{captured()});
            failed += 1;
        } else if (shaken) |why| {
            std.debug.print("  {s}: {s}\n", .{ name, why });
            if (capture_len > 0) std.debug.print("    output: {s}\n", .{captured()});
            failed += 1;
        } else if (exercise) {
            std.debug.print("  {s}: ok, survived the events\n", .{name});
        } else if (try sidecar(io, arena, dir, name, ".emits")) |wanted| {
            // one kind per line: the fixture says what it asked the device for, and the harness
            // checks the message actually left rather than trusting the script's own account
            var missing: usize = 0;
            var lines = std.mem.tokenizeAny(u8, wanted, "\r\n");
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " ");
                if (trimmed.len == 0) continue;
                const kind = std.meta.stringToEnum(messages.Kind, trimmed) orelse {
                    std.debug.print("  {s}: .emits names an unknown message kind \"{s}\"\n", .{ name, trimmed });
                    missing += 1;
                    continue;
                };
                if (emittedCount(kind) == 0) {
                    std.debug.print("  {s}: expected a {s} message, none was emitted\n", .{ name, trimmed });
                    missing += 1;
                }
            }
            if (missing > 0) failed += 1 else std.debug.print("  {s}: ok, {d} message(s) emitted\n", .{ name, emitted_len });
        } else if (try expectationFor(io, arena, dir, name)) |expected| {
            if (!std.mem.eql(u8, expected, captured())) {
                std.debug.print("  {s}: printed \"{s}\", expected \"{s}\"\n", .{ name, captured(), expected });
                failed += 1;
            } else {
                std.debug.print("  {s}: ok, output matched\n", .{name});
            }
        } else {
            std.debug.print("  {s}: ok\n", .{name});
        }

        // a run that allocated nothing did not reach the interpreter at all
        if (berry.alloc_calls == before) {
            std.debug.print("  {s}: ran without allocating through the seam, which cannot happen\n", .{name});
            failed += 1;
        }
        vm.deinit();
    }

    std.debug.print("{d} fixture(s), {d} failure(s); arena high water {d} of {d} bytes, {d} script(s) stopped for running too long\n", .{
        names.items.len,
        failed,
        berry.arena.high_water,
        berry.arena.buf.len,
        berry.stops,
    });
    if (failed != 0) std.process.exit(1);
}

/// the `.expected` file beside a fixture, when there is one
fn expectationFor(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) !?[]const u8 {
    return sidecar(io, arena, dir, name, ".expected");
}

/// a file named after a fixture with a different extension
fn sidecar(io: std.Io, arena: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, ext: []const u8) !?[]const u8 {
    const stem = name[0 .. name.len - 3];
    const path = try std.fmt.allocPrint(arena, "{s}{s}", .{ stem, ext });
    return dir.readFileAlloc(io, path, arena, .limited(8 * 1024)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return e,
    };
}
