# changes

what each release of the custom runtime brought, newest first. the headline is the tag message;
the rest is what it took. every release gets a section here before it is cut: `tc002-mkrelease.sh`
refuses a version this file does not know. the github releases carry the same notes at length.

## unreleased

- **`src/sys/panic.zig` is gone.** it replaced one function of `std.debug.simple_panic` that
  zig 0.17.0 could not compile. 0.17.1 can, so every binary uses `std.debug.simple_panic`
  directly again; they come out within 16 bytes of what they were. `build.zig.zon` now names
  0.17.1 as the minimum zig (it still said 0.16.0), and the readme names v0.3.8 as the latest
  release (it still said v0.3.6).

## v0.3.8 — mqtt over tls, and a script engine that holds up (2026-12-03)

the largest part of this release is a review of the berry script engine that began with
issue #10. a stored script could stop the engine, hang it, crash the renderer through a
canvas document, or read and write the engine's memory; each of those is closed below, with a
test that failed first, and the engine was then run on a clock with scripts written to break
it. scripts that worked keep working, with three exceptions that now raise instead:
`tc002.every`/`tc002.after` given a bad interval or callback, a `panel.*` coordinate outside
-32768..32767, and `bytes._buffer()`.

- **mqtt can run over tls, checked against a ca you install.** `tls: true` used to be accepted
  and then refused at connect time. the broker connection is now tls 1.3 (or 1.2) inside
  `tc002-netd`. the server is checked against one pem ca, sent as `ca` on `PUT /mqtt` and kept
  beside the tokens, and against the address the clock connected to, which the certificate must
  carry as an ip subjectAltName; there are no public roots built in. the handshake runs on a
  worker thread, so the http api keeps answering while a slow or silent broker is tried (it
  used to stall for up to five seconds per attempt). `GET /mqtt/status` reports `transport`,
  and the web UI's mqtt card reads `connected · tls` or `connected · plaintext`.

- **an event stream is closed when its token is revoked.** an open `GET /events` stream used
  to outlive the token it was opened with. streams are rechecked whenever the set of client
  tokens changes, and one whose token was revoked, rotated or reduced in scope is closed.

- **a script's error text is escaped in the api's error body.** the message of a failing
  script went into the json unescaped, so a script could shape the response.

- **a forged sntp reply can no longer stop time sync.** a kiss-of-death reply was honoured
  before its echoed timestamp was checked, so anyone on the lan path could tell the clock to
  stop asking or to wait longer. the timestamp is checked first now.

