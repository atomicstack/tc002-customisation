//! what a script can call.
//!
//! every function here is a berry native function -- a plain `int f(bvm*)`, which zig can define
//! because it is not variadic -- registered as a global under an underscored name. a small berry
//! prelude then gathers them into the `tc002` and `panel` modules, because assembling a module in
//! berry costs three lines and assembling one from c costs a compile-time table.
//!
//! nothing here touches the panel directly: berryd has no framebuffer and no network. a call turns
//! into an ipc message, the supervisor relays it, and the renderer does the work. that is what
//! keeps a script on the far side of a process boundary from anything it could break, and the
//! boundary costs 8.3 microseconds.
//!
//! the vocabulary is the api's, deliberately: bases are clock/art/canvas, elements are the same
//! ten kinds `/canvas` takes, colours are the same six hex digits. nothing gets a second name for
//! being said in berry.
const std = @import("std");
const vm_mod = @import("vm.zig");
const canvas = @import("../scene/canvas.zig");
const face = @import("../scene/face.zig");
const icons = @import("../scene/icons.zig");
const messages = @import("../ipc/messages.zig");
const sound_store = @import("../sound/store.zig");
const arbiter = @import("../scene/arbiter.zig");
const geometry = @import("../panel/geometry.zig");

const Bvm = vm_mod.Bvm;

// -- the berry stack api. only what these bindings need.

extern fn be_top(vm: *Bvm) c_int;
extern fn be_isbool(vm: *Bvm, index: c_int) bool;
extern fn be_tobool(vm: *Bvm, index: c_int) bool;
extern fn be_isnil(vm: *Bvm, index: c_int) bool;
extern fn be_isint(vm: *Bvm, index: c_int) bool;
extern fn be_isstring(vm: *Bvm, index: c_int) bool;
extern fn be_isnumber(vm: *Bvm, index: c_int) bool;
extern fn be_isreal(vm: *Bvm, index: c_int) bool;
extern fn be_toreal(vm: *Bvm, index: c_int) f64;
extern fn be_toint(vm: *Bvm, index: c_int) i64;
extern fn be_tostring(vm: *Bvm, index: c_int) [*:0]const u8;
extern fn be_strlen(vm: *Bvm, index: c_int) c_int;
extern fn be_pushint(vm: *Bvm, value: i64) void;
extern fn be_pushbool(vm: *Bvm, value: c_int) void;
extern fn be_pushnil(vm: *Bvm) void;
extern fn be_returnvalue(vm: *Bvm) c_int;
extern fn be_returnnilvalue(vm: *Bvm) c_int;
extern fn be_regfunc(vm: *Bvm, name: [*:0]const u8, f: *const fn (vm: ?*Bvm) callconv(.c) c_int) void;
extern fn be_raise(vm: *Bvm, except: [*:0]const u8, msg: ?[*:0]const u8) void;

// -- the host's side

/// how a call reaches the rest of the device. berryd points this at its supervisor channel; a test
/// can point it at a recorder.
pub var emit: ?*const fn (msg: messages.Message) void = null;

/// the document `panel.*` is building. one per vm: a script draws, then shows.
pub var doc: canvas.Document = .{};

/// counts for `/status`, so "my script is not drawing" has an answer that is not a guess
pub var calls: u32 = 0;
pub var refusals: u32 = 0;

fn send(msg: messages.Message) void {
    calls +|= 1;
    if (emit) |f| f(msg);
}

// -- argument helpers

