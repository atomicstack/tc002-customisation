//! the zig side of the vendored berry interpreter.
//!
//! berry asks its host for two things: somewhere to put output, and an allocator. both are extern
//! symbols exported here, so the vendored c never learns whether it is running under the fixture
//! harness or under berryd. phase 2 replaces the bodies -- output goes to the log ring, allocation
//! to a fixed arena -- without touching vendor/.
//!
//! this module is deliberately not reachable from src/root.zig: the aggregator's tests are pure
//! zig and must not start requiring a c toolchain. `zig build test-berry` is where this is
//! exercised.
const std = @import("std");
const Arena = @import("arena.zig").Arena;

/// berry's `berrorcode`, which every entry point returns
pub const Status = enum(c_int) {
    ok = 0,
    exit = 1,
    malloc_fail = 2,
    exception = 3,
    syntax_error = 4,
    exec_error = 5,
    io_error = 6,
    /// ours, not berry's: what the watchdog throws (TC002_BE_TIMEOUT in port/be_port.c). it is
    /// a status and not an exception so that no `except` can catch it.
    timeout = 64,
    _,
};

pub const Bvm = opaque {};

extern fn be_vm_new() ?*Bvm;
extern fn be_vm_delete(vm: *Bvm) void;
extern fn be_loadbuffer(vm: *Bvm, name: [*:0]const u8, buffer: [*]const u8, length: usize) c_int;
extern fn be_pcall(vm: *Bvm, argc: c_int) c_int;
extern fn be_pop(vm: *Bvm, n: c_int) void;
extern fn be_tostring(vm: *Bvm, index: c_int) [*:0]const u8;
extern fn be_top(vm: *Bvm) c_int;
extern fn be_pushvalue(vm: *Bvm, index: c_int) void;
extern fn be_returnvalue(vm: *Bvm) c_int;
extern fn be_pushntvfunction(vm: *Bvm, f: *const fn (vm: ?*Bvm) callconv(.c) c_int) void;
extern fn be_isstring(vm: *Bvm, index: c_int) bool;
extern fn be_isnil(vm: *Bvm, index: c_int) bool;
extern fn be_typename(vm: *Bvm, index: c_int) [*:0]const u8;
/// installs the watchdog hook. it lives in vendor/berry/port/be_port.c because the hook is
/// variadic, which zig cannot define, and because its raise longjmps -- which must not cross a
/// zig frame.
extern fn tc002_berry_install_hook(vm: *Bvm) void;

// -- the seam

/// where berry's output goes. null discards it, which is what a vm with nothing attached should do
/// rather than crash.
pub var sink: ?*const fn (text: []const u8) void = null;

/// how many times berry has allocated through us
pub var alloc_calls: usize = 0;

/// the vm's whole heap. static, because this runtime has no allocator of its own and the point of
/// the exercise is that a script cannot reach past a bound we chose. `heapInit` decides how much
/// of it a given vm may actually use, so the `berry.heap_kb` setting can shrink the arena without
/// anything here needing to allocate.
pub const heap_max_bytes = 256 * 1024;
var heap_buf: [heap_max_bytes]u8 align(8) = undefined;
pub var arena: Arena = undefined;
var arena_ready = false;

/// give the vm a heap of `kb` kilobytes, clamped to what is reserved. call before `Vm.init`.
pub fn heapInit(kb: usize) void {
    const want = @min(kb * 1024, heap_max_bytes);
    arena = Arena.init(heap_buf[0..@max(want, 4096)]);
    arena_ready = true;
}

export fn tc002_berry_write(buffer: [*]const u8, length: usize) void {
    if (sink) |f| f(buffer[0..length]);
}

export fn tc002_berry_malloc(size: usize) ?*anyopaque {
    if (!arena_ready) heapInit(heap_max_bytes / 1024);
    alloc_calls += 1;
    return @ptrCast(arena.alloc(size));
}

export fn tc002_berry_free(ptr: ?*anyopaque) void {
    const p: [*]u8 = @ptrCast(ptr orelse return);
    arena.free(p);
}

export fn tc002_berry_realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque {
    if (!arena_ready) heapInit(heap_max_bytes / 1024);
    alloc_calls += 1;
    const p: ?[*]u8 = @ptrCast(ptr);
    // c's realloc is not told the old size; the arena's own header knows it, and copying the whole
    // old block is always safe because it is by definition what the caller was given
    const old = if (p) |q| arena.sizeOf(q) else 0;
    return @ptrCast(arena.realloc(p, old, size));
}

