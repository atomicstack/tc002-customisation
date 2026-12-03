# a timer that cannot work is refused when it is made, and one bad timer does not stop the rest.
def refused(f)
  try
    f()
    return false
  except 'value_error'
    return true
  end
end

assert(refused(/-> tc002.every('soon', /-> nil)))
assert(refused(/-> tc002.after(nil, /-> nil)))
assert(refused(/-> tc002.every(100, 'not a function')))
assert(refused(/-> tc002.every(0, /-> nil)))
assert(refused(/-> tc002.every(-5, /-> nil)))
assert(_tc002_timers() == 0)

var fired = 0
tc002.every(100, def () fired += 1 end)
# whatever a script does to the table behind the api's back, the timers after it still run
tc002._timers.insert(0, [0, nil, 'broken'])
_tc002_tick(100)
assert(fired == 1, 'the good timer ran despite the broken one ahead of it')
assert(_tc002_timers() == 1, 'and the broken one was dropped')

# a real is a fine interval
tc002.after(50.5, def () fired += 10 end)
_tc002_tick(100)
assert(fired == 12)
