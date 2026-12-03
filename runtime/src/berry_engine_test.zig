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
    api.doc = .{};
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
    try std.testing.expectEqualStrings("no such function", failure(&vm, "_absent", &one));
}

test "the vm still works after a call ran it out of memory" {
    var vm = try start(handlers);
    defer vm.deinit();
    for (0..3) |_| try std.testing.expect(!call(&vm, "_hog1", &one));
    try std.testing.expect(call(&vm, "_ok4", &four));
}