// -- the watchdog
//
// a script that loops forever is not a crash: the process stays healthy and simply stops coming
// back. berry's observability hook fires every 2^15 instructions (see berry_conf.h), which is about
// 3.9 ms at the 8.4M instructions/s measured on this device, so a deadline is enforced to within
// one sample of where it was set.

/// the host's clock. a function pointer rather than a direct call because this module is built for
/// the device and for the host test harness, and they do not share a clock.
pub var clock: ?*const fn () u64 = null;

/// when the running script must be stopped. zero disarms it.
pub var deadline_ns: u64 = 0;

/// how many scripts have been stopped for running too long
pub var stops: u32 = 0;

/// true while the clock is being read because a native call returned, false when it is the
/// instruction heartbeat asking. the device's clock does not care. the fixture harness's clock
/// does: it advances by one tick per reading so that a budget means a number of heartbeats, and
/// a reading per native call would spend that budget on a script that was merely busy.
pub var after_native: bool = false;

export fn tc002_berry_should_stop(native: c_int) c_int {
    if (deadline_ns == 0) return 0;
    after_native = native != 0;
    defer after_native = false;
    const now = (clock orelse return 0)();
    if (now < deadline_ns) return 0;
    stops +|= 1;
    deadline_ns = 0; // disarm, so the raise this triggers is not itself interrupted
    return 1;
}

// -- the wrapper

