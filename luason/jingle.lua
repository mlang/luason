local P = require 'luason.pattern'

return P.seq {
  P.bind {
    amp = 0.13,
    pan = P.seq { -0.5, -0.1, 0.3, 0.5, 0.25 },
    midi_note = P.seq { 60, 64, 67, 74, 72 },
    beats = P.seq { 0.5, 0.5, 0.75, 0.25, 0.5 }
  },
  P.par {
    P.bind { amp = 0.065, pan = -0.5, midi_note = P.seq { 64 }, beats = 1.5 },
    P.bind { amp = 0.065, pan = -0.25, midi_note = P.seq { 67 }, beats = 1.5 },
    P.bind { amp = 0.065, pan = 0.25, midi_note = P.seq { 72 }, beats = 1.5 },
    P.bind { amp = 0.065, pan = 0.5, midi_note = P.seq { 74 }, beats = 1.5 }
  }
}
