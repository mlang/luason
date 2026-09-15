local def = require 'luason.compiler'.def

local instrument = {}

instrument.fm_prism = def "fm_prism" {
  freq = 110,
  gate = 1,
  gain = 0.22,

  -- Default: a major-add9 voicing.
  third = 5 / 4,
  fifth = 3 / 2,
  ninth = 9 / 4,

  index = 2.2,
  feedback_color = 0.35,
  detune = 0.004,

  cutoff = 3600,
  resonance = 0.85,
  formant = 0.18,
  drive = 1.8,

  motion = 0.25,
  speed = 0.13,
  width = 0.9,

  -- 0 = rounded, 1 = brighter wavefold-like coloration.
  mode = 0,
} [[
  local tau = 2 * math.pi

  ----------------------------------------------------------------------
  -- Musical organization: four notes, three layers per note.
  --
  -- These ordinary Lua arrays become expansion inputs. Arithmetic with
  -- symbolic values and signal constructors produces Sequences.
  ----------------------------------------------------------------------

  local notes = { 1, third, fifth, ninth }
  local ratios = {}
  local detunes = {}
  local positions = {}
  local phases = {}
  local filter_offsets = {}

  for note = 1, #notes do
    for layer = 1, 3 do
      local lane = #ratios + 1

      ratios[lane] = notes[note]
      detunes[lane] = layer - 2

      -- Interleave chord tones across the stereo field.
      positions[lane] = -1 + 2 * (lane - 1) / 11
      phases[lane] = tau * ((lane - 1) * 0.38196601125 % 1)

      -- Slightly different spectral emphasis in every lane.
      filter_offsets[lane] = 0.85 + 0.03 * lane
    end
  end

  local lanes = #ratios

  ----------------------------------------------------------------------
  -- Articulation.
  --
  -- The amplitude envelope owns voice removal. The other envelopes
  -- finish independently without removing the instrument.
  ----------------------------------------------------------------------

  local amplitude = adsr {
    gate = gate,
    attack = 0.012,
    decay = 0.7,
    sustain = 0.58,
    release = 2.4,
    on_complete = "remove",
  }

  local strike = envelope { gate,
    points = {
      { 0, time = 0.003 }, { 1, time = 0.16 }, { 0.35, time = 1.3 }, 0
    }
  }

  local bloom = adsr { gate,
    attack = 0.45, decay = 1.2, sustain = 0.65, release = 1.8,
  }

  ----------------------------------------------------------------------
  -- Slow motion.
  --
  -- The stepped signal modulates timbre, not pitch, so the chord remains
  -- stable. // and % exercise the signal arithmetic implementations.
  ----------------------------------------------------------------------

  local rate = max { speed, 0.001 }
  local movement = clamp { motion, 0, 1 }

  local drift = sine { rate }
  local sway = sine { rate * 0.731, phase = 1.1 }
  local ripple = sine { rate * 2.13, phase = 2.3 }

  local stair = (((drift + 1) * 3.999) // 1) % 4
  local accent = select { ge { stair, 2 }, 1, 0.65 }

  -- exp/log implement a small, symmetric pitch excursion in log space.
  local vibrato = exp {
    log { 2 } * (movement * 0.003 * ripple)
  }

  local f =
    max { freq, 20 }
    * ratios
    * (1 + clamp { detune, 0, 0.02 } * detunes)
    * vibrato

  local modulation =
    clamp { index, 0, 8 }
    * (0.25 + 1.75 * strike + 0.35 * bloom)
    * (1 + movement * 0.18 * drift)

  local color = clamp { feedback_color, 0, 1 }

  ----------------------------------------------------------------------
  -- Eight operators per lane: 96 audio-rate oscillators.
  --
  -- This is an acyclic network, not true feedback. Cross-connected
  -- branches provide feedback-like spectral density without graph cycles.
  --
  -- phase inputs are radians; frequency inputs are Hz.
  ----------------------------------------------------------------------

  local op8 = sine { f * 7.01, phase = phases }

  local op7 = sine {
    f * 5 + f * 0.12 * strike * op8,
    phase = modulation * 0.45 * op8,
  }

  local op6 = sine { f * 3, phase = modulation * (0.8 * op7 + 0.2 * op8) }

  local op5 = sine { f * 2.003, phase = modulation * (0.7 * op6 + color * op8) }

  local op4 = sine {
    f * 4 + f * 0.08 * bloom * op6,
    phase = modulation * (0.4 * op5 + 0.3 * op7),
  }

  local op3 = sine {
    f * 1.5,
    phase = modulation * (0.65 * op4 + 0.35 * op6),
  }

  local op2 = sine {
    f * 2,
    phase = modulation * (0.75 * op3 + 0.25 * op5),
  }

  local op1 = sine {
    f + f * 0.025 * color * op3,
    phase = modulation * (op2 + 0.3 * op5 + 0.15 * op7),
  }

  -- The root carrier dominates; upper branches add a struck-metal edge.
  local body =
    op1 * 0.72
    + op3 * (0.10 + 0.10 * bloom)
    + op5 * (0.04 + 0.12 * strike)
    + op8 * (0.025 * strike)

  ----------------------------------------------------------------------
  -- Per-lane nonlinear processing.
  --
  -- Both colors are evaluated even when select chooses only one.
  ----------------------------------------------------------------------

  local amount = max { drive, 0.1 }

  local rounded = tanh { body * amount }

  -- Bounded, odd-symmetric rational coloration.
  local bright =
    body * (1 + 0.45 * abs { body })
    / sqrt { 1 + body ^ 2 }

  local shaped = select {
    eq { mode, 0 },
    rounded,
    tanh { bright * amount },
  }

  ----------------------------------------------------------------------
  -- Per-lane filters.
  --
  -- cutoff and Q are audio-rate here: coefficient calculation therefore
  -- runs per sample, rather than once per process call.
  ----------------------------------------------------------------------

  local tracking = f * 2.2

  local animated_cutoff = clamp {
    (cutoff + tracking)
      * filter_offsets
      * (0.35 + 0.9 * bloom + 1.5 * strike)
      * (1 + movement * 0.3 * sway)
      * (1 - movement + movement * accent),
    60,
    18000,
  }

  local q = clamp {
    resonance + movement * 0.15 * ripple,
    0.35,
    3,
  }

  local cleaned = biquad {
    shaped,
    type = "highpass",
    cutoff = max { 25, f * 0.18 },
    q = 0.707,
  }

  local warm = biquad {
    cleaned,
    type = "lowpass",
    cutoff = animated_cutoff,
    q = q,
  }

  local vocal = biquad {
    cleaned,
    type = "bandpass",
    cutoff = clamp {
      f * (5 + 2 * bloom + movement * sway),
      100,
      12000,
    },
    q = 1.8 + 1.2 * strike,
  }

  local voices =
    warm
    + vocal * clamp { formant, 0, 1 } * (0.3 + bloom)

  ----------------------------------------------------------------------
  -- Stereo placement.
  --
  -- pan2 does not expand inputs in the current frontend, so call it once
  -- per lane. Its two-output Sequence participates in normal arithmetic.
  ----------------------------------------------------------------------

  local stereo = { 0, 0 }
  local stereo_width = clamp { width, 0, 1 }

  for lane = 1, lanes do
    local pan = clamp {
      positions[lane] * stereo_width
        + 0.12 * movement * sway,
      -1,
      1,
    }

    stereo = stereo + pan2 {
      voices[lane],
      position = pan,
    }
  end

  -- A quiet central component makes the instrument less hollow in mono.
  local center = sum(voices) * 0.04
  stereo = stereo + pan2 { center }

  ----------------------------------------------------------------------
  -- Stereo finishing. biquad and tanh expand over both channels.
  ----------------------------------------------------------------------

  local polished = biquad {
    stereo,
    type = "notch",
    cutoff = clamp {
      1800 * (1 + 0.22 * movement * drift),
      300,
      6000,
    },
    q = 0.8,
  }

  local normalization = 1 / math.sqrt(lanes)

  local output = tanh {
    polished * normalization * 1.2
  } * amplitude * min { max { gain, 0 }, 1 }

  out { output }
]]

return instrument