pub const Vm = struct {
    handle: *Bvm,
    /// whether the last `run` or `compile` failed before anything ran. a source that will not
    /// parse and a script that raised leave differently shaped remains, and `failureText` has to
    /// know which it is looking at.
    load_failed: bool = false,

    /// null when the interpreter could not start, which on this device means the arena refused
    pub fn init() ?Vm {
        const handle = be_vm_new() orelse return null;
        tc002_berry_install_hook(handle);
        return .{ .handle = handle };
    }

    pub fn deinit(self: *Vm) void {
        be_vm_delete(self.handle);
    }

    /// compile and run one source buffer. `name` is what appears in a traceback; it is truncated
    /// rather than rejected, because a fixture's filename is not worth failing a run over.
    pub fn run(self: *Vm, name: []const u8, source: []const u8) Status {
        var name_buf: [64]u8 = undefined;
        const n = @min(name.len, name_buf.len - 1);
        @memcpy(name_buf[0..n], name[0..n]);
        name_buf[n] = 0;
        const loaded: Status = @fromBackingInt(@intCast(be_loadbuffer(self.handle, @ptrCast(&name_buf), source.ptr, source.len)));
        self.load_failed = loaded != .ok;
        if (loaded != .ok) return loaded;
        return @fromBackingInt(@intCast(be_pcall(self.handle, 0)));
    }

    /// compile without running. this is what `PUT /berry/scripts/{name}` is checked with: a script
    /// that will not compile never reaches flash, and the client hears the parser's own words.
    pub fn compile(self: *Vm, name: []const u8, source: []const u8) Status {
        var name_buf: [64]u8 = undefined;
        const n = @min(name.len, name_buf.len - 1);
        @memcpy(name_buf[0..n], name[0..n]);
        name_buf[n] = 0;
        const st: Status = @fromBackingInt(@intCast(be_loadbuffer(self.handle, @ptrCast(&name_buf), source.ptr, source.len)));
        self.load_failed = st != .ok;
        // a successful compile leaves the closure on the stack; nothing here wants it
        if (st == .ok) be_pop(self.handle, 1);
        return st;
    }

    /// run with a deadline: the watchdog raises inside the script once `budget_ns` has passed.
    /// needs `clock` installed, and silently behaves like `run` without one.
    pub fn runFor(self: *Vm, name: []const u8, source: []const u8, budget_ns: u64) Status {
        if (clock) |f| deadline_ns = f() + budget_ns;
        defer deadline_ns = 0;
        return self.run(name, source);
    }

    /// the value on top of the stack as berry would print it, copied into `buf`. when producing
    /// the text failed, `ok` is false and the text is the reason. this is how an eval's result is
    /// read.
    ///
    /// turning a value into text is not a read. an instance answers through its own `tostring()`
    /// method, which is the script's code, and anything else that is not already a string needs
    /// an allocation. so the conversion runs as a protected call under the watchdog, like every
    /// other piece of script: `tc002 berry eval` of an object whose `tostring()` raised used to
    /// abort berryd, and one whose `tostring()` looped hung it for good, because by then the
    /// deadline had been disarmed.
    pub fn show(self: *Vm, budget_ns: u64, buf: []u8) Shown {
        const base = self.top();
        defer self.settle(base);
        be_pushntvfunction(self.handle, showNative);
        be_pushvalue(self.handle, -2);
        if (clock) |f| deadline_ns = f() + budget_ns;
        defer deadline_ns = 0;
        const st: Status = @fromBackingInt(@intCast(be_pcall(self.handle, 1)));
        if (st != .ok) {
            self.load_failed = false;
            return .{ .ok = false, .text = self.failureText(st, buf) };
        }
        // the result is where the function was, under the argument
        return .{ .ok = true, .text = clip(buf, self.plainText(-2)) };
    }

    pub const Shown = struct { ok: bool, text: []const u8 };

    fn showNative(v: ?*Bvm) callconv(.c) c_int {
        const vm = v.?;
        _ = be_tostring(vm, 1); // converts the argument where it stands
        be_pushvalue(vm, 1);
        return be_returnvalue(vm);
    }

    /// the message from a failed `be_pcall`, which is not shaped like a compile failure: berry
    /// leaves the exception **value** at -2 and its **argument** at -1, and its own `be_dumpexcept`
    /// prints them as `value: argument`. reading -1 alone is how `raise 'nope'` came back as "nil",
    /// because a one-operand raise puts the message in the value and leaves the argument nil.
    ///
    /// the text is copied into `buf`, so it outlives the values it was read from.
    pub fn exceptText(self: *Vm, buf: []u8) []const u8 {
        const value = self.plainText(-2);
        const arg = self.plainText(-1);
        if (arg.len == 0 or std.mem.eql(u8, arg, "nil")) return clip(buf, value);
        return std.fmt.bufPrint(buf, "{s}: {s}", .{ value, arg }) catch clip(buf, value);
    }

    /// what a failed call has to say for itself, whatever kind of failure it was. only an
    /// exception leaves two values behind; running out of memory leaves **nothing**, and reading
    /// the top of the stack then reads one of the call's own arguments -- which is how a full
    /// heap was once logged as "a timer failed: 100", the 100 being the tick's elapsed time.
    pub fn failureText(self: *Vm, st: Status, buf: []u8) []const u8 {
        return switch (st) {
            .ok => "",
            // the parser's message is complete as it stands ("name:3: unexpected symbol"), and
            // prefixing it with the exception's name would only say "syntax_error" in front
            .exception => if (self.load_failed) clip(buf, self.plainText(-1)) else self.exceptText(buf),
            .malloc_fail => "out of memory",
            .timeout => "timeout: the script ran longer than it is allowed to",
            .exit => "the script called exit",
            else => "the call failed",
        };
    }

    /// the value at `index` as text, without running any script and without allocating. berry's
    /// own `be_tostring` converts in place: for an instance that means calling its `tostring()`
    /// method, and for a number it means allocating a string. neither is acceptable where this
    /// is used, straight after a failure and outside any protected call -- a raise there has
    /// nowhere to land and aborts the process, and the heap may be the thing that just ran out.
    fn plainText(self: *Vm, index: c_int) []const u8 {
        if (be_isstring(self.handle, index)) return std.mem.span(be_tostring(self.handle, index));
        if (be_isnil(self.handle, index)) return "nil";
        return std.mem.span(be_typename(self.handle, index));
    }

    fn clip(buf: []u8, text: []const u8) []const u8 {
        const n = @min(text.len, buf.len);
        @memcpy(buf[0..n], text[0..n]);
        return buf[0..n];
    }

    /// how many values are on berry's stack. read it before a call and hand it to `settle` after.
    pub fn top(self: *Vm) c_int {
        return be_top(self.handle);
    }

    /// drop everything above `base`, so the stack is exactly as deep as it was when `base` was
    /// read. this is the only way anything here cleans up after a call, because how much a call
    /// leaves behind depends on how it ended: the return value and every argument on success, two
    /// more on an exception, none more when memory ran out. popping a fixed count is right for
    /// one of those and wrong for the rest -- too few leaked a slot per timer tick until the heap
    /// was gone, and too many walks the stack pointer below its base, which nothing checks.
    pub fn settle(self: *Vm, base: c_int) void {
        const now = be_top(self.handle);
        if (now > base) be_pop(self.handle, now - base);
    }
};
