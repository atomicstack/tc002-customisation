# integer arithmetic at the edges of 64 bits wraps or raises; it does not stop the script engine.
# the interpreter's c was compiled with zig's default for a safe build, which turns every signed
# overflow, oversized shift and out-of-range conversion into a trap instruction.
var big = 9223372036854775807
var small = -big - 1
assert(big + 1 == small)
assert(small - 1 == big)
assert(big * 3 == 9223372036854775805)
assert(-small == small)
var s = 70
var n = -1
var a = 1 << s
var b = 1 << n
var c = big >> s
var d = int(1e30)
var e = int(-1e30)
var k = -1
assert(small / k == small)
assert(small % k == 0)
