//! tc002-berryd: the script interpreter, in a process of its own.
//!
//! the supervisor spawns it as uid 1001 with the ipc socket on fd 3 and sends its settings once.
//! it holds one berry vm on a fixed heap and reports what that heap is doing once a second. it
//! holds no authoritative state, opens no file and — deliberately — has no network descriptor at
//! all: everything a script eventually reaches goes back through the supervisor, so a script that
//! misbehaves can drive the panel but cannot open a socket.
//!
//! the second core is the point. a vm that spends 10 ms on a frame is spending it somewhere the
//! renderer's 60 fps loop never notices, and the measured cost of getting the result back is 8.3
//! microseconds (`zig build ipcbench`).
//!
//! the once-a-second report doubles as the liveness ping. a script stuck in a loop leaves this
//! process perfectly healthy and simply silent, so silence is the signal the supervisor watches.
const build_options = @import("build_options");
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys/linux.zig");
const log = @import("sys/log.zig");
const messages = @import("ipc/messages.zig");
const codec = @import("ipc/codec.zig");
const berry = @import("berry/vm.zig");
const store = @import("berry/store.zig");
const berry_api = @import("berry/api.zig");
const config = @import("supervisor/config.zig");
const actions = @import("input/actions.zig");

// simple_panic, with the one function 0.17.0 cannot compile replaced
pub const panic = @import("sys/panic.zig");
pub const std_options: std.Options = .{ .enable_segfault_handler = false };

const supervisor_fd: sys.Fd = 3;
/// often enough that two missed reports are still inside the supervisor's patience, and cheap:
/// the message is twenty bytes
const report_interval_ns: u64 = 1 * std.time.ns_per_s;
/// how often script timers are looked at. a hundred milliseconds is finer than anything a clock
/// script needs and coarse enough that an idle device is not woken sixty times a second for
/// nothing -- the renderer already owns that job.
const tick_interval_ns: u64 = 100 * std.time.ns_per_ms;
/// while a script is pushing frames, timers are looked at often enough to drive sixty a second.
/// the panel cannot show more than that, so there is nothing above it worth waking for.
const stream_tick_interval_ns: u64 = 16 * std.time.ns_per_ms;
/// how long after the last pushed frame the fine tick keeps running
const stream_idle_ns: u64 = 2 * std.time.ns_per_s;
/// the settings should arrive immediately after the spawn; without them there is nothing to be
const config_wait_ns: u64 = 10 * std.time.ns_per_s;

var packet_buf: [codec.max_message]u8 = undefined;
var out_buf: [codec.max_message]u8 = undefined;
/// our copy of what the supervisor holds. the supervisor owns it; this is what a fresh vm is
/// handed so that a saved script survives a power cycle.
var scripts: store.Store = .{};

const Tag = enum(u64) { ipc, timer };

fn send(msg: messages.Message) void {
    const packet = messages.encodePacket(msg, 0, 0, &out_buf) catch return;
    sys.sendPacket(supervisor_fd, packet) catch {};
}

/// where a script's `print` goes: stdout, which the supervisor is already reading into the log
/// ring for every child it spawns. no new plumbing, and a script's output lands in `GET /logs`
/// beside everything else that happened.
fn toLog(text: []const u8) void {
    _ = sys.write(1, text) catch {};
}

fn report() void {
    send(.{ .berry_status = .{
        .heap_bytes = @intCast(berry.arena.buf.len),
        .heap_used = @intCast(berry.arena.used),
        .heap_high_water = @intCast(berry.arena.high_water),
        .alloc_failures = berry.arena.failures,
        .stops = berry.stops,
    } });
}

/// block until the supervisor sends the settings, or give up
fn waitConfig() ?messages.BerryConfig {
    const deadline = sys.monotonicNs() + config_wait_ns;
    while (sys.monotonicNs() < deadline) {
        if (sys.recvPacket(supervisor_fd, &packet_buf) catch null) |bytes| {
            const p = messages.decodePacket(bytes) catch continue;
            if (p.message == .berry_config) return p.message.berry_config;
            continue;
        }
        sys.nanosleep(5 * std.time.ns_per_ms);
    }
    return null;
}

