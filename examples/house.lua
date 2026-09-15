local def = require "luason.compiler".def
local P = require "luason.pattern"

local kick = def "relay_kick" { amp = 0.55, gate = 1 } [[
  local pitch = envelope { points = { { 145, time = 0.040 }, 0 } }
  local body = envelope {
    points = { { 1, time = 0.035 }, { 0.55, time = 0.115 }, 0 }
  }
  local life = adsr { gate,
    attack = 0.001, decay = 0.005, sustain = 1, release = 0.10,
    on_complete = "remove"
  }
  local x = tanh { sine { 48 + pitch } * 2 } * body * life * amp
  out { x, x }
]]

local hat = def "relay_hat" {
  amp = 0.08, gate = 1, cutoff = 7600, tail = 0.028, pan = 0.25,
} [[
  local air = hpf { noise { seed = 37 }, cutoff = cutoff, q = 0.85 }
  local shape = adsr { gate,
    attack = 0.0005, decay = tail * 0.55, sustain = 0.38, release = tail,
    on_complete = "remove"
  }
  out { pan2 { air * shape * amp, position = pan } }
]]

local rim = def "relay_rim" {
  amp = 0.10, gate = 1, freq = 420, snap = 0.45, pan = -0.18,
} [[
  local wood = sine { freq } + sine { freq * 1.61 } * 0.35
  local tick = bpf { noise { seed = 91 }, cutoff = 2600, q = 1.2 }
  local click = envelope { points = { { 1, time = 0.013 }, 0 } }
  local shape = adsr { gate,
    attack = 0.0007, decay = 0.035, sustain = 0.08, release = 0.035,
    on_complete = "remove"
  }
  local x = blend { wood, tick * click, position = 1 + snap } * shape * amp
  out { pan2 { x, position = pan } }
]]

local bass = def "relay_bass" {
  freq = 55, amp = 0.20, gate = 1, cutoff = 520, drive = 2, pan = 0,
} [[
  local saw = saw { freq }
  local sub = sine { freq }
  local tone = lpf { saw * 0.65 + sub * 0.35, cutoff = cutoff, q = 1.3 }
  local shape = adsr {
    gate, attack = 0.003, decay = 0.070, sustain = 0.45,
    release = 0.055, on_complete = "remove",
  }
  out { pan2 { tanh { tone * drive } * shape * amp, position = pan } }
]]