/// a number argument as an integer; `fallback` when it is absent or not a number at all.
///
/// berry has two number types and a script does not choose between them: `52 / 2.0` is a real.
/// `be_toint` does not convert one, it reads the value's storage as though it held an integer,
/// so a real has to be asked for as a real. one too large for an integer saturates, which every
/// caller's range check then refuses. true and false count as 1 and 0, because that is what a
/// script passes where the api says "filled" or "loop".
fn argInt(vm: *Bvm, index: c_int, fallback: i64) i64 {
    if (index > be_top(vm)) return fallback;
    if (be_isint(vm, index)) return be_toint(vm, index);
    if (be_isbool(vm, index)) return @intFromBool(be_tobool(vm, index));
    if (be_isreal(vm, index)) {
        const r = be_toreal(vm, index);
        if (r != r) return fallback; // nan
        const limit: f64 = 4611686018427387904.0; // 2^62, exactly representable
        if (r >= limit) return 1 << 62;
        if (r <= -limit) return -(1 << 62);
        return @intFromFloat(r);
    }
    return fallback;
}

/// a coordinate or a size: whatever fits the sixteen bits a document stores it in. null means
/// the script asked for somewhere a document cannot say, and the caller refuses.
fn argCoord(vm: *Bvm, index: c_int, fallback: i16) ?i16 {
    return std.math.cast(i16, argInt(vm, index, fallback));
}

const bad_coord = "a coordinate or size is -32768 to 32767";

fn argText(vm: *Bvm, index: c_int) []const u8 {
    if (index > be_top(vm) or !be_isstring(vm, index)) return "";
    // berry strings can contain nul; validation must see the entire value.
    return be_tostring(vm, index)[0..@intCast(be_strlen(vm, index))];
}

/// a colour is either 0xrrggbb or "rrggbb". the integer is the fast path and the string is the
/// readable one; both are accepted because a script is read more often than it is run.
fn argColour(vm: *Bvm, index: c_int, fallback: [3]u8) [3]u8 {
    if (index > be_top(vm)) return fallback;
    if (be_isint(vm, index)) {
        const v: u32 = @truncate(@as(u64, @bitCast(be_toint(vm, index))));
        return .{ @truncate(v >> 16), @truncate(v >> 8), @truncate(v) };
    }
    if (be_isstring(vm, index)) {
        // the whole value, not the part before a nul: "ff0000\x00junk" is not six characters
        const text = be_tostring(vm, index)[0..@intCast(be_strlen(vm, index))];
        if (text.len == 6) {
            var out: [3]u8 = undefined;
            for (0..3) |i| {
                out[i] = std.fmt.parseInt(u8, text[i * 2 .. i * 2 + 2], 16) catch return fallback;
            }
            return out;
        }
    }
    return fallback;
}

fn refuse(vm: *Bvm, message: [*:0]const u8) c_int {
    refusals +|= 1;
    be_raise(vm, "tc002_error", message);
    return 0;
}

// -- the device verbs

fn sceneFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const name = argText(v, 1);
    const base: arbiter.Base = if (std.mem.eql(u8, name, "clock"))
        .clock
    else if (std.mem.eql(u8, name, "art"))
        .art
    else if (std.mem.eql(u8, name, "canvas"))
        .canvas
    else
        return refuse(v, "a scene is clock, art or canvas");
    send(.{ .set_base = .{ .base = @backingInt(base), .generator = 0xff, .seed = 0 } });
    return be_returnnilvalue(v);
}

fn brightnessFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const value = argInt(v, 1, -1);
    if (value < 1 or value > 100) return refuse(v, "brightness is 1 to 100");
    send(.{ .brightness = .{ .value = @intCast(value) } });
    return be_returnnilvalue(v);
}

fn notifyFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const text = argText(v, 1);
    if (text.len == 0 or text.len > 128 or !face.validText(text)) return refuse(v, "notification text must be 1 to 128 bytes of utf-8 without control characters but a newline");
    const colour = argColour(v, 2, .{ 255, 255, 255 });
    const seconds = argInt(v, 3, 5);
    if (seconds < arbiter.min_duration_s or seconds > arbiter.max_duration_s) return refuse(v, "a notification lasts 1 to 300 seconds");
    const name = argText(v, 4);
    if (be_top(v) >= 4 and !be_isnil(v, 4) and !arbiter.notification.validName(name)) return refuse(v, "a notification name is 1 to 255 letters, digits, _ or -");
    if (be_top(v) >= 5 and !be_isbool(v, 5)) return refuse(v, "stack must be a boolean");
    if (be_top(v) >= 6 and !be_isbool(v, 6)) return refuse(v, "hold must be a boolean");
    const stack = be_top(v) >= 5 and be_tobool(v, 5);
    const hold = be_top(v) >= 6 and be_tobool(v, 6);
    send(.{ .notify = messages.Notify.init(text, colour, @intCast(seconds), .{}).withOptions(name, stack, hold) });
    return be_returnnilvalue(v);
}

