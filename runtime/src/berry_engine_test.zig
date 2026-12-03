//! tests of the zig side of the berry engine against the real interpreter, on the host.
//!
//! the .be fixtures fire their events from inside berry, so nothing in them ever executes the
//! native half of a call: `callGlobal`, the stack discipline around `be_pcall`, what is left
//! behind when a handler fails. those are the paths berryd runs ten times a second, and they are
//! what this file is for. it links the vendored c, so it belongs to `zig build test-berry` and
//! not to `zig build test`.
const std = @import("std");
const berry = @import("berry/vm.zig");
const api = @import("berry/api.zig");
const messages = @import("ipc/messages.zig");

extern fn be_top(vm: *berry.Bvm) c_int;

fn drop(_: messages.Message) void {}
fn quiet(_: []const u8) void {}

const budget_ns: u64 = 50 * std.time.ns_per_ms;

/// a vm set up the way berryd sets one up, with `source` run as its autoexec
fn start(source: []const u8) !berry.Vm {
    berry.heapInit(256);
    berry.sink = quiet;
    berry.clock = null;
    api.emit = drop;
    api.reset();
    var vm = berry.Vm.init() orelse return error.NoVm;
    api.register(&vm);
    try std.testing.expectEqual(berry.Status.ok, vm.run("prelude", api.prelude));
    try std.testing.expectEqual(berry.Status.ok, vm.run("autoexec", source));
    return vm;
}

const handlers =
    \\def _ok1(a) return a end
    \\def _ok4(a, b, c, d) return a end
    \\def _raise1(a) raise 'nope' end
    \\def _raise4(a, b, c, d) raise 'value_error', 'bad' end
    \\def _hog1(a) var l = [] while true l.push('xxxxxxxxxxxxxxxx' + str(l.size())) end end
    \\def _hog4(a, b, c, d) _hog1(a) end
;

const one = [_]api.Arg{.{ .int = 100 }};
const four = [_]api.Arg{ .{ .text = "button" }, .{ .text = "left" }, .{ .text = "press" }, .{ .int = 0 } };

var err_buf: [256]u8 = undefined;

fn call(vm: *berry.Vm, name: [*:0]const u8, args: []const api.Arg) bool {
    return api.callGlobal(vm, name, args, budget_ns, &err_buf) == null;
}

fn failure(vm: *berry.Vm, name: [*:0]const u8, args: []const api.Arg) []const u8 {
    return api.callGlobal(vm, name, args, budget_ns, &err_buf) orelse "";
}

test "a call that returns leaves the stack where it found it" {
    var vm = try start(handlers);
    defer vm.deinit();
    const base = be_top(vm.handle);
    for (0..100) |_| {
        try std.testing.expect(call(&vm, "_ok1", &one));
        try std.testing.expect(call(&vm, "_ok4", &four));
    }
    try std.testing.expectEqual(base, be_top(vm.handle));
}

test "a call that raises leaves the stack where it found it" {
    var vm = try start(handlers);
    defer vm.deinit();
    const base = be_top(vm.handle);
    for (0..100) |_| {
        try std.testing.expect(!call(&vm, "_raise1", &one));
        try std.testing.expect(!call(&vm, "_raise4", &four));
    }
    try std.testing.expectEqual(base, be_top(vm.handle));
}

test "a call that runs out of memory leaves the stack where it found it" {
    var vm = try start(handlers);
    defer vm.deinit();
    const base = be_top(vm.handle);
    try std.testing.expect(!call(&vm, "_hog1", &one));
    try std.testing.expectEqual(base, be_top(vm.handle));
    try std.testing.expect(!call(&vm, "_hog4", &four));
    try std.testing.expectEqual(base, be_top(vm.handle));
}

test "a call to a function that does not exist leaves the stack where it found it" {
    var vm = try start(handlers);
    defer vm.deinit();
    const base = be_top(vm.handle);
    try std.testing.expect(!call(&vm, "_absent", &one));
    try std.testing.expectEqual(base, be_top(vm.handle));
}

test "a failed call says what failed, not what happened to be on the stack" {
    var vm = try start(handlers);
    defer vm.deinit();
    // a one-operand raise keeps its message in the value; this was once reported as "nil"
    try std.testing.expectEqualStrings("nope", failure(&vm, "_raise1", &one));
    try std.testing.expectEqualStrings("value_error: bad", failure(&vm, "_raise4", &four));
    // nothing is left behind when memory runs out; this was once reported as "100", the argument
    try std.testing.expectEqualStrings("out of memory", failure(&vm, "_hog1", &one));
    try std.testing.expectEqualStrings("tc002_error: no such function", failure(&vm, "_absent", &one));
}

test "the vm still works after a call ran it out of memory" {
    var vm = try start(handlers);
    defer vm.deinit();
    for (0..3) |_| try std.testing.expect(!call(&vm, "_hog1", &one));
    try std.testing.expect(call(&vm, "_ok4", &four));
}

/// keeps everything it is given, which is how a script comes to leave the heap full between
/// events
const hoarder =
    \\var hoard = []
    \\def _more(a) hoard.push('x' * 1000 + str(hoard.size())) end
    \\def _seen(kind, topic, payload, filter) return size(payload) end
;