- **`tc002-update.sh` no longer reports a good dump as missing `libzkgui.so`** about once in
  1500 runs: the check raced `grep -q` closing its pipe early (pr #9, wadimk).

- **`TEARDOWN.md`: how the case opens**, with photographs (pr #8, aquarat).

- **the runtime is built with zig 0.17.1**, pinned exactly, up from 0.17.0. it is a patch
  release and nothing in the tree had to change for it: every build step and every host suite
  passes as it stood. 0.17.1 also fixes the `std.debug.simple_panic` function that
  `src/sys/panic.zig` works around; the workaround is still in place.

- **a berry script with a timer no longer stops after about 24 minutes.** every call the runtime
  made into a script left the call's arguments on berry's stack: one slot per timer tick, four per
  button, mqtt or ntfy event. at ten ticks a second the stack grew until it had eaten the whole
  256 kb heap, and from then on every handler failed and the script did nothing, though the
  runtime kept running (issue #10, found and diagnosed by dextercasey-droid). the runtime now
  reads the stack's depth before a call and restores it afterwards, however the call ended. the
  log line for a failed handler is right now too: a full heap said `a timer failed: 100` (the 100
  was the tick's own argument) and now says `out of memory`, and a handler that did
  `raise 'nope'` was logged as `nil` and now says `nope`.

- **a script that fills its heap can no longer take the script engine down with the next event.**
  the runtime handed an event's topic and payload to berry before the protected call began, and
  berry aborts the process when an allocation fails with nothing to catch it. so a script that
  hoarded memory, followed by one large mqtt message, killed `tc002-berryd`. the hand-over now
  happens inside the protected call, and the event fails with `out of memory` in the log like
  any other handler failure.

- **a script can no longer catch the watchdog.** the timeout that stops a handler past
  `berry.handler_ms` was an ordinary berry exception, so `try while true end except .. end`
  swallowed it, and because the deadline is disarmed in order to deliver it, the rest of the
  handler then ran with no limit at all. it is now a failure no `except` sees, like running out
  of memory. the log line is unchanged.

- **`list.resize()` refuses a size a list cannot have.** the interpreter took any integer. a
  negative size became the list's length, and each `push` after that wrote outside the list's
  memory; a huge one did the same through a size calculation that wrapped on a 32-bit device.
  either was a way for a script to corrupt the script engine's memory. both now raise
  `value_error`. this is a patch to the vendored interpreter, listed in
  `runtime/vendor/berry/README.md`.

- **a script's arithmetic can no longer stop the script engine.** three separate ways it could:
  - a coordinate that did not fit sixteen bits (`panel.pixel(40000, 0)`) or **any real number**
    (`panel.pixel(52 / 2.0, 8)`) passed to `panel.pixel`, `rect`, `text` or `icon`. a real was
    read as its raw bits, not converted. reals are now truncated, and a coordinate out of range
    raises `tc002_error`. `tc002.brightness(50.0)` works too; it used to be refused.
  - integer arithmetic at the edge of 64 bits: `9223372036854775807 + 1`, `1 << 70`,
    `int(1e30)`. the interpreter's c was being compiled with a sanitizer that turns each of
    those into a trap. integers now wrap, as berry means them to.
  - `true` and `false` are accepted where the api says `filled` or `loop`; they were silently
    read as "no".

- **one bad timer no longer stops every timer.** `tc002.every('soon', f)` used to be accepted,
  and from then on every tick failed before reaching the timers behind it, ten log lines a
  second. `tc002.every` and `tc002.after` now raise `value_error` for an interval that is not a
  number or a callback that is not a function, and a timer that is broken anyway is dropped
  without taking the others with it.

- **a canvas box at the far corners of its range no longer crashes the renderer.** an element
  with `x` of -32768 and no width overflowed a sixteen-bit subtraction in `tc002d`, from a
  `PUT /canvas` as much as from a script, and a rectangle or bar 32767 pixels each way made it
  walk a thousand million pixels to draw 832. sizes are computed in 32 bits now and the loops
  visit only what is on the panel.

- **a script can no longer read or write the script engine's memory.** upstream berry gives a
  script the address of a `bytes` buffer (`_buffer()`) and lets it read and write through any
  address, which was every byte of `tc002-berryd` to anyone who could store a script: found in
  the 14 october audit and still open until now. those calls raise in the vendored copy, and the
  vm's pointer arithmetic is removed. a second way in is closed with it: a list that shrank and
  then grew back (`l.resize(0)` then `l.resize(8)`) got its old values back after the garbage
  collector had freed them.

- **the watchdog also stops a handler that spends its time inside built-in functions.** it
  counted instructions, and a call to a built-in is one instruction however long it runs, so a
  loop around `l.tostring()` or `json.dump(l)` on a long list could run for many seconds past
  `berry.handler_ms`. the deadline is now also checked each time a built-in returns. measured on
  a clock: such a loop used to run until the supervisor killed the engine at two seconds, and
  is now stopped in 0.8 s with the engine still up. a loop of cheap built-in calls costs 1.3 µs
  more per call for it.

- **`input()` returns an empty string.** there is no console; it used to return whatever was in
  the memory it had allocated for the answer.

- **berry is updated to upstream `9f6fbc9`** (11 november; was `6e6e621`, 26 august). seven
  upstream fixes, all to the compiler and the string library: five register-allocation bugs
  that made correct scripts compute wrong values (short-circuit operators, an index expression
  as a key, `:=` into a local, debug info for locals), `string.format` honouring width for `%c`
  and for long strings, and a decimal literal too large for an integer now being refused
  before it overflows.

- **`berry eval` of an object can no longer kill or hang the script engine.** the result was
  turned into text outside any protection and after the watchdog was disarmed, and for an object
  that means running its own `tostring()`. one that raised aborted `tc002-berryd`; one that
  looped hung it until the supervisor noticed. the conversion now runs as a protected call with
  the same time budget as the snippet, and a failure comes back as a failed eval with the reason.

- **the web UI's preview caption no longer counts the pixels that differ from the panel.** it was
  a debugging figure. the comparison still runs, and `shadowNote()` in the browser's devtools
  console reports it.

- **the web UI's device list shows every clock it found when the field is clicked.** it used to
  be the browser's own suggestion list, which only offers what matches the text already in the
  field, and the field nearly always holds the clock you are connected to, so the others never
  showed. it is the page's own list now: every discovered clock on a click (or arrow down),
  narrowed by address or name as you type, picked by click or by the arrow keys and enter, closed
  with escape. a click before discovery has answered opens it when the answer arrives.

- **the web UI's proxy logs a useful line per request.** each line starts with the local date and
  time to the millisecond and carries the browser's address, the status, the body sizes in and
  out, how long the request took, the user agent and, for a proxied route, the clock, whether the
  clock or the proxy itself answered, and which token went with it. an event stream is logged
  when it closes.

- **the web UI's header names the clock it is connected to,** beside its title. it is the address
  of the last connect that worked, not whatever is in the device field, and it is blank while the
  clock is not answering.

- **picking a clock from the web UI's device list connects to it.** a clock discovery found is
  connected the moment it is chosen; connect (or enter) is only needed for an address typed by
  hand, and typing one that happens to match a listed clock still waits to be told.

- **a knob click that springs back is no longer a click.** the knob's driver reports each detent as
  two halves, and a half detent started and abandoned as the knob is let go was counted as a whole
  one the other way, so about one clockwise click in five put the menu back where it was. a detent
  now counts only when both of its halves arrive in order.

- **a menu value being changed breathes instead of turning amber.** it stays white and pulses
  lightly, full as the edit starts, so it reads as easily as before; a colour's frame and the
  address page do the same. the dip is taken in what the leds show, so it is still there at a
  night level.

- **an update waits for a clock that does not answer while it reboots.** the wait for a rebooted
  clock still ended the update with exit 1 and no message the first time the clock did not answer
  at all: under `pipefail` the failed status call failed the line that read the uptime, and
  `set -e` ended the script there. v0.3.7's fix covered a clock still answering from before the
  reboot, which is all the test's stand-in clock ever did.

- **the reboot notice reads `Rebooting...` in tiny5,** the update notices' face, centred on its
  ink, instead of `rebooting...` in mini. the supervisor draws it at compile time, so the change
  costs it nothing: its binary is 6 kb smaller, where drawing at run time would have carried every
  imported face (210 kb).

## v0.3.7 — twenty pixel faces, and an update you can watch (2026-10-10)

v0.3.6 was recorded here but never published; its changes ship in this release.

- **a `font` beside `elements` on a notification is refused** (`400 invalid_font`) instead of
  dropped without a word: a document's text elements each name their own face.

- **imported text is as wide as its ink.** a line in an imported face used to count the blank
  column each glyph keeps after itself, so text whose ink was exactly the panel's width scrolled
  and centred text sat half a column left. widths now end at the last lit column, as the
  hand-drawn faces' always did; the clock's digit slots still use the full advance.

- **`build` in `/status` is the revision the binaries were built from.** it was read once when
  zig configured the build, and zig 0.17 keeps that configuration between builds, so fresh
  binaries reported a commit weeks old; it is now asked of git on every build.

- **a restart at night never shows the time bright.** the panel waits for the time at its ordinary
  brightness; when the time arrives and it is night, it fades down first and only then shows the
  time, already dim. the schedule is also consulted the moment the time is known and the moment
  the renderer comes up, instead of up to ten seconds later, and a restart that kept the time is
  revealed at the night level directly.

- **the update notice is white tiny5 over a bar the panel's width.** the word (`Updating...`,
  `Flashing...`, then `Working...` once the copy is across, since that is the frame the panel
  freezes on through the swap or the write) is in `tiny5`, white and still breathing, on rows 1–7;
  the bar takes the bottom six rows, four rows of white inside a one-pixel border of `0a0a0a`
  just above the driver's floor, and a moving bar's leading pixel lights by how far the fill has
  reached into it, so each new pixel fades in. a runtime too old for the bar gets the word alone
  in `mini`.
- **every face fades.** `clock_fade` used to touch only `block`; every other face cut hard at the
  second. the hand-drawn faces now blend their changing glyphs the way `block` does, and the
  imported faces crossfade each changing character in its slot.

- **the clock face is `block` unless you say otherwise.** a fresh clock, a settings file with no
  face in it and a face a build does not know all come up as `block` now, where they came up as
  `classic`. the face enum keeps its order: that order is the number in the settings file.

- **twenty imported pixel faces.** trip5's matrix fonts (ten faces, 6 and 8 rows), tiny5 with
  its duo and mono cuts, and seven int10h faces (phoenix bios and its doubled and 8×14 forms, ibm
  dos iso8, apricot xen-c, robotron a7100, and the extended ibm vga) can be named wherever a font
  is: canvas text and rich notifications, a plain notification's new `font`, the clock (with
  `hh:mm` where the whole time does not fit), berry's `panel.text`, and — the faces of seven rows
  or fewer — the device menus, through a new `menu_font` setting and a `menu font` item in the
  device menu itself. they are one 212 kb blob
  generated from the vendored sources; `tc002d` and `tc002-berryd` each grow by it.
  [`CANVAS.md`](CANVAS.md#imported-faces) shows every one, and the licences are in the readme.
- **text is utf-8.** notifications, canvas text and scripts take any utf-8 without control
  characters instead of printable ascii; the byte limits are unchanged. a character a face lacks
  is one `?` (or the face's replacement glyph), not one per byte. control characters in canvas
  text, which used to be drawn as `?`, are now refused. the hand-drawn `small` and `mini` gained
  a degree sign, so tiles and the demos read `21.4°C`.
- **paired binaries required** for both: the canvas and clock font bytes, the notification
  options, the settings patch, the settings block and the device status each grew.
- **flash this, do not only run it in place.** once this build has saved the settings, every
  earlier build (v0.3.6 and before) refuses the whole file -- it does not know `menu_font`, let
  alone an imported face -- and starts on its defaults (utc, the classic face, full brightness, no
  mqtt), and its next save overwrites the file with them. a clock running this build in place
  falls back to its flashed build on any reboot, including the one an update makes to clear a
  spent adbd, so flash it. measured on clock #1: the flashed v0.3.6 came up at revision 0 on
  defaults, and the flash that followed found the file intact because nothing had saved in
  between. an earlier build also drops a saved canvas that uses an imported face. this build
  itself tolerates fields it does not know and loads an unknown face as `block`, so the next
  addition will not repeat the trap.
- **the face, base and generator chosen with the knob and buttons are not saved.** they never
  were: like `PUT /scene` they change the glass, and a restart puts back the saved settings. that,
  with the saved face still `classic` on both clocks, is what read as the clock reverting after a
  restart; the face is now saved as `block` on both.
- **an update waits for a rebooting clock.** when adbd had run out of ptys the update rebooted the
  clock to clear it and then exited 1 with no message the first time it had to wait for the clock
  to come back: under `set -e`, `(( n++ ))` with n at 0 is a failure. the tests ran the script
  with macos's bash 3.2, which does not apply `set -e` there, and now run it with the bash its
  shebang finds.
- **the update notice shows how far the copy has got.** under `Updating...` and `Flashing...` sits
  a bar the clock fills itself: a bar may now `watch` the staging directory of an in-place update
  or the image a flash stages, with the `bytes` it will reach, and tc002d measures it every 100 ms
  and eases to each reading, so the bar moves smoothly with what has actually arrived. the flash
  notice now goes up before the image is copied rather than after. it shows on a clock already
  running this build; an older one is sent the word on its own. the bar stops where it is when the
  old runtime stops — about 3 s for an in-place swap, the whole 10–15 s write for a flash.
- **a progress bar can move smoothly.** a bar with `"animate":{"kind":"glide"}` eases to each
  new value from wherever it was drawn, and a document notification posted again under the name of
  the one showing updates it in place — no transition, its pulse keeping its phase. together they
  are a progress bar that a client nudges a few times a second and the panel draws as one motion.
- **ntfy messages keep their accents.** the subscriber used to fold every message to printable
  ascii, so `café` arrived as `caf?`; it now passes utf-8 through whole (a character no face has
  still draws as `?`), keeps line breaks, and cuts at the 128-byte limit between characters.
- **the clock's digits keep still.** an imported face sets each digit centred in a slot as wide as
  its widest digit, so the four proportional `light` faces no longer shift the colons a pixel as
  a `1` comes and goes. the hand-drawn faces never did: their digits are all one width.
- **text can break lines.** a `\n` is the one control character text may carry now. canvas text
  stacks its lines in the box, each aligned on its own; a plain notification stacks them when they
  fit the 16 rows and otherwise shows them in turn, two seconds each or as long as a line takes to
  scroll by; a tile's label and value read it as a space. the console's notification text is a
  two-row box.
- **a flash says so.** the panel reads "flashing..." while `tc002-update.sh --flash` writes an
  image, and "updating" only for an in-place update, which leaves flash alone.
- **popsquares cells go off instead of hanging at the driver's floor.** the led driver lights any
  non-zero frame byte at a fifth of full or more, and the generator scaled white by the cell's
  level, so a dying cell sat at that fifth and then snapped off, and `dim floor` at 0 never showed
  a cell dimmer than that. each led is now driven at a straight share of its lit level at the
  panel's brightness, as the clock's fade is, and is off once the share falls under the floor.
  `Art.render` takes the brightness for it; the console's preview runs the same renderer.
- **popsquares cells can stay dark.** a ninth parameter, `off ms` (0–10000, 500 by default), is
  the longest a spent cell stays off before it pops again, each pop rolling its own wait up to it;
  0 pops it at once, as before. it is what the processing sketch's lingering black cells look like
  with a dial on them. popsquares already used all eight generator slots, so every generator now
  has nine: the ipc settings block grows by sixteen bytes (deploy the binaries together) and the
  settings file's slot arrays grow by one. a file saved with eight loads, the ninth slot taking its
  default, and a file with more slots than the build knows loses those slots rather than being
  refused.

## v0.3.6 — a twelve-hour clock, built with zig 0.17 (2026-10-08)

- **the runtime is built with zig 0.17.0**, pinned exactly, up from 0.16.0. 0.17 removed the `**`
  operator and split enum and struct reflection into two arrays, so the scene and api tables moved
  with it; the output did not change (`panel-v2/scenes.json` is byte-identical, the console's wasm
  tests pass against a 0.17 renderer). zig 0.17.0's own `std.debug.simple_panic` does not compile,
  so `src/sys/panic.zig` carries a corrected copy. a wrong compiler now stops the build with one
  line naming both versions instead of a wall of api errors.
- **the console outlives the toolchain moving under it**: `start-panel.sh` keeps serving the wasm
  already built when a rebuild fails, `$ZIG` names a compiler when the one on `PATH` is not the
  pinned one, and `PYTHON=/usr/bin/python3` runs it while the macos local network grant is missing.
- **`tc002-ntp-patch.py` knows both stock app builds**: beside app 1.1.1 it now patches the
  app 1.0.8 `libzkgui.so` (the "unit B" `res` of FINGERPRINTS.md) — period literal, first-delay
  instruction and server slots, all three offsets confirmed by disassembly. unknown builds are
  still refused, and the refusal now lists the builds it does know.
- **the clock can count 12 hours.** a new clock parameter, `hours`, is `24h` (as before, the
  default) or `12h`: 13:05 is drawn `1:05`, no leading zero and no am/pm, on every face. on the
  device menu, over `PUT /scene` as `clock.hours`, as the `clock_hours` setting, in the console,
  the go client (`--hours`, `--clock-hours`) and as a home assistant select. the clock style's
  `has` field outgrew its byte, so the style is two bytes longer on the ipc: deploy the binaries
  together. applied `set_clock_style` events now carry `fade` and `hours`, which they omitted.
- **the night schedule's brightness is eased**, over two seconds, instead of stepped: after a
  reboot the panel used to jump from the flashed daylight level straight to the night one. the
  target is reported at once; the event carries `ramp_ms`; the knob and the api still land at once.
- **a notification name may be 255 characters**, up from 32, in the api, the go client, the mock
  and the console's preview. the name is a fixed field of the notification and applied-statement
  ipc messages, which grow with it: deploy the binaries together.

## v0.3.5 — every transition on record (2026-09-25)

- **every transition has a recording**, in RUNTIME.md's effects table: the renderer's own code
  compiled to webassembly, driven at 60 fps, saved as animated png (full colour, exact frame
  delays). each goes from the block clock face to a white canvas naming the effect in black, and
  back with the paired effect. `panel-v2/record-transitions.mjs` regenerates them; the canvas
  page's animations are apng now too, re-recorded off a clock.
- **the console preview runs transitions** as the panel does, instead of cutting; a status snapshot
  still lands at once.
- RUNTIME.md has an **art** section describing all four generators and their controls, where the
  cube alone had one.
- **`shrink`**, a new transition: zoom backwards, the old content shrinking into the centre over
  the new. zoom and shrink are a pair, so a notification that zoomed in shrinks out.
- `CHANGES.md` itself, and the release script refusing a version this file does not know.

## v0.3.4 — more transitions, and a fade that survives the night (2026-09-24)

- **the block face fade is brightness-aware.** the cross-fade blends in the led driver's terms and
  cuts to off under the driver's floor of 50, so a dimmed night clock no longer hovers and flickers
  through the middle of a fade.
- **ten more transitions from awtrix-ng**: `dim`, `blink`, `flash`, `zoom`, `ripple`, `diamond`, `blocks`,
  `wave`, `interlace` and `random` (one of the others, picked afresh each time), redone for this
  renderer in integer maths. **and easing for every effect**: `ease_in`, `ease_out` and
  `ease_in_out` beside the linear default.
- the api contract test's canvas example reports `persist`, as the device does.

## v0.3.3 — rich notifications and a transient canvas (2026-09-24)

- **a notification may be a canvas document.** `POST /notify` with `elements` draws every
  element, font, icon, sprite, bar, sparkline, tile and animation of the canvas under the
  notification lifecycle: duration or `hold`, `name`, `stack`, the queue, transitions, dismissal.
  `text` becomes the optional summary the event stream and mqtt carry; arrival animations start
  when the notification is shown, not when it was queued.
- **`PUT /canvas` takes `persist: false`.** the document is shown and never written; the supervisor
  keeps the last durable document beside it, so a sprite change or a restart never promotes a
  transient one. `GET /canvas` reports `persist`.
- **the update notice is a held notification named `updating`.** it used to be the canvas document,
  and outlived every update it announced: the canvas button showed "Updating..." for ever. it now
  leaves with the runtime that showed it, and the updaters touch neither the canvas nor the scene.
- the go client gains `notify [text] --data` and `canvas put --persist=false`; the console's canvas
  builder gains "send as notification"; the mock accepts every notification field; the event
  stream's `notify` statement gains `rich`.
- ipc: kind 86 `notify_rich`; the applied statement and the canvas view each gained one trailing
  byte. deploy the binaries together.

## v0.3.2 — the block face fades, and the clock reboots on request (2026-09-23)

- **the block face fades.** with the clock's `fade` parameter on, each digit about to change
  cross-fades into the next over the last 400 ms of the second and lands exactly as the second
  turns. on the device menu, over `PUT /scene`, and as the `clock_fade` setting; off by default.
- **`POST /reboot`** reaches the menu's own reboot path from outside, behind a scope of its own,
  `reboot`, which the admin token holds and the control token does not. the updater uses it to
  clear an adbd that has run out of ptys instead of printing the old build as if it had finished.
- **notifications queue.** `stack` queues behind the active one (eight slots), `hold` keeps one up
  until dismissed, and `POST /notify/dismiss` removes one by name or the current one.
- **rolling rainbow terrain**, a fourth art generator, with speed, height and colour-drift controls.
- the clock winks its separators once on every time sync.
- **one "Updating..." for both kinds of update.** `tc002-update.sh --in-place | --flash` replaces
  `tc002-up.sh`; the in-place push is staged beside the running runtime; the flash's res dump makes
  the mtd node it reads.
- discovery asks mDNSResponder instead of competing with it on udp/5353; `tc002-devices.py` lists
  the stock firmware's broadcasts too, so `tc002-adopt.py` retires.
- the api contract covers the new routes, options and scope, and is checked against the source.
- nothing is pinned to apple's python any more, except the two scripts that touch the lan before
  anyone has granted access.
- the go client `api-client-v2/` is the documented way to drive the api; `tc002ctl.py` is deprecated.

## v0.3.1 — a rebooted clock keeps its settings (2026-09-20)

- **the settings file parser skips unknown fields.** a flashed image older than a setting rejected
  the whole file on every power cycle and came up on the classic face, in utc, with no ntp server.
  flashing is the only way the fix takes; after that a newer build's file loads on an older one.
- popsquares in bigger squares: `cell` 1x1, 2x2 or 4x4. declaring an eighth parameter found the
  art scene menu overflowing its value array, which is fixed.
- two clocks, one console: `tokens-<host>` beside `tokens`, and the proxy picks the file for the
  clock a request names.
- a turn of sixteen detents is sixteen detents through the input route, the mapper and the arbiter.
- the readme lists every tool in the repository.

## v0.3.0 — the clock answers to a name (2026-09-20)

- **discovery (mdns).** `tc002-<mac>.local` and `_tc002._tcp`, from a responder of the runtime's
  own: probing and conflict recovery with a `-2` suffix, unicast answers to one-shot resolvers,
  goodbyes on rename or exit, the socket following the address. `mdns` is a setting, on by default.
- **two clocks.** `tc002-devices.py` enumerates them by name and refuses to guess; every adb call
  names its device; the /24 sweep is behind `--sweep`; lock records name the clock.
- **from the box to the runtime.** `tc002-onboard.sh` is the whole path in one command, and this
  release ships a tarball for machines with no compiler. a freshly flashed clock gets a timezone and
  an ntp server, saved. the way back (a packed `UPDATE.img` from the raw `mtd3` dump) works as written.
- the flasher brings its own `dd`, removes the image it staged on `/data`, and the image carries a
  symlink per busybox applet.
- boot, network, usb: a router rebooting is not a failed boot; the usb host-mode excursion at boot
  is the kernel's, and the replug after every reboot cannot be engineered away without flashing `mtd1`.
- opt-in writable home assistant controls behind `discovery_controls`; an offline api explorer with
  the openapi and json-schema contracts; four documentation audits; length constants as named terms.

## v0.2.0 — the runtime boots from flash (2026-09-15)

- **the persistent install.** binaries in `/res/bin`, the bootstrap in `/res/lib`, the stock
  `libzkgui.so` kept for the fallback: a cold boot reaches a drawing panel in 7.5 s and a synced
  clock at 17 s. the runtime loads the wifi driver, exports the latch gpio and brings the network up
  itself, none of which the stock boot does.
- **the recovery net.** a boot-fail counter handing the panel back to the stock app after three bad
  boots, a no-network hand-back, and yielding to a pending vendor upgrade so the reset button still
  reflashes.
- `tc002-flash.sh` backs up `mtd3`, refuses to continue unless the backup unpacks, prefers usb, and
  puts a pulsing "Updating..." on the panel. the freeze is ten to fifteen seconds.
- adb over the usb cable works, against the vendor's documentation; the supervisor sets the otg role,
  and the cable needs a replug after every reboot.
- `FINGERPRINTS.md`, so you can tell whether your unit is the one these notes describe.
- named client tokens with per-client scopes and rotation; a canvas builder and a script editor in
  the console; berry scripts stored and run by name; sound over mqtt; a stable device identity for
  home assistant; the battery drawn at panel size; `KERNEL.md`; a busybox built from source.
- measurements that overturned assumptions: the renderer's jitter is a 5 ms spi write, and
  `SCHED_FIFO` does not help; the panel freeze during a flash is twenty seconds, not three minutes.

## v0.1.0 — the custom runtime, scripting, the event stream and sound (2026-09-13)

- **`runtime/`, a zig replacement for the stock application.** six arm binaries and a bootstrap
  `.so` that take over the panel, the buttons and the knob; scenes (six clock faces, popsquares,
  plasma, cube, a canvas of text, shapes, icons and sprites, notifications, raw frames, fifteen
  transitions); an on-panel settings menu; a bearer-authenticated `/api/v1` with every route
  documented; mqtt 3.1.1 with home assistant discovery; an ntfy subscriber over tls.
- **scripting.** berry scripts on the device, reacting to buttons, mqtt, ntfy and timers, drawing on
  the panel or owning the pixels at 60 fps.
- **an event stream.** `GET /api/v1/events` publishes every statement the device applies, so a
  console mirrors the device by replaying statements rather than polling.
- **sound.** short wavs stored on flash and played through the speaker.
- **`panel-v2/`**, a web console whose preview is the runtime's own scene code compiled to
  webassembly, following the event stream.
- the reverse-engineered control of the stock firmware that the repo started as: docs and tools for
  the undocumented http api, mqtt and adb, device adoption, a web control panel.
- not there yet at this release: no tls, no persistent install (a power cycle returned the stock app).