fn dismissFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const name = argText(v, 1);
    if (be_top(v) >= 1 and !arbiter.notification.validName(name)) return refuse(v, "a notification name is 1 to 255 letters, digits, _ or -");
    send(.{ .dismiss_notify = arbiter.notification.Name.init(name) });
    return be_returnnilvalue(v);
}

// -- drawing

fn clearFn(vm: ?*Bvm) callconv(.c) c_int {
    doc = .{};
    return be_returnnilvalue(vm.?);
}

fn addElement(v: *Bvm, e: canvas.Element) c_int {
    doc.add(e) catch return refuse(v, "the document is full");
    be_pushint(v, doc.count);
    return be_returnvalue(v);
}

fn pixelFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const x: i16 = argCoord(v, 1, 0) orelse return refuse(v, bad_coord);
    const y: i16 = argCoord(v, 2, 0) orelse return refuse(v, bad_coord);
    const colour = argColour(v, 3, .{ 255, 255, 255 });
    return addElement(v, .{ .box = .{ .x = x, .y = y, .w = 1, .h = 1 }, .colour = colour, .body = .pixel });
}

fn rectFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const x: i16 = argCoord(v, 1, 0) orelse return refuse(v, bad_coord);
    const y: i16 = argCoord(v, 2, 0) orelse return refuse(v, bad_coord);
    const w: i16 = argCoord(v, 3, 1) orelse return refuse(v, bad_coord);
    const h: i16 = argCoord(v, 4, 1) orelse return refuse(v, bad_coord);
    const colour = argColour(v, 5, .{ 255, 255, 255 });
    const filled = argInt(v, 6, 0) != 0;
    return addElement(v, .{ .box = .{ .x = x, .y = y, .w = w, .h = h }, .colour = colour, .body = .{ .rect = .{ .filled = filled } } });
}

fn textFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const x: i16 = argCoord(v, 1, 0) orelse return refuse(v, bad_coord);
    const y: i16 = argCoord(v, 2, 0) orelse return refuse(v, bad_coord);
    const text = argText(v, 3);
    if (text.len == 0) return refuse(v, "text needs something to say");
    if (!face.validText(text)) return refuse(v, "text must be utf-8 without control characters but a newline");
    const colour = argColour(v, 4, .{ 255, 255, 255 });
    const f = argFace(v, 5) orelse return refuse(v, "no face by that name; CANVAS.md lists them");
    const span = doc.addText(text) catch return refuse(v, "the document's text pool is full");
    return addElement(v, .{
        .box = .{ .x = x, .y = y, .w = 0, .h = 0 },
        .colour = colour,
        .body = .{ .text = .{ .span = span, .face = f, .alignment = .left } },
    });
}

/// a face by name, `small` when the argument is left off; null for a name no face has
fn argFace(vm: *Bvm, index: c_int) ?canvas.Font {
    if (index > be_top(vm) or be_isnil(vm, index)) return .small;
    return std.meta.stringToEnum(canvas.Font, argText(vm, index));
}

/// how many columns `text` takes in a face, so a script can centre or right-align it
fn textWidthFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const f = argFace(v, 2) orelse return refuse(v, "no face by that name; CANVAS.md lists them");
    be_pushint(v, face.textWidth(canvas.faceOf(f), argText(v, 1)));
    return be_returnvalue(v);
}

