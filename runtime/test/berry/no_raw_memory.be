# a script has no way to an address. upstream's bytes class hands out the address of its buffer
# (`_buffer()`), the vm does arithmetic on one and reads and writes through it (`p + n`, `p[i]`,
# `p[i] = v`), and `bytes(address, size)` maps any memory as a buffer. together that is every
# byte of the process, readable and writable from a stored script.
def refused(f)
  try
    f()
    return false
  except ..
    return true
  end
end

var b = bytes('00112233')
assert(refused(/-> b._buffer()))
assert(refused(/-> b._change_buffer(0)))
assert(refused(/-> b._change_buffer(b)))

# and bytes still works as a buffer of bytes
assert(b.size() == 4)
assert(b[1] == 0x11)
b[1] = 0x7f
assert(b.tohex() == '007F2233')
assert(bytes(-8).size() == 8)

# there is no console to read from, and asking is an empty answer rather than whatever was in
# the memory the answer would have been written to
assert(input() == '')
