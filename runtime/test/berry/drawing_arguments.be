# what a script hands a drawing call is refused or used, never trusted. a coordinate that did not
# fit sixteen bits used to stop the whole script engine, and so did any real number: a real was
# read as an integer without being converted, so 10.0 arrived as its bit pattern.
def refused(f)
  try
    f()
    return false
  except 'tc002_error'
    return true
  end
end

panel.clear()
assert(refused(/-> panel.pixel(1 << 40, 2)))
assert(refused(/-> panel.pixel(40000, 0)))
assert(refused(/-> panel.pixel(0, -40000)))
assert(refused(/-> panel.rect(0, 0, 70000, 1)))
assert(refused(/-> panel.text(1 << 33, 0, 'hi')))
assert(refused(/-> panel.icon(0, 1 << 33, 'clock')))
assert(refused(/-> panel.pixel(1e30, 0)))

# a real is a number: arithmetic on coordinates produces them all the time
assert(panel.pixel(10.0, 2.9) == 1)
assert(panel.pixel(52 / 2.0, 16 * 0.5) == 2)
tc002.brightness(50.0)

# the far corners of what a document can hold are drawn, or clipped, without incident
panel.clear()
panel.rect(-32768, -32768, 0, 0, 0xffffff, 1)
panel.rect(-32768, 0, 32767, 32767, 0xffffff, 1)
panel.rect(32767, 32767, 32767, 32767, 0xffffff)
panel.push()