fn iconFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const x: i16 = argCoord(v, 1, 0) orelse return refuse(v, bad_coord);
    const y: i16 = argCoord(v, 2, 0) orelse return refuse(v, bad_coord);
    const name = argText(v, 3);
    const index = icons.indexOf(name) orelse return refuse(v, "no icon by that name");
    const colour = argColour(v, 4, .{ 255, 255, 255 });
    return addElement(v, .{
        .box = .{ .x = x, .y = y, .w = icons.size, .h = icons.size },
        .colour = colour,
        .body = .{ .icon = .{ .index = index } },
    });
}

fn subscribeFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const topic = argText(v, 1);
    if (topic.len == 0 or topic.len > messages.BerryEvent.topic_max) return refuse(v, "a topic is 1 to 96 characters");
    const e = messages.BerryEvent.init(.subscribe, topic, "") orelse return refuse(v, "a topic is 1 to 96 characters");

    send(.{ .berry_event = e });
    return be_returnnilvalue(v);
}

fn unsubscribeFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const topic = argText(v, 1);
    if (topic.len == 0 or topic.len > messages.BerryEvent.topic_max) return refuse(v, "a topic is 1 to 96 characters");
    const e = messages.BerryEvent.init(.unsubscribe, topic, "") orelse return refuse(v, "a topic is 1 to 96 characters");
    send(.{ .berry_event = e });
    return be_returnnilvalue(v);
}

fn publishFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const topic = argText(v, 1);
    if (topic.len == 0 or topic.len > messages.BerryEvent.topic_max) return refuse(v, "a topic is 1 to 96 characters");
    const payload = argText(v, 2);
    if (payload.len > messages.BerryEvent.payload_max) return refuse(v, "the payload is larger than one event carries");
    const e = messages.BerryEvent.init(.publish, topic, payload) orelse return refuse(v, "that topic and payload do not fit one event");
    send(.{ .berry_event = e });
    return be_returnnilvalue(v);
}

fn playFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    const name = argText(v, 1);
    if (!sound_store.validName(name)) return refuse(v, "a sound name is 1 to 32 of letters, digits, -, _ or .");
    const volume = argInt(v, 2, 0);
    if (volume < 0 or volume > 100) return refuse(v, "volume is 1 to 100, or 0 for the setting");
    const loop = argInt(v, 3, 0) != 0;
    send(.{ .sound_cmd = messages.SoundCmd.init(.play, name, @intCast(volume), loop) });
    return be_returnnilvalue(v);
}

fn stopSoundFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    send(.{ .sound_cmd = messages.SoundCmd.init(.stop, "", 0, false) });
    return be_returnnilvalue(v);
}

fn showFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    send(.{ .canvas = .{ .doc = doc } });
    be_pushint(v, doc.count);
    return be_returnvalue(v);
}

/// the document rendered to pixels and pushed as one frame of a stream.
///
/// the script draws with the same panel calls it would use for a canvas document; what differs is
/// where the result goes. a document installed on the canvas is animated by the renderer and is
/// bounded by the command path's two-a-second deduplication window. a pushed frame is pixels, and
/// the script owns every one of them at up to sixty a second.
///
/// the rendering happens here, in zig, against the renderer's own canvas code -- which is what
/// makes this affordable: twenty native draw calls measured 0.20 ms on the device, against 10.8 ms
/// for a script that touches all 832 pixels itself.
fn pushFn(vm: ?*Bvm) callconv(.c) c_int {
    const v = vm.?;
    stream_state.doc = doc;
    stream_seq +%= 1;
    if (vm_mod.clock) |f| last_push_ns = f();
    var frame: geometry.Rgb = geometry.black_rgb;
    stream_state.render(if (vm_mod.clock) |f| f() else 0, &frame);
    send(.{ .stream_frame = .{ .seq = stream_seq, .rgb = frame } });
    be_pushint(v, stream_seq);
    return be_returnvalue(v);
}

fn streamFn(vm: ?*Bvm) callconv(.c) c_int {
    send(.arm_stream);
    return be_returnnilvalue(vm.?);
}

