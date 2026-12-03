# a list cannot be resized to a size it cannot have. upstream's list.resize() takes any integer:
# a negative one became the list's count, and every push after that wrote below the list's
# storage; a huge one wrapped the byte count to zero on a 32-bit device and left the count
# standing over no storage at all.
def refused(f)
  try
    f()
    return false
  except 'value_error'
    return true
  end
end

var l = [1, 2, 3]
assert(refused(/-> l.resize(-1)))
assert(refused(/-> l.resize(-5)))
assert(refused(/-> l.resize(0x10000000)))
assert(refused(/-> l.resize(0x7fffffff)))
assert(l.size() == 3)
assert(l == [1, 2, 3])

# and the sizes a list can have still work
l.resize(5)
assert(l == [1, 2, 3, nil, nil])
l.resize(1)
assert(l == [1])
l.resize(0)
assert(l.size() == 0)
l.push(7)
assert(l == [7])

# growing a list back into room it already had gives nils, not what used to be there. upstream
# cleared the new slots only when it had to allocate more room, so shrinking and then growing
# inside the same capacity brought the old values back -- after the collector had freed what
# they pointed at.
import gc
var held = []
for i : 0 .. 40 held.push([i, 'a value that has to live on the heap ' + str(i)]) end
held.resize(0)
gc.collect()
var junk = []
for i : 0 .. 300 junk.push('something else to take the freed memory ' + str(i)) end
held.resize(8)
assert(held == [nil, nil, nil, nil, nil, nil, nil, nil], 'a regrown list is empty slots')

held = []
for i : 0 .. 40 held.push([i]) end
while held.size() > 0 held.pop() end
gc.collect()
held.resize(8)
for v : held assert(v == nil, 'and the same after popping it empty') end
