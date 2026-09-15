require 'luason'.globalized()
local synth = def "synth" { gate = 1, freq = 440, amp = 0.1 } [[
  local tone = sine { freq } * adsr { gate } * amp
  out{ pan2{ tone } }
]]
engine:register_synth(synth)
engine:send{ 0, 'add_synth', 'synth', id = 1000, append_to = 0 }
io.read()
engine:send{ 0, 'set', 1000, 'gate', 0 }
io.read()
device:stop()