/// the canvas state pushed frames are rendered through: the same code the renderer runs, so a
/// pushed frame and an installed document draw identically
var stream_state: canvas.State = .{};
var stream_seq: u32 = 0;

/// when the last frame was pushed. berryd looks at this to decide how often to run script timers:
/// a device driving an animation needs a tick fine enough to hit sixty frames a second, and an
/// idle one should not be woken sixty times a second to find there is nothing to do.
pub var last_push_ns: u64 = 0;

// -- registration

const Binding = struct { name: [*:0]const u8, f: *const fn (vm: ?*Bvm) callconv(.c) c_int };

const bindings = [_]Binding{
    .{ .name = "_tc002_scene", .f = sceneFn },
    .{ .name = "_tc002_brightness", .f = brightnessFn },
    .{ .name = "_tc002_notify", .f = notifyFn },
    .{ .name = "_tc002_dismiss", .f = dismissFn },
    .{ .name = "_tc002_subscribe", .f = subscribeFn },
    .{ .name = "_tc002_unsubscribe", .f = unsubscribeFn },
    .{ .name = "_tc002_publish", .f = publishFn },
    .{ .name = "_tc002_play", .f = playFn },
    .{ .name = "_tc002_stop_sound", .f = stopSoundFn },
    .{ .name = "_panel_clear", .f = clearFn },
    .{ .name = "_panel_pixel", .f = pixelFn },
    .{ .name = "_panel_rect", .f = rectFn },
    .{ .name = "_panel_text", .f = textFn },
    .{ .name = "_panel_text_width", .f = textWidthFn },
    .{ .name = "_panel_icon", .f = iconFn },
    .{ .name = "_panel_show", .f = showFn },
    .{ .name = "_panel_stream", .f = streamFn },
    .{ .name = "_panel_push", .f = pushFn },
};