/// what the supervisor asked for: compile a script, forget one, evaluate a snippet, or start over.
fn onScript(vm: *berry.Vm, w: messages.BerryScript, handler_ms: u16) void {
    const op: messages.BerryScript.Op = @fromBackingInt(@intCast(@min(w.op, 3)));
    const name = w.name.slice();
    // whatever any of these leaves on berry's stack, it is gone by the time this returns
    const base = vm.top();
    defer vm.settle(base);
    var text_buf: [config.text_max]u8 = undefined;
    switch (op) {
        .put => {
            const st = vm.compile(name, w.slice());
            if (st != .ok) {
                const text = vm.failureText(st, &text_buf);
                log.warn("{s} will not compile: {s}", .{ name, text });
                send(.{ .berry_result = .{ .outcome = 1, .name = w.name, .text = config.Text.init(text) } });
                return;
            }
            scripts.put(name, w.slice()) catch |e| {
                send(.{ .berry_result = .{ .outcome = 3, .name = w.name, .text = config.Text.init(@errorName(e)) } });
                return;
            };
            send(.{ .berry_result = .{ .outcome = 0, .name = w.name } });
        },
        .delete => _ = scripts.remove(name),
        .eval => {
            const budget_ns = @as(u64, handler_ms) * std.time.ns_per_ms;
            const st = vm.runFor("eval", w.slice(), budget_ns);
            var ok = st == .ok;
            var text: []const u8 = "";
            if (!ok) {
                // a raise, a syntax error and a full heap leave different shapes behind; the
                // caller wants the message either way
                text = vm.failureText(st, &text_buf);
            } else {
                // the value the snippet evaluated to. turning it into text runs the script's own
                // tostring() for an object, so that can fail too, and then the reason is the text.
                // berry's own repl prints a result only when it is not nil, and "nil" is not
                // something a caller wants shown as output.
                const shown = vm.show(budget_ns, &text_buf);
                ok = shown.ok;
                text = if (shown.ok and std.mem.eql(u8, shown.text, "nil")) "" else shown.text;
            }
            send(.{ .berry_result = .{ .outcome = if (ok) 0 else 2, .name = w.name, .text = config.Text.init(text) } });
        },
        .reload => runAutoexec(vm, handler_ms),
    }
}

/// the script named `autoexec`, run once the supervisor has handed over the whole set. this is
/// what makes a device that was power-cycled come back doing what it was told to do.
fn runAutoexec(vm: *berry.Vm, handler_ms: u16) void {
    const source = scripts.get("autoexec") orelse return;
    // a script's return value is left on the stack like any other, and a reload runs this again
    const base = vm.top();
    defer vm.settle(base);
    const st = vm.runFor("autoexec", source, @as(u64, handler_ms) * std.time.ns_per_ms);
    if (st == .ok) {
        log.info("autoexec ran, {d} bytes", .{source.len});
    } else {
        var text_buf: [config.text_max]u8 = undefined;
        log.warn("autoexec failed: {s}", .{vm.failureText(st, &text_buf)});
    }
}