test "an event too big for what is left of the heap fails the call, not the process" {
    var vm = try start(hoarder);
    defer vm.deinit();
    const base = vm.top();
    // a kilobyte at a time until berry refuses: what is left is then less than a kilobyte
    var filled = false;
    for (0..1000) |_| {
        if (call(&vm, "_more", &one)) continue;
        filled = true;
        break;
    }
    try std.testing.expect(filled);

    var payload: [8192:0]u8 = undefined;
    @memset(&payload, 'p');
    const args = [_]api.Arg{ .{ .text = "mqtt" }, .{ .text = "a/topic" }, .{ .text = &payload }, .{ .text = "a/#" } };
    try std.testing.expectEqualStrings("out of memory", failure(&vm, "_seen", &args));
    try std.testing.expectEqual(base, vm.top());
}

const objects =
    \\class Plain def tostring() return 'a plain thing' end end
    \\class Raises def tostring() raise 'value_error', 'no text for you' end end
    \\class Loops def tostring() while true end end end
;

fn evalShown(vm: *berry.Vm, source: []const u8, buf: []u8) !berry.Vm.Shown {
    try std.testing.expectEqual(berry.Status.ok, vm.run("eval", source));
    return vm.show(budget_ns, buf);
}

var fake_ns: u64 = 0;
fn steppingClock() u64 {
    fake_ns += std.time.ns_per_ms;
    return fake_ns;
}

test "an eval's result is shown as berry prints it" {
    var vm = try start(objects);
    defer vm.deinit();
    var buf: [128]u8 = undefined;
    const base = vm.top();
    try std.testing.expectEqualStrings("42", (try evalShown(&vm, "return 6 * 7", &buf)).text);
    vm.settle(base);
    try std.testing.expectEqualStrings("[1, 2, 3]", (try evalShown(&vm, "return [1, 2, 3]", &buf)).text);
    vm.settle(base);
    try std.testing.expectEqualStrings("a plain thing", (try evalShown(&vm, "return Plain()", &buf)).text);
    vm.settle(base);
    try std.testing.expectEqualStrings("nil", (try evalShown(&vm, "var x = 1", &buf)).text);
    vm.settle(base);
}

test "a result whose tostring raises is a failed eval, not a dead process" {
    var vm = try start(objects);
    defer vm.deinit();
    var buf: [128]u8 = undefined;
    const shown = try evalShown(&vm, "return Raises()", &buf);
    try std.testing.expect(!shown.ok);
    try std.testing.expectEqualStrings("value_error: no text for you", shown.text);
}

test "a result whose tostring never returns is stopped by the watchdog" {
    var vm = try start(objects);
    defer vm.deinit();
    berry.clock = steppingClock;
    defer berry.clock = null;
    var buf: [128]u8 = undefined;
    const shown = try evalShown(&vm, "return Loops()", &buf);
    try std.testing.expect(!shown.ok);
    try std.testing.expect(std.mem.startsWith(u8, shown.text, "timeout"));
}

const catchers =
    \\def _catch(a)
    \\  try
    \\    while true end
    \\  except ..
    \\    return 'caught'
    \\  end
    \\end
    \\def _stubborn(a)
    \\  while true
    \\    try
    \\      while true end
    \\    except ..
    \\    end
    \\  end
    \\end
;

test "a script cannot catch the watchdog" {
    var vm = try start(catchers);
    defer vm.deinit();
    berry.clock = steppingClock;
    defer berry.clock = null;
    const stops = berry.stops;
    // on the code before this test, `_catch` returned normally: the timeout was an exception
    // like any other, the deadline had been disarmed to raise it, and whatever the handler did
    // next ran unwatched. `_stubborn` is the same thing in a loop, and never came back at all.
    try std.testing.expect(std.mem.startsWith(u8, failure(&vm, "_catch", &one), "timeout"));
    try std.testing.expect(std.mem.startsWith(u8, failure(&vm, "_stubborn", &one), "timeout"));
    try std.testing.expectEqual(stops + 2, berry.stops);
    // and the vm is usable afterwards
    try std.testing.expect(call(&vm, "_catch", &one) == false);
}

test "true and false are accepted where a script says yes or no" {
    var vm = try start(
        \\panel.clear()
        \\panel.rect(0, 0, 5, 5, 0xff0000, true)
        \\panel.rect(0, 0, 5, 5, 0xff0000, false)
        \\panel.rect(0, 0, 5, 5, 0xff0000, 1)
        \\panel.rect(0, 0, 5, 5, 0xff0000)
    );
    defer vm.deinit();
    // `true` was read as "not a number" and fell back to the default, an outline
    try std.testing.expect(api.doc.elements[0].body.rect.filled);
    try std.testing.expect(!api.doc.elements[1].body.rect.filled);
    try std.testing.expect(api.doc.elements[2].body.rect.filled);
    try std.testing.expect(!api.doc.elements[3].body.rect.filled);
}

test "the watchdog stops a handler that spends its time inside native calls" {
    var vm = try start(
        \\def _busy(a) while true tc002.brightness(50) end end
    );
    defer vm.deinit();
    berry.clock = steppingClock;
    defer berry.clock = null;
    // the fake clock moves a millisecond each time the watchdog looks at it, so a 50 ms budget
    // is fifty looks. berry looks every 2^15 instructions, and a native call is one instruction
    // however long it takes: this loop used to make well over a hundred thousand calls before
    // the fiftieth look. it is also looked at every few native calls now.
    const before = api.calls;
    try std.testing.expect(std.mem.startsWith(u8, failure(&vm, "_busy", &one), "timeout"));
    try std.testing.expect(api.calls - before < 10_000);
}