/// gathers the underscored natives into two modules, and keeps the event bookkeeping here rather
/// than in zig.
///
/// handlers and timers are berry values; holding them from zig would mean a registry and a set of
/// reference rules, while holding them in a berry list costs nothing and cannot leak past the vm.
/// the zig side only ever calls `_tc002_dispatch` and `_tc002_tick`, which are plain globals.
///
/// a handler that raises is caught here, named in the log, and left registered -- one bad event is
/// not a reason to stop listening. ten failures in a row and it is dropped, because a handler
/// failing on every event will otherwise fill a 64-line log ring at event rate and destroy the
/// evidence of everything else that happened.
pub const prelude =
    \\tc002 = module('tc002')
    \\tc002.scene = _tc002_scene
    \\tc002.brightness = _tc002_brightness
    \\tc002.notify = _tc002_notify
    \\tc002.dismiss = _tc002_dismiss
    \\tc002.subscribe = def (filter, f)
    \\  var r = _tc002_subscribe(filter)
    \\  if f != nil tc002.on('mqtt:' + filter, f) end
    \\  return r
    \\end
    \\tc002.unsubscribe = def (filter)
    \\  if tc002._handlers.contains('mqtt:' + filter) tc002._handlers.remove('mqtt:' + filter) end
    \\  return _tc002_unsubscribe(filter)
    \\end
    \\tc002.publish = _tc002_publish
    \\tc002.play = _tc002_play
    \\tc002.stop_sound = _tc002_stop_sound
    \\panel = module('panel')
    \\panel.clear = _panel_clear
    \\panel.pixel = _panel_pixel
    \\panel.rect = _panel_rect
    \\panel.text = _panel_text
    \\panel.text_width = _panel_text_width
    \\panel.icon = _panel_icon
    \\panel.show = _panel_show
    \\panel.stream = _panel_stream
    \\panel.push = _panel_push
    \\tc002._handlers = {}
    \\tc002._timers = []
    \\tc002.on = def (event, f)
    \\  if !tc002._handlers.contains(event) tc002._handlers[event] = [] end
    \\  tc002._handlers[event].push([f, 0])
    \\  return size(tc002._handlers[event])
    \\end
    \\tc002._timer = def (ms, f, again)
    \\  if type(ms) == 'real' ms = int(ms) end
    \\  if type(ms) != 'int' raise 'value_error', 'a timer needs a number of milliseconds' end
    \\  if ms < 0 || (again && ms == 0) raise 'value_error', 'a timer cannot run that often' end
    \\  if type(f) != 'function' && type(f) != 'instance' raise 'value_error', 'a timer needs a function to call' end
    \\  tc002._timers.push([again ? ms : 0, f, ms])
    \\end
    \\tc002.every = def (ms, f) tc002._timer(ms, f, true) end
    \\tc002.after = def (ms, f) tc002._timer(ms, f, false) end
    \\tc002._dispatch = def (event, a, b, c)
    \\  var extra = 0
    \\  if event == 'mqtt' && type(c) == 'string' && c != ''
    \\    extra = tc002._fire('mqtt:' + c, a, b, c)
    \\  end
    \\  return extra + tc002._fire(event, a, b, c)
    \\end
    \\tc002._fire = def (event, a, b, c)
    \\  if !tc002._handlers.contains(event) return 0 end
    \\  var list = tc002._handlers[event]
    \\  var i = 0
    \\  var ran = 0
    \\  while i < size(list)
    \\    var entry = list[i]
    \\    try
    \\      entry[0](a, b, c)
    \\      entry[1] = 0
    \\      ran += 1
    \\    except .. as ex, msg
    \\      entry[1] += 1
    \\      print('handler for ' + event + ' failed: ' + str(ex) + ' ' + str(msg))
    \\      if entry[1] >= 10
    \\        print('handler for ' + event + ' failed ten times in a row and has been dropped')
    \\        list.remove(i)
    \\        continue
    \\      end
    \\    end
    \\    i += 1
    \\  end
    \\  return ran
    \\end
    \\tc002._tick = def (elapsed_ms)
    \\  var i = 0
    \\  var ran = 0
    \\  while i < size(tc002._timers)
    \\    var t = tc002._timers[i]
    \\    var due = false
    \\    try
    \\      t[2] -= elapsed_ms
    \\      due = t[2] <= 0
    \\    except ..
    \\      print('a timer was not a timer and has been dropped')
    \\      tc002._timers.remove(i)
    \\      continue
    \\    end
    \\    if due
    \\      try
    \\        t[1]()
    \\        ran += 1
    \\      except .. as ex, msg
    \\        print('timer failed: ' + str(ex) + ' ' + str(msg))
    \\      end
    \\      if t[0] > 0
    \\        t[2] += t[0]
    \\      else
    \\        tc002._timers.remove(i)
    \\        continue
    \\      end
    \\    end
    \\    i += 1
    \\  end
    \\  return ran
    \\end
    \\_tc002_dispatch = tc002._dispatch
    \\_tc002_tick = tc002._tick
    \\_tc002_timers = def () return size(tc002._timers) end
;

/// forget everything the bindings hold between calls: the document being built and the frame
/// stream's sequence. berryd never needs this, because a new vm there is a new process; a test
/// harness that starts one vm after another in the same process does, or one fixture's frames
/// are counted in the next one's sequence numbers.
pub fn reset() void {
    doc = .{};
    stream_state = .{};
    stream_seq = 0;
    last_push_ns = 0;
}

/// register every native. the caller then runs `prelude` to make the modules.
pub fn register(vm: *vm_mod.Vm) void {
    for (bindings) |b| be_regfunc(vm.handle, b.name, b.f);
}

extern fn be_getglobal(vm: *Bvm, name: [*:0]const u8) bool;
extern fn be_pushstring(vm: *Bvm, str: [*:0]const u8) void;
extern fn be_pcall(vm: *Bvm, argc: c_int) c_int;
extern fn be_call(vm: *Bvm, argc: c_int) void;
extern fn be_pop(vm: *Bvm, n: c_int) void;
extern fn be_stack_require(vm: *Bvm, count: c_int) void;
extern fn be_pushntvfunction(vm: *Bvm, f: *const fn (vm: ?*Bvm) callconv(.c) c_int) void;