pub fn main(init: std.process.Init.Minimal) u8 {
    _ = init;
    log.program = "tc002-berryd";
    log.info("build {s}", .{@import("build_id").build_id});

    const cfg = waitConfig() orelse {
        log.err("no settings arrived; nothing to run", .{});
        return 1;
    };

    berry.sink = toLog;
    berry.clock = sys.monotonicNs;
    berry.heapInit(cfg.heap_kb);

    var vm = berry.Vm.init() orelse {
        log.err("the interpreter would not start in {d} kb", .{cfg.heap_kb});
        return 1;
    };
    defer vm.deinit();

    // the natives, then the prelude that gathers them into the tc002 and panel modules
    berry_api.emit = send;
    berry_api.register(&vm);
    {
        const st = vm.run("prelude", berry_api.prelude);
        if (st != .ok) {
            var text_buf: [config.text_max]u8 = undefined;
            log.err("the prelude would not run: {s}", .{vm.failureText(st, &text_buf)});
            return 1;
        }
        vm.settle(0); // its return value; from here on the stack is empty between calls
    }
    log.info("berry up: {d} kb of heap, {d} ms per handler", .{ cfg.heap_kb, cfg.handler_ms });
    report();

    const ep = sys.epollCreate() catch |e| {
        log.err("epoll: {s}", .{sys.errText(e)});
        return 1;
    };
    const timer = sys.timerfdCreate() catch |e| {
        log.err("timerfd: {s}", .{sys.errText(e)});
        return 1;
    };
    sys.epollAdd(ep, supervisor_fd, linux.EPOLL.IN, @backingInt(Tag.ipc)) catch return 1;
    sys.epollAdd(ep, timer, linux.EPOLL.IN, @backingInt(Tag.timer)) catch return 1;

    var last_tick = sys.monotonicNs();
    var next_report = last_tick + report_interval_ns;
    sys.timerfdArmAt(timer, last_tick + tick_interval_ns) catch {};
    const budget_ns = @as(u64, cfg.handler_ms) * std.time.ns_per_ms;

    var events: [4]sys.Event = undefined;
    var call_err: [config.text_max]u8 = undefined;
    while (true) {
        const n = sys.epollWait(ep, &events, 1000) catch |e| {
            log.err("epoll wait: {s}", .{sys.errText(e)});
            return 1;
        };
        for (events[0..n]) |ev| {
            switch (@as(Tag, @fromBackingInt(@intCast(ev.data.u64)))) {
                .ipc => while (sys.recvPacket(supervisor_fd, &packet_buf) catch |e| {
                    // the supervisor is gone: so are we, and pdeathsig would have done it anyway
                    log.info("the supervisor closed the channel: {s}", .{sys.errText(e)});
                    return 0;
                }) |bytes| {
                    const p = messages.decodePacket(bytes) catch continue;
                    switch (p.message) {
                        // settings can change while we run; the heap cannot be resized under a
                        // live vm, so a heap change is the supervisor's cue to replace us
                        .berry_config => |c| log.info("settings updated: {d} ms per handler", .{c.handler_ms}),
                        .berry_script => |w| onScript(&vm, w, cfg.handler_ms),
                        .berry_event => |e| {
                            // an arrival. a script sees the topic and the payload as strings; the
                            // handler name is the event source, so one script can listen to both.
                            // static rather than stack: the payload cap is derived from the mqtt
                            // packet buffer now, so these are kilobytes and berryd handles one
                            // event at a time
                            const z = struct {
                                var topic: [messages.BerryEvent.topic_max + 1]u8 = undefined;
                                var payload: [messages.BerryEvent.payload_max + 1]u8 = undefined;
                                var filter: [messages.BerryEvent.topic_max + 1]u8 = undefined;
                            };
                            const topic_z = berry_api.zcopy(&z.topic, e.topicSlice());
                            const payload_z = berry_api.zcopy(&z.payload, e.payloadSlice());
                            const filter_z = berry_api.zcopy(&z.filter, e.filterSlice());
                            const which: []const u8 = if (e.kind == @backingInt(messages.BerryEvent.Op.ntfy)) "ntfy" else "mqtt";
                            if (berry_api.callGlobal(&vm, "_tc002_dispatch", &.{
                                .{ .text = if (std.mem.eql(u8, which, "ntfy")) "ntfy" else "mqtt" },
                                .{ .text = topic_z },
                                .{ .text = payload_z },
                                // the filter that matched, so a handler registered with
                                // `tc002.subscribe(filter, f)` hears only its own topics
                                .{ .text = filter_z },
                            }, budget_ns, &call_err)) |why| {
                                log.warn("a {s} handler failed: {s}", .{ which, why });
                            }
                        },
                        .input => |i| {
                            // the same control and event names the api uses, so a script and an
                            // http client are talking about the same button
                            const control = messages.enumFromInt(actions.Control, i.control) orelse continue;
                            const event = messages.enumFromInt(actions.EdgeEvent, i.event) orelse continue;
                            // the first argument is the event *name* the script registered under;
                            // the control and the edge follow it
                            if (berry_api.callGlobal(&vm, "_tc002_dispatch", &.{
                                .{ .text = "button" },
                                .{ .text = @tagName(control) },
                                .{ .text = @tagName(event) },
                                .{ .int = i.steps },
                            }, budget_ns, &call_err)) |why| {
                                log.warn("a button handler failed: {s}", .{why});
                            }
                        },
                        .stop => {
                            log.info("stopping", .{});
                            return 0;
                        },
                        else => {},
                    }
                },
                .timer => {
                    sys.timerfdDrain(timer);
                    const now = sys.monotonicNs();
                    const elapsed_ms = (now -| last_tick) / std.time.ns_per_ms;
                    last_tick = now;
                    if (elapsed_ms > 0) {
                        if (berry_api.callGlobal(&vm, "_tc002_tick", &.{.{ .int = @intCast(elapsed_ms) }}, budget_ns, &call_err)) |why| {
                            log.warn("a timer failed: {s}", .{why});
                        }
                    }
                    if (now >= next_report) {
                        report();
                        next_report = now + report_interval_ns;
                    }
                    const streaming = berry_api.last_push_ns != 0 and now -| berry_api.last_push_ns < stream_idle_ns;
                    sys.timerfdArmAt(timer, now + if (streaming) stream_tick_interval_ns else tick_interval_ns) catch {};
                },
            }
        }
    }
}