local stab = def "relay_stab" {
  freq = 220, amp = 0.10, gate = 1, cutoff = 1600, detune = 8, pan = -0.25,
} [[
  local ratio = exp2 { detune / 1200 }
  local saws = saw { { freq / ratio, freq * ratio }, phase = { 0, 0.25 } }
  local tone = lpf { saws:sum() / #saws, cutoff = cutoff, q = 3.8 }
  local shape = adsr { gate,
    attack = 0.004, decay = 0.085, sustain = 0.12, release = 0.13,
    on_complete = "remove",
  }
  out { pan2 { tone * shape * amp, position = pan } }
]]

local pad = def "relay_pad" {
  freq = 110, amp = 0.11, gate = 1, third = 3, cutoff = 900,
  detune = 9, spread = 0.72, pan = 0,
} [[
  local ratio = exp2 { detune / 1200 }
  local third_freq = freq * exp2 { third / 12 }
  local voices = saw {
    { freq / ratio, third_freq, freq * 1.5 * ratio, freq * 2 },
    phase = { 0, 0.19, 0.41, 0.67 },
  }
  local tone = lpf { voices, cutoff = cutoff, q = 0.65 }
  local shape = adsr { gate,
    attack = 0.23, decay = 0.40, sustain = 0.68, release = 0.58,
    on_complete = "remove",
  }
  out { splay2 { tone * shape * (amp / 4), spread = spread, center = pan } }
]]

local lead = def "relay_lead" {
  freq = 440, amp = 0.085, gate = 1, pan = 0.18,
  detune = 12, vibrato = 0.004, color = 0.24,
} [[
  local pitch = freq * (1 + sine { 5.4 } * vibrato)
  local shimmer = sine { pitch * 2 * exp2 { detune / 1200 }, phase = 0.6 }
  local tone = sine { pitch } * (1 - color) + shimmer * color
  local shape = adsr { gate,
    attack = 0.018, decay = 0.12, sustain = 0.48, release = 0.20,
    on_complete = "remove"
  }
  out { pan2 { tone * shape * amp, position = pan } }
]]

local R = P.REST

local function bind(spec, controls)
  for key, value in pairs(controls or {}) do spec[key] = value end
  return P.bind(spec)
end

local function drums(instrument, step, hits, legato, controls)
  return bind({
    instrument = instrument, beats = step,
    amp = P.seq(hits), legato = legato,
  }, controls)
end

local function notes(instrument, step, pitches, amp, legato, controls)
  return bind({
    instrument = instrument, beats = step,
    midi_note = P.seq(pitches), amp = amp, legato = legato,
  }, controls)
end

-- A four-beat hat bar. Hit tuples are { amp, cutoff, tail, pan }.
-- Missing grid positions are rests; all control lanes share the same grid.
local function hat_bar(divisions, hits, legato)
  local amp, cutoff, tail, pan = {}, {}, {}, {}
  for i = 1, 4 * divisions do
    local hit = hits[i]
    amp[i] = hit and hit[1] or R
    cutoff[i] = hit and hit[2] or 7600
    tail[i] = hit and hit[3] or 0.028
    pan[i] = hit and hit[4] or 0.25
  end
  return P.bind {
    instrument = hat, beats = 1 / divisions, legato = legato,
    amp = P.seq(amp), cutoff = P.seq(cutoff),
    tail = P.seq(tail), pan = P.seq(pan),
  }
end

local sparse = hat_bar(2, {
  [4] = { .046, 6300, .024, -.20 },
  [8] = { .062, 8300, .065,  .35 },
}, .16)

-- Open offbeats with quieter, darker sixteenth-note pickups.
local shuffle = hat_bar(4, {
  [3]  = { .074, 8100, .054,  .34 },
  [6]  = { .035, 6500, .017, -.30 },
  [7]  = { .062, 7200, .039,  .19 },
  [11] = { .080, 8500, .056,  .40 },
  [12] = { .031, 6700, .015, -.33 },
  [15] = { .085, 8800, .063,  .28 },
  [16] = { .041, 7200, .018, -.24 },
}, .24)

-- 3+3+2 accents over each half-bar, with two short answering ticks.
local broken = hat_bar(4, {
  [1]  = { .061, 7400, .025, -.27 },
  [4]  = { .072, 8700, .036,  .23 },
  [7]  = { .083, 9100, .047,  .36 },
  [8]  = { .032, 6100, .015, -.42 },
  [9]  = { .057, 7200, .023, -.20 },
  [12] = { .074, 8600, .034,  .18 },
  [14] = { .031, 6400, .014, -.37 },
  [15] = { .089, 9500, .052,  .38 },
}, .23)

-- 32nd-note doubles, then four consecutive hits into the next downbeat.
local roll = hat_bar(8, {
  [5]  = { .071, 8300, .043,  .24 },
  [12] = { .036, 6600, .015, -.35 },
  [13] = { .060, 7700, .028,  .18 },
  [21] = { .078, 8800, .046,  .38 },
  [27] = { .049, 7200, .017, -.23 },
  [29] = { .042, 7400, .014, -.48 },
  [30] = { .053, 8100, .019,  .42 },
  [31] = { .069, 8800, .024, -.28 },
  [32] = { .098, 9800, .038,  .30 },
}, .42)

local kicks = drums(kick, 1, { .49, .44, .47, .44 }, .24)
local soft_kicks = drums(kick, 1, { .39, .34, .38, .34 }, .24)
local kick_pickup = drums(kick, .5, {
  .49, R, .44, R, .47, R, R, .42,
}, .42)

local backbeat = drums(rim, .5, {
  R, R, .295, R, R, R, .305, R,
}, .17)
local rim_answer = drums(rim, .25, {
  R, R, R, R, .285, R, R, .235,
  R, R, .248, R, .30, R, R, .254,
}, .30, { snap = .68, pan = .22 })

local function bass_bar(root, last, cutoff)
  return notes(bass, .25, {
    R, R, root, R, R, root, R, root + 12,
    R, R, root, R, R, root, R, last,
  }, .19, .72, { cutoff = cutoff })
end

local bass_a = bass_bar(33, 36, 520)
local bass_g = bass_bar(31, 32, 640)
local bass_f = bass_bar(29, 36, 780)
local bass_c = bass_bar(36, 32, 880)

local stab_a = notes(stab, .5, {
  R, R, 57, R, R, 60, R, 67,
}, .10, .30, { pan = -.32, detune = 6 })

local stab_b = notes(stab, .5, {
  R, 64, R, R, 60, R, 56, R,
}, .09, .32, { pan = .28, detune = 15, cutoff = 2100 })

local function chords(amp, cutoff, spread, detune)
  -- A minor, F major, C major, G major. One chord per bar.
  return notes(pad, 4, { 45, 41, 48, 43 }, amp, .94, {
    third = P.seq { 3, 4, 4, 4 },
    cutoff = cutoff, spread = spread, detune = detune,
  })
end

local lead_call = notes(lead, .5, {
  R, 69, R, 72, 76, R, 74, R,
}, .081, .62, { pan = .23, vibrato = .005 })

local lead_reply = notes(lead, .5, {
  R, R, 67, 69, R, 71, 68, R,
}, .074, .56, { pan = -.18, color = .37, detune = 19 })

local intro = P.seq {
  P.par { chords(.09, 550, .55, 6), sparse:rep(4) },
  P.par { chords(.10, 720, .67, 8), soft_kicks:rep(4),
          P.seq { sparse, shuffle, sparse, broken } },
  P.par { kicks:rep(4), P.seq { shuffle, shuffle, broken, roll },
          P.seq { bass_a, bass_g }:rep(2) },
}

local drive = P.par {
  kicks:rep(2), P.seq { shuffle, broken },
  P.seq { bass_a, bass_g }, backbeat:rep(2),
}:rep(4)

local lift = P.par {
  P.seq { kicks, kicks, kicks, kick_pickup },
  P.seq { shuffle, broken, shuffle, roll },
  P.seq { bass_a, bass_f, bass_c, bass_g },
  P.seq { backbeat, rim_answer }:rep(2),
  P.seq { stab_a, stab_b }:rep(2),
  chords(.10, 1100, .78, 10),
}:rep(2)

local breakdown = P.seq {
  P.par { chords(.13, 740, .80, 12), sparse:rep(4),
          P.seq { stab_a, stab_b }:rep(2) },
  P.par { chords(.12, 1050, .85, 13),
          P.seq { sparse, broken, sparse, roll },
          P.seq { lead_call, lead_reply }:rep(2) },
}

local rebuild = P.seq {
  P.par { soft_kicks:rep(4), chords(.11, 1250, .78, 10),
          P.seq { sparse, shuffle, broken, roll } },
  P.par { P.seq { kicks, kicks, kicks, kick_pickup },
          P.seq { shuffle, broken, broken, roll },
          P.seq { bass_a, bass_f, bass_c, bass_g },
          P.seq { backbeat, backbeat, rim_answer, rim_answer } },
}

local peak = P.par {
  P.seq { kicks, kicks, kicks, kick_pickup },
  P.seq { shuffle, broken, shuffle, roll },
  P.seq { bass_a, bass_f, bass_c, bass_g },
  P.seq { backbeat, rim_answer, backbeat, rim_answer },
  P.seq { stab_a, stab_b }:rep(2),
  P.seq { lead_call, lead_reply }:rep(2),
  chords(.10, 1500, .82, 12),
}:rep(4)

local outro = P.seq {
  P.par { soft_kicks:rep(4), P.seq { shuffle, broken, sparse, sparse },
          P.seq { bass_a, bass_g }:rep(2) },
  P.par { P.seq { sparse, sparse, sparse, hat_bar(2, {}) },
          notes(pad, 4, { 45, 41, 43, 45 }, .085, .85, {
            third = P.seq { 3, 4, 4, 3 },
            cutoff = P.seq { 740, 640, 540, 420 },
            spread = .62, detune = 6,
          }) },
}

return {
  bpm = 132,
  instruments = { kick, hat, rim, bass, stab, pad, lead },
  pattern = P.seq { intro, drive, lift, breakdown, rebuild, peak, outro }
}