test "a nul-terminated copy hands over the bytes, not the address of the pointer holding them" {
    // berry takes `[*:0]const u8`, so every string handed to it is copied and terminated first.
    // when those buffers moved off berryd's stack the copies stayed correct and `&buf` silently
    // became a pointer *to the pointer*: berry then read the address's own bytes as a short string
    // of garbage. nothing on the host noticed, because berryd's dispatch is not reachable from
    // these tests -- the device said `topic=` and three bytes of rubbish. this is that mistake
    // made impossible to write.
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("home/x", std.mem.span(zcopy(&buf, "home/x")));
    try std.testing.expectEqualStrings("", std.mem.span(zcopy(&buf, "")));
    // and it never runs off the end: the terminator has to fit
    try std.testing.expectEqualStrings("0123456789abcde", std.mem.span(zcopy(&buf, "0123456789abcdefghij")));
}

/// a nul-terminated copy of `s` in `buf`, and the pointer to hand berry. always pass the buffer,
/// never the address of a variable holding a pointer to it.
pub fn zcopy(buf: []u8, s: []const u8) [*:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return @ptrCast(buf.ptr);
}

/// one argument to a handler: berry is dynamically typed, and these are the only shapes anything
/// here needs to pass it
pub const Arg = union(enum) { none, int: i64, text: [*:0]const u8 };

/// the call `enter` is to make. static because a native function takes only the vm, and berryd
/// makes one call at a time.
var pending_name: [*:0]const u8 = "";
var pending_args: []const Arg = &.{};

/// the most arguments one call may carry. berry guarantees a native `BE_STACK_FREE_MIN` (10)
/// free slots, and `enter` asks for what it needs besides.
pub const max_args = 8;

/// looks the function up, pushes the arguments and calls it -- from inside berry, as a native.
/// all three can allocate: a name berry has not interned, a payload of several kilobytes. when
/// the heap is full berry answers an allocation by throwing, and a throw needs a protected call
/// to land in. done from zig, outside one, there is none and berry aborts the process: a script
/// that hoarded memory used to take berryd down with the next large mqtt message. here the
/// throw lands in `callGlobal`'s `be_pcall` like any other failure.
fn enter(v: ?*Bvm) callconv(.c) c_int {
    const vm = v.?;
    const args = pending_args;
    be_stack_require(vm, @intCast(args.len + 2));
    if (!be_getglobal(vm, pending_name)) be_raise(vm, "tc002_error", "no such function");
    for (args) |a| switch (a) {
        .none => be_pushnil(vm),
        .int => |n| be_pushint(vm, n),
        .text => |t| be_pushstring(vm, t),
    };
    be_call(vm, @intCast(args.len));
    be_pop(vm, @intCast(args.len)); // be_call leaves the arguments above the return value
    return be_returnvalue(vm);
}

/// call a global berry function with these arguments, under the watchdog's deadline. returns
/// null when the call returned, and otherwise what went wrong, copied into `err`.
///
/// the stack is as deep afterwards as it was before, however the call ended. what a failure
/// leaves behind depends on the failure, so nothing is counted here: the depth is read first and
/// restored last.
pub fn callGlobal(vm: *vm_mod.Vm, name: [*:0]const u8, args: []const Arg, budget_ns: u64, err: []u8) ?[]const u8 {
    std.debug.assert(args.len <= max_args);
    const base = vm.top();
    defer vm.settle(base);
    pending_name = name;
    pending_args = args;
    defer pending_args = &.{};
    // pushing a native function is a store into a slot berry already owns; it cannot fail
    be_pushntvfunction(vm.handle, enter);
    if (vm_mod.clock) |f| vm_mod.deadline_ns = f() + budget_ns;
    defer vm_mod.deadline_ns = 0;
    const st: vm_mod.Status = @fromBackingInt(@intCast(be_pcall(vm.handle, 0)));
    if (st == .ok) return null;
    return vm.failureText(st, err);
}
