# Luason

Luason is an audio synthesis system.
Define instruments with a Lua-embedded synthesis language and
arrange notes, rhythms, and control changes with event patterns.
GCC JIT compiles the instrument graphs to native
DSP code. Play through an audio device or render the same score to a sound file.

Luason includes a terminal REPL for live coding, with a scheduler for running
routines in seconds or synchronizing patterns in beats.

- [Building and running](#building)
- [House track tutorial](#a-complete-synthesis-definition-instruments-score-and-render)
- [Realtime synthesis and control](#realtime-synthesis-and-control)
- [Patterns and event patterns](#patterns-and-event-patterns)
- [Defining a primitive](#defining-a-primitive)
- [Reference](#reference)

## Building

The build needs Make, Lua 5.4+, libgccjit, libsndfile, and
wide-character ncurses (`ncursesw`). On Debian 13, the corresponding packages
are `make`, `gcc`, `libc6-dev`, `lua5.4`, `liblua5.4-dev`, `libgccjit-14-dev`,
`libsndfile1-dev`, and `libncurses-dev`.

```bash
make
```

Run the commands and scripts below from that directory.

Try the bundled score and play the resulting `house.wav` in an audio player.

Offline rendering works without an audio device.

```bash
lua examples/house-offline.lua
```

To start the interactive terminal session, run `lua luason/lute.lua`.

## Similarities with SuperCollider

SuperCollider inspired Luason's synth nodes, audio buses, event patterns, and
tempo clock. In Luason, the host language and the synthesis language both use
Lua syntax. The compiler specializes each instrument graph for its DSP engine,
and a primitive can define both its graph-building behavior and its
code-generation hooks in Lua.


## A complete synthesis definition: instruments, score, and render

This tutorial builds a house track. The source defines both the
**instruments**—the signal graphs that turn controls into sound—and the
**score**—the pitches, rhythms, control changes, and arrangement that give
those instruments something to play. There are no samples to supply.
Even the kick, hats, and rimshot are synthesized.

The Lua blocks below form **one complete file**. Copy them in order into
`house.lua` to work through the tutorial. The final block renders the piece to
`house.wav`. The repository also ships the [score and instruments](examples/house.lua)
and a [standalone rendering script](examples/house-offline.lua).

We’ll use the compiler to define instruments, the pattern library to write the score, `Freewheel` to turn the score into timestamped events, and the DSP engine to render those events.

```lua
local def = require "luason.compiler".def
local P = require "luason.pattern"
local Freewheel = require "luason.freewheel"
local dsp = require "luason.dsp"
```

### Two ways to describe time

There are two distinct kinds of Lua code in this file. Inside a `def` body,
`sine { freq } * amp` **builds a signal graph**: an oscillator feeds a
multiplication. When an instrument is registered for rendering, the compiler
uses GCC JIT to compile its processing functions to **native machine code**.
Notes played on that instrument share the compiled code, but each note has its own controls and state: oscillator phases, filter history, envelope position, and so on.

Outside the synth bodies, ordinary Lua and patterns describe **musical time**.
A filter cutoff is in hertz, an envelope release is in seconds, and a pattern step is in beats. Keeping those units separate lets us change the tempo without also changing the sound of a drum.

### A synthetic kick

An instrument definition has three parts: a name, a table of control defaults,
and a body. Controls appear by name inside the body. Here `amp` sets the level,
and `gate` lets the score release the note.

The kick’s pitch starts at `48 + 145` Hz and falls to 48 Hz over 40 ms.
`envelope` describes that movement as a sequence of points:
each nonfinal point gives a level and the time to reach the next one;
the last entry gives the destination level.
The same primitive shapes the body of the drum, independently of its pitch.

```lua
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
```

Read the last two lines in signal order. `sine` generates the pitched body;
driving it through `tanh` rounds the waveform and adds harmonics.
Multiplying by `body`, `life`, and `amp` shapes the result.
`out` mixes its arguments into consecutive audio buses,
starting at bus 1 by default. In this stereo render, `out { x, x }` puts the
same signal on the left and right.

Why have `life` as well as `body`? `body` describes the **sound** of the hit. The gated `adsr` handles its **lifetime**: when the score lowers `gate`, the ADSR enters its release stage, and `on_complete = "remove"` retires the synth instance when that stage ends. The remaining instruments use the same convention, so the score can release any voice in the same way.

### Hihats and rimshots

The hat starts with `noise`. A high-pass filter, `hpf`, removes the low end;
`cutoff` sets its frequency and `q` controls resonance.
One control, `tail`, sets both the decay and release times.

`pan2` takes a mono signal and returns a stereo pair. A position of `-1` is
left, `0` is center, and `1` is right. Passing the pair to `out` writes both
channels.

```lua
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
```

The rim combines a pitched component with a much shorter noise transient.
Two sines give the hit its wooden tone. `bpf` selects a band of noise around
2600 Hz, and a 13 ms envelope turns that band into a click.
`snap` is a balance control:
increasing it favors the transient over the pitched body.

```lua
local rim = def "relay_rim" {
  amp = 0.10, gate = 1, freq = 420, snap = 0.45, pan = -0.18,
} [[
  local wood = sine { freq } + sine { freq * 1.61 } * 0.35
  local tick = bpf { noise { seed = 91 }, cutoff = 2600, q = 1.2 }
  local click = envelope { points = { { 1, time = 0.013 }, 0 } }
  local shape = adsr { gate,
    attack = 0.0007, decay = 0.035, sustain = 0.08, release = 0.035,
    on_complete = "remove",
  }
  local x = blend { wood, tick * click, position = 1 + snap } * shape * amp
  out { pan2 { x, position = pan } }
]]
```

### Bass: keep the signal path visible

The bass uses a saw and a sine at the same frequency. The saw supplies upper harmonics; the sine reinforces the fundamental. `lpf` filters the blend before `drive` pushes it into `tanh`. The amplitude envelope comes **after** the saturation, so turning down `amp` lowers the note without changing how hard the filter output is driven.

```lua
local bass = def "relay_bass" {
  freq = 55, amp = 0.20, gate = 1, cutoff = 520, drive = 2, pan = 0,
} [[
  local bright = saw { freq }
  local sub = sine { freq }
  local tone = lpf { bright * 0.65 + sub * 0.35, cutoff = cutoff, q = 1.3 }
  local shape = adsr { gate,
    attack = 0.003, decay = 0.070, sustain = 0.45, release = 0.055,
    on_complete = "remove",
  }
  out { pan2 { tanh { tone * drive } * shape * amp, position = pan } }
]]
```

This is enough structure for a new instrument of your own: choose controls the score should be able to vary, build a source, transform it, shape its lifetime, and route it to `out`. Naming the intermediate signals usually explains the patch better than a comment on every primitive.

### Stab and pad: use multichannel expansion to express the routing

The stab needs two saw oscillators, detuned in opposite directions.
Rather than writing two oscillator calls, pass `saw` a sequence of frequencies.
`exp2 { detune / 1200 }` converts cents to a frequency ratio;
dividing and multiplying by that ratio places the two voices on either side
of the nominal pitch.

```lua
local stab = def "relay_stab" {
  freq = 220, amp = 0.10, gate = 1, cutoff = 1600, detune = 8, pan = -0.25,
} [[
  local ratio = exp2 { detune / 1200 }
  local saws = saw { { freq / ratio, freq * ratio }, phase = { 0, 0.25 } }
  local tone = lpf { saws:sum() / #saws, cutoff = cutoff, q = 3.8 }
  local shape = adsr { gate,
    attack = 0.004, decay = 0.085, sustain = 0.12, release = 0.13,
    on_complete = "remove"
  }
  out { pan2 { tone * shape * amp, position = pan } }
]]
```

This is **multichannel expansion**.
The first frequency is paired with the first phase, and
the second frequency with the second phase. The result is two independent
oscillators, not four combinations. A scalar argument is shared across voices;
when sequences differ in length, the shorter one wraps to match the longest.
Expansion builds the corresponding graph nodes before compilation.

A sequence of signals does **not** have to become a sequence of output channels.
Here `saws:sum() / #saws` averages the voices to mono.
The stab therefore has one filter and one pan position.

The pad makes the opposite routing choice. It keeps four voices separate
through filtering, applies a shared envelope, then spreads the voices across
stereo. `third` is expressed in semitones: setting it to `3` gives a minor third
and `4` gives a major third. The score can change chord quality without needing
another synth definition.

```lua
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
    on_complete = "remove"
  }
  out { splay2 { tone * shape * (amp / 4), spread = spread, center = pan } }
]]
```

Notice that `lpf { voices, ... }` gives each voice its **own filter state**,
even though all four use the same cutoff. Multiplying `tone * shape` applies the
same envelope to each filtered voice. Finally, `splay2` assigns the voices
positions around `center` and sums the panned signals to stereo. The distinction
between “mix, then filter” and “filter each voice, then mix” is visible directly
in the two definitions.

### Lead: use a signal wherever a changing value is needed

The lead uses a slow sine to modulate pitch.
`freq * (1 + sine { 5.4 } * vibrato)` varies the frequency by a proportion of
the note’s pitch, rather than by a fixed number of hertz. A second oscillator
sits near the octave, and `color` blends it with the fundamental. No separate
modulation system is needed: the output of one primitive is an input to another.

```lua
local lead = def "relay_lead" {
  freq = 440, amp = 0.085, gate = 1, pan = 0.18,
  detune = 12, vibrato = 0.004, color = 0.24
} [[
  local pitch = freq * (1 + sine { 5.4 } * vibrato)
  local shimmer = sine { pitch * 2 * exp2 { detune / 1200 }, phase = 0.6 }
  local tone = blend { sine { pitch }, shimmer, position = 1 + color }
  local shape = adsr { gate,
    attack = 0.018, decay = 0.12, sustain = 0.48, release = 0.20,
    on_complete = "remove"
  }
  out { pan2 { tone * shape * amp, position = pan } }
]]
```

### Write the score as event patterns

We now leave the synth-definition language. The following functions are ordinary
Lua: they build patterns rather than signal graphs.

`P.bind` describes a stream of events by binding names to values. A scalar such
as `beats = 0.5` stays the same from step to step. A pattern such as
`midi_note = P.seq { 57, 60, 64 }` supplies successive values. This is different
from multichannel expansion: a sequence passed to `saw` creates voices
**together**; a `P.seq` in the score places values **in time**.

The song uses two small helpers. Drums vary in amplitude on a rhythmic grid,
while pitched parts primarily vary in MIDI note. Both can supply additional
instrument controls.

```lua
local R = P.REST

local function bind(spec, controls)
  for key, value in pairs(controls or {}) do spec[key] = value end
  return P.bind(spec)
end

local function drums(instrument, step, hits, legato, controls)
  return bind({
    instrument = instrument,
    beats = step,
    amp = P.seq(hits),
    legato = legato,
  }, controls)
end

local function notes(instrument, step, pitches, amp, legato, controls)
  return bind({
    instrument = instrument,
    beats = step,
    midi_note = P.seq(pitches),
    amp = amp,
    legato = legato,
  }, controls)
end
```

`instrument` selects the graph, `midi_note` supplies the pitch for its `freq` control, and `beats` determines the distance to the next step. `legato` determines the gate duration relative to that step. For example, `beats = 0.5` and `legato = 0.3` release the gate after 0.15 beats; the instrument’s ADSR release then runs in seconds. `P.REST` leaves a step silent without shortening the phrase.

### Give the hats more than an accent pattern

A louder hat is not quite the same thing as a more open hat. To vary both,
we’ll write each hit as `{ amp, cutoff, tail, pan }` and turn those tuples into
four synchronized control lanes. `divisions` is the number of grid positions per
beat, so `4 * divisions` positions always make one four-beat bar.
A missing position becomes a rest in the amplitude lane.

```lua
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
```

With the conversion handled, the rhythm is readable as a sparse grid.
In `sparse`, the second hit is brighter, longer, and farther right than the
first. `shuffle` adds quieter sixteenth-note pickups; `broken` changes the
accent grouping; `roll` moves to a thirty-second-note grid for the fill.
All four phrases still occupy one bar, so any one can replace another in the
arrangement.

```lua
local sparse = hat_bar(2, {
  [4] = { .046, 6300, .024, -.20 },
  [8] = { .062, 8300, .065,  .35 },
}, .16)

local shuffle = hat_bar(4, {
  [3]  = { .074, 8100, .054,  .34 },
  [6]  = { .035, 6500, .017, -.30 },
  [7]  = { .062, 7200, .039,  .19 },
  [11] = { .080, 8500, .056,  .40 },
  [12] = { .031, 6700, .015, -.33 },
  [15] = { .085, 8800, .063,  .28 },
  [16] = { .041, 7200, .018, -.24 },
}, .24)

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
```

### Set the groove against the kick

The main kick plays once per beat with small level changes.
The pickup uses half-beat steps so its last kick can land between beats.
On the rim, positions 3 and 7 of the half-beat grid are beats two and four.
The alternate rim phrase adds answering hits and changes `snap` and `pan`,
using the same instrument with a different emphasis.

```lua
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
```

The bass leaves room on each downbeat. Read the sixteen positions in groups of
four: the first note enters halfway through beat one, and the octave at the end
of beat two gives the phrase a lift. `root`, `last`, and `cutoff` vary between
bars; the rhythmic identity stays intact.

```lua
local function bass_bar(root, last, cutoff)
  return notes(bass, .25, {
    R, R, root, R,  R, root, R, root + 12,
    R, R, root, R,  R, root, R, last,
  }, .19, .72, { cutoff = cutoff })
end

local bass_a = bass_bar(33, 36, 520)
local bass_g = bass_bar(31, 32, 640)
local bass_f = bass_bar(29, 36, 780)
local bass_c = bass_bar(36, 32, 880)
```

### Add harmony and a melodic answer

The stabs and lead each have two one-bar phrases. Their differences are not
limited to pitch: `stab_b` opens the filter and moves to the other side of the
stereo field, and `lead_reply` brings up the octave component with `color`.

The pad works on a slower scale. Each step of `chords` lasts four beats.
The root sequence and the `third` sequence advance together,
giving A minor, F major, C major, and G major. Each event starts
**one pad instance**; its four-voice chord is produced inside the instrument.

```lua
local stab_a = notes(stab, .5, {
  R, R, 57, R, R, 60, R, 67,
}, .10, .30, { pan = -.32, detune = 6 })

local stab_b = notes(stab, .5, {
  R, 64, R, R, 60, R, 56, R,
}, .09, .32, { pan = .28, detune = 15, cutoff = 2100 })

local function chords(amp, cutoff, spread, detune)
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
```

### Arrange phrases into sections

Three operations carry the arrangement: `P.seq` plays its contents in succession, `P.par` starts its parts together, and `:rep(n)` repeats a pattern. They work on whole phrases just as well as individual bars.

The intro has three four-bar passages. In the first, `chords` already lasts four bars, so `sparse:rep(4)` matches it. In the second, the hats change pattern each bar and a softer kick enters. The third exchanges the pad for bass. `drive` then establishes a two-bar groove and repeats it four times.

```lua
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
```

The lift brings the pitched layers together. Each line of its `P.par` is a four-bar part, so the pickup and hat roll coincide at the end of the phrase. The breakdown removes kick and bass, leaving space for the lead to enter. The rebuild restores the rhythm in two stages rather than introducing every part at once.

```lua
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
```

At the peak, all seven instruments play. The outro reverses the build:
first the lead, stabs, and rim drop out; then the kick and bass leave.
In the last four bars, `cutoff` becomes a pattern of its own, darkening each successive chord. `hat_bar(2, {})` is a full bar of rests, so the final chord has no hat over it.

```lua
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

local song = {
  bpm = 132,
  instruments = { kick, hat, rim, bass, stab, pad, lead },
  pattern = P.seq { intro, drive, lift, breakdown, rebuild, peak, outro },
}
```

### Turn the score into audio

At this point `song` is the complete musical definition. Rendering takes two
steps. First, `Freewheel` runs the pattern at the chosen tempo without waiting
for wall-clock time. `finish()` advances the scheduler to the end of the
arrangement. `player.events` then contains the timestamped DSP messages,
beginning with the creation of default group 1 and followed by note starts and
gate changes.

Second, `dsp.render` creates an engine, compiles the instruments for it, and
applies those messages as it renders. A message can fall inside an audio block:
the renderer processes up to the event, applies it, then processes the rest of
the block.

```lua
local player = Freewheel.new { bpm = song.bpm }
player:play(song.pattern)
assert(player:finish(), "score generation exceeded its scheduler-step budget")

dsp.render {
  synths = song.instruments,
  events = player.events,
  sample_rate = 48000,
  output_channels = 2,
  tail = 2.0,
  output_file = "house.wav",
}
```

Run `lua house.lua` to write a stereo, 48 kHz floating-point WAV.
`tail = 2.0` allows two seconds after the last event for the remaining releases to decay. To inspect the result in Lua instead, omit `output_file` and capture the return value of `dsp.render`: the resulting audio buffer supports sample access, and `print(buffer)` reports per-channel levels and a short sample preview.

For a first variation, render just `P.par { kicks, bass_a, shuffle }` in place of `song.pattern`. All three parts last one bar, which makes it easy to hear the effect of changing one thing at a time: move a bass note, lengthen one hat, or move the bass saturation before the filter. Those are edits to three different layers—score, event controls, and synthesis—and none requires rewriting the other two.


## Realtime synthesis and control

### Manually starting instruments

Start a standard Lua prompt with a playback device and the default instrument
already loaded.

```bash
lua -l luason.globalized
```

Enter these commands one at a time to hear a note, lower its pitch, and remove
it.

```lua
voice = engine:synth { name = "default", controls = { amp = 0.08 } }
voice:set("freq", 220)
voice:free()
```

`engine:synth` schedules the synth to start immediately at the end of the
default group. Supply initial values in `controls`.
To hear the default instrument's release envelope, call `voice:set("gate", 0)`
in place of `voice:free()`.

Scripts can use `local session = require("luason").start()` and access
`session.engine`, `session.device`, and `session.clock` directly. Call
`session.device:stop()` when finished. Pass `audio = { sample_rate = 48000 }`
to `start` to configure the device, or `clock = { bpm = 90 }` to set the
initial tempo. The standard Lua prompt can send messages to the audio engine
directly. Run the terminal REPL for scheduled Lua routines and automatic
dispatch of engine notifications.

### The terminal REPL

```bash
lua luason/lute.lua
```

Type in the editing pane. Return inserts a newline, and Meta-Return submits
the whole buffer. Expressions display their results and `print` writes to the
output pane. Successful submissions clear the editor and enter the session's
history. Failed submissions leave the source in the editor for correction.
Top-level assignments persist between submissions.

| Key | Action |
| --- | --- |
| Meta-Return | Submit the editing buffer |
| Meta-1 through Meta-9 | Recall a successful submission, most recent first |
| Page Up / Page Down | Scroll output |
| Ctrl-C or `:quit` submitted from the editor | Exit |

Meta is usually the Alt or Option modifier, depending on the terminal.
The status bar shows DSP CPU usage and the number of groups and active synths.
The session provides `engine`, `device`, `clock`, `session`, `def`, `dsp`,
`event`, `P`, `ui`, and `luason`.

### The scheduler and tempo clock

Run these examples in the terminal REPL. Submit the snippet for starting a
task first, then submit its cancellation separately.

The underlying scheduler calls a coroutine with its logical deadline in
seconds. Yield a delay to run again, or return to finish.

```lua
seconds_task = session.scheduler.add(function(now)
  while true do
    print("Scheduled second", now)
    now = coroutine.yield(1.5)
  end
end)
```

```lua
session.scheduler.cancel(seconds_task)
```

`clock:add` also passes the logical deadline in seconds. Its coroutine yields
a delay in **beats**. At 120 BPM, yielding `1` waits half a second. Pending
beat deadlines follow tempo changes.

```lua
beat_task = clock:add(function(now)
  while true do
    print("Beat", clock:beat_at(now))
    now = coroutine.yield(1)
  end
end, 4)
```

The second argument, `4`, starts the routine at the next multiple of four
beats. Use `{ quant = 4, phase = 1 }` for beat 1 of that grid, or omit the
argument to start as soon as the clock runs. Quantization starts strictly
after the current beat when the clock is already on a grid boundary.

```lua
clock:set_tempo(90)
```

```lua
clock:cancel(beat_task)
```

`clock:get_bpm()` returns the applied tempo. `clock:beat_at(seconds)` and
`clock:seconds_at(beat)` translate between absolute coordinates once the clock
has started. `clock:beats_to_seconds(beats)` converts a duration using the
currently applied tempo.

## Patterns and event patterns

### Inspect a stream with `:iter()`

`require "luason.pattern"` provides reusable pattern definitions. Each call to
`:iter()` creates a fresh iterator. Call it directly or use it in a Lua `for`
loop. A result of `nil` marks the end of the stream.

```lua
local P = require "luason.pattern"
local phrase = P.seq { 60, P.seq { 64, 67 } }

for note in (phrase + 12):iter() do
  print(note) -- 72, 76, 79 on separate lines
end
```

| Operation | Behavior |
| --- | --- |
| `P.seq { ... }`, `P.cycle { ... }` | Traverse a sequence, flattening nested patterns. `cycle` repeats it while it produces values. |
| `p:rep(n)`, `p:loop()` | Start a fresh iterator on each repetition. `rep` runs at most `n` passes. `loop` repeats a productive pattern indefinitely. |
| `p:take(n)`, `p:drop(n)` | Keep or skip the first `n` values, respectively. |
| `p:map(fn)`, `p:filter(fn)` | Transform or select values. |
| `p:scan(initial, fn)` | Emit each updated accumulator from `fn(accumulator, value)`. |
| `P.zipWith(fn, ...)` | Combine corresponding values from pattern operands. Scalars repeat and the shortest pattern determines the length. Arithmetic operators use this behavior too. |
| `P.new(factory)` | Build a pattern from a function that takes an optional context and returns a fresh, zero-argument iterator. |

### Bind values to event fields

`P.bind` advances each patterned field once per event and ends when the first
source runs out. Constant fields repeat. A bind made entirely of constants
continues until it is bounded or cancelled.

Use a table key to fill several fields from a single row. `P.REST` marks an
event silent while preserving its timing. `P.rest(value)` also supplies a value
for that field, as with the half-beat rest below.

```lua
local P = require "luason.pattern"
local melody = P.bind {
  amp = 0.09,
  [{ "beats", "midi_note" }] = P.seq {
    { 1, 60 },
    { 0.5, P.REST },
    { 0.5, 64 },
    { P.rest(0.5) },
    { 1.5, 67 },
  },
}

for e in melody:iter() do
  if e.is_rest then print("rest", e.beats)
  else print("note", e.beats, e.midi_note) end
end
```

The default playback event uses these fields. A pattern can override a field
for one event or set it for the whole phrase.

| Field | Default behavior |
| --- | --- |
| `instrument` | The synth definition from the playback defaults. A realtime session and `Freewheel` both supply the built-in instrument. Register any custom definition with the destination engine before playback, or include it in `dsp.render`'s `synths`. |
| `midi_note`, `freq` | MIDI note 60 by default. `freq` is derived in Hz unless supplied explicitly. |
| `beats`, `duration`, `delta` | `beats` defaults to 1. `duration` defaults to `beats`, and `delta` defaults to `duration`. `delta` advances the pattern in beats. |
| `legato`, `sustain` | `sustain` defaults to `duration * legato`, with `legato = 0.8`. Playback schedules the gate release after this many beats, converted to seconds using the tempo at note start. |
| `gate`, `is_rest` | A note starts with `gate = 1`. A rest advances by `delta` without creating a synth. Use a mutable `gate` control on instruments played by the default event handler. |
| `latency` | Delay in seconds added to realtime note starts. Defaults to 0.2 seconds. `Freewheel` supplies zero latency. |

Fields matching declared synth controls are copied into the new synth.
Playback resolves the event's own fields first, then the table passed to
`:play(defaults)`, then `event.default`. Function-valued fields receive the
event when read, so a field can derive its value from other fields.

### Play patterns in sequence or in parallel

`P.seq` concatenates event patterns. `P.par` starts each part together and
merges their onsets. Simultaneous onsets can have a merged `delta` of zero.
The parallel phrase runs through the end of its longest part.

In the terminal REPL, this four-beat phrase plays two parts on the default
instrument. `:play()` builds a routine for `clock:add`.

```lua
local high = P.bind {
  beats = 1, midi_note = P.seq { 72, P.REST, 76, 79 }, amp = 0.08,
}
local low = P.bind {
  beats = 2, midi_note = P.seq { 48, 55 }, amp = 0.06,
}
score_task = clock:add(P.par { high, low }:rep(2):play(), 4)
```

To stop further notes, run `clock:cancel(score_task)`. Notes already sent to
the engine keep their scheduled releases. To play this score offline, pass
`P.par { high, low }:rep(2)` to `Freewheel:play` and include
`require "luason.instruments.default"` in the render's `synths` list.

To play the house tutorial in the terminal REPL, register the bundled
instruments and schedule the score on the session clock.

```lua
local song = require "examples.house"
for _, graph in ipairs(song.instruments) do engine:register_synth(graph) end
clock:set_tempo(song.bpm)
house_task = clock:add(song.pattern:play(), 4)
```

Run `clock:cancel(house_task)` to stop the arrangement.

## Defining a primitive

A primitive has a Lua constructor that adds a node to the synth graph and a
`step` hook that generates native DSP code for that node.

### `identity`

`identity` reads one signal input and copies it to output port 1. When the
input is a sequence, each channel gets its own copy node.

Add this definition to [the compiler](luason/compiler.lua), just before the
built-in `const` primitive. This placement gives the constructor access to the
compiler's local `emit` and `expand` helpers.

```lua
defprim { "identity",
  function(inputs)
    assert(type(inputs) == "table" and rawlen(inputs) == 1 and inputs[1] ~= nil,
      "identity expects one input")

    return expand(function(signal)
      return emit { "identity", inputs = { signal }, outputs = 1 }
    end, inputs[1])
  end,

  prepare = function(self)
    self:check_shape(1, 1)
  end,

  initial_rvalue = function(self, port)
    assert(port == 1)
    return self:init_input(1)
  end,

  step = function(self, c, code, frame)
    local value = self:input(1, frame)
    self:write(1, code, frame, value)
  end,
}
```

The first entry passed to `defprim` names the operation. The second is the
constructor, which `def` makes available under that name inside synth bodies.
The constructor runs while the graph is built. `expand` calls `emit` for each
channel, or once for a scalar input. `emit` lifts numeric literals into graph
values, infers the node's rate from its inputs, and returns the value for
output port 1.

At compilation, `prepare` checks the number of inputs and outputs. In `step`,
`self` is the node's compilation record, `c` is the compilation context, and
`code` is the GCC JIT block that receives the assignment. `self:input`
resolves input 1 as an expression and `self:write` assigns it to output port
1. `frame` is the sample index for audio-rate nodes and `nil` for slower
nodes. The generated code copies audio-rate inputs sample by sample and
block-rate inputs once per process call. The optional
`initial_rvalue` hook lets the compiler also resolve the copy during synth
initialization when the input is fixed for the instance, such as a literal or
creation-only control.

Run the following script in a fresh Lua process from the repository root. It
renders a stereo test tone to `identity.wav`. The two oscillator signals pass
through separate identity nodes before `out` mixes them into buses 1 and 2.

```lua
local def = require("luason.compiler").def
local dsp = require "luason.dsp"

local graph = def "identity_demo" {} [[
  local voices = sine { { 220, 221 } } * 0.1
  out { identity { voices } }
]]

dsp.render {
  synths = { graph },
  events = {
    { 0, "add_synth", "identity_demo", id = 1, append_to = 0 },
  },
  duration = 1,
  output_file = "identity.wav",
}
```

A primitive that keeps values across samples or blocks can add
`declare_state` and `initialize_state` hooks. The compiler source documents
the available hooks alongside `defprim`. The built-in `lag` is an example
of a primitive that keeps its previous output in state.

## Reference

### Synth definitions

`def "name" { control = default, ... } [[ ... ]]` returns a graph. The body
runs once as a Lua chunk with the primitive constructors and symbolic controls
in scope. Put Lua locals used to build the graph inside the body. Use `out`
to write audio. Call `engine:register_synth(graph)` before creating it by name,
or add the graph to the `synths` list for offline rendering.

Ordinary numeric controls are read at block rate and can change during
playback. Oscillators produce audio-rate signals. Signal arithmetic follows
the fastest input rate. Use
`require("luason.compiler").creation_only { default }` in the controls table
for a value chosen at instance creation, such as a bus number. Pass the value
in the synth's initial `controls` table.

### Primitives

Use the examples below inside a `def` body. Signal inputs generally accept
numbers, controls, other signals, or dense sequences of those values.
Declare any controls mentioned in an example in the synth's defaults table,
such as `{ freq = 220 }`.
Constructors that support multichannel expansion broadcast scalars and wrap
shorter sequences across the longest sequence. For a multi-output primitive
such as `pan2` or `svf`, index the output port first. Each port has the
expansion shape of the inputs.

Graph values and expanded sequences support unary `-` and binary `+`, `-`,
`*`, `/`, `//`, `%`, and `^`. For example, `sine { 440 } * 0.1` scales
the signal amplitude. Use the comparison primitives to produce signals for
`select`. Lua's own conditionals run while the graph is being built.

#### Signal math

An expanded sequence supports `:sum()` and, for rectangular two-dimensional
sequences, `:transpose()`. For example, `pan2` on multiple voices returns
left and right sequences. Transpose and sum them to mix the voices into one
stereo pair. For a signal with declared bounds, `x:range(lo, hi)` linearly
remaps those bounds. `:unipolar()` and `:bipolar()` map to `[0, 1]` and
`[-1, 1]`. For example, `sine { 0.5 }:range(300, 2000)` sweeps a cutoff.

##### `abs`

Returns the absolute magnitude of one value. Full-wave rectify a modulator
to get two tremolo peaks per cycle.

```lua
out { sine { 220 } * abs { sine { 2 } } * 0.1 }
```

##### `min`

Returns the smaller of two values. Cap the top of a filter sweep at 2 kHz.

```lua
local cutoff = min { sine { 0.4 }:range(400, 2800), 2000 }
out { lpf { saw { 110 }, cutoff = cutoff } * 0.1 }
```

##### `max`

Returns the larger of two values. Keep a pitch modulation above a 55 Hz floor.

```lua
out { sine { max { 60 + sine { 3 } * 12, 55 } } * 0.1 }
```

##### `clamp`

Takes a value, lower bound, and upper bound. Use ordered bounds. Clip both
sides of a sine wave to add harmonics.

```lua
out { clamp { sine { 110 }, -0.5, 0.5 } * 0.2 }
```

##### `floor`

Rounds one value down. Turn a slow ramp into an ascending staircase of
semitones.

```lua
local note = 48 + floor { phasor { 0.5 } * 12 }
out { sine { midicps { note } } * 0.1 }
```

##### `ceil`

Rounds one value up. Round a swept cutoff up to the next 100 Hz step.

```lua
local cutoff = ceil { sine { 0.3 }:range(3, 16) } * 100
out { lpf { saw { 110 }, cutoff = cutoff } * 0.1 }
```

##### `fract`

Returns the fractional part of one value in `[0, 1)`. Offset the phase of a
ramp modulator by a quarter cycle and wrap it back into range.

```lua
local sweep = 300 + 900 * fract { phasor { 1 } + 0.25 }
out { lpf { saw { 110 }, cutoff = sweep } * 0.1 }
```

##### `wrap`

Takes a value, lower bound, and upper bound. Wraps the value into the
half-open interval `[lower, upper)`. Use a positive interval width. Fold an
ascending pitch ramp into a one-octave repeating sweep.

```lua
local note = wrap { 48 + 36 * phasor { 0.25 }, 48, 60 }
out { sine { midicps { note } } * 0.1 }
```

##### `blend`

Blends between two or more values using a `position`.
Integer positions select the corresponding value, starting at 1;
fractional positions interpolate between adjacent values.
Positions outside the available range clamp to the nearest endpoint.
Values and position support multichannel expansion.

Crossfade between a clean sine and a brighter saw:

```lua
out {
  blend { sine { 110 }, saw { 110 }, position = sine { 0.2 }:range(1, 2) } * 0.1
}
```

##### `linlin`

Takes a value, input low and high, and output low and high. Use distinct
input bounds. The mapping extrapolates beyond the input range. Turn a
bipolar LFO into a filter cutoff in Hz.

```lua
local cutoff = linlin { sine { 0.4 }, -1, 1, 300, 2000 }
out { lpf { saw { 110 }, cutoff = cutoff } * 0.1 }
```

##### `sqrt`

Returns the square root of one value. Use square-root gains for an
equal-power crossfade between two tones.

```lua
local blend = sine { 0.2 }:unipolar()
out { (sine { 220 } * sqrt { 1 - blend } + sine { 330 } * sqrt { blend }) * 0.1 }
```

##### `exp`

Returns the natural exponential of one value.

Convert a rising ramp into repeating exponential amplitude decays.

```lua
out { sine { 220 } * exp { -8 * phasor { 2 } } * 0.1 }
```

##### `log`

Returns the natural logarithm of a positive value. Apply logarithmic
compression to the amplitude of noise for a percussion layer.

```lua
local x = noise {}
local magnitude = log { 1 + 4 * abs { x } } / math.log(5)
out { select { ge { x, 0 }, magnitude, -magnitude } * 0.1 }
```

##### `exp2`

Returns 2 raised to the input value. Convert a vibrato depth in semitones to
a frequency ratio.

```lua
local ratio = exp2 { sine { 5 } * 0.3 / 12 }
out { sine { 220 * ratio } * 0.1 }
```

##### `log2`

Returns the base-2 logarithm of a positive value. Convert an octave-wide
frequency-ratio sweep to semitones for a stepped glissando.

```lua
local semitones = floor { 12 * log2 { 1 + phasor { 0.5 } } }
out { sine { midicps { 48 + semitones } } * 0.1 }
```

##### `sin`

Returns the sine of an angle in radians. Build a phase-modulated oscillator
by adding a modulator to a carrier phase.

```lua
local phase = phasor { 220 } * (2 * math.pi) + sine { 440 } * 1.5
out { sin { phase } * 0.1 }
```

##### `cos`

Returns the cosine of an angle in radians. Use it to start a tremolo at full
gain when the note begins.

```lua
local gain = 0.5 + 0.5 * cos { phasor { 4 } * (2 * math.pi) }
out { sine { 220 } * gain * 0.1 }
```

##### `tan`

Returns the tangent of an angle in radians. Keep the input away from the
poles at odd multiples of `math.pi / 2`. Bend a triangle-shaped modulation
curve to spend more of the sweep near the center pan position.

```lua
local triangle = 1 - 4 * abs { phasor { 0.3 } - 0.5 }
out { pan2 { sine { 220 } * 0.1, position = tan { triangle } / math.tan(1) } }
```

##### `atan`

Returns the arctangent of one value in radians. Drive a saw through the
curve for soft saturation.

```lua
out { atan { saw { 110 } * 3 } * 0.08 }
```

##### `atan2`

Takes vertical and horizontal components in that order and returns their
angle in radians. Recover a cyclic modulation ramp from a quadrature pair.

```lua
local phase = phasor { 0.5 } * (2 * math.pi)
local angle = atan2 { sin { phase }, cos { phase } }
local cutoff = linlin { angle, -math.pi, math.pi, 400, 1600 }
out { lpf { saw { 110 }, cutoff = cutoff } * 0.1 }
```

##### `tanh`

Returns the hyperbolic tangent of one value. Round a kick's waveform with a
saturating drive stage.

```lua
local pitch = envelope { points = { { 140, time = 0.04 }, 0 } }
local level = envelope { points = { { 1, time = 0.16 }, 0 } }
out { tanh { sine { 48 + pitch } * 2 } * level * 0.25 }
```

##### `midicps`

Converts a MIDI note number to Hz, with note 69 at 440 Hz. Play an A minor
chord from MIDI note numbers.

```lua
out { sine { midicps { { 57, 60, 64 } } }:sum() * 0.05 }
```

##### `dbamp`

Converts a level in dB to an amplitude ratio. Attenuate the octave oscillator
in a bass patch by 12 dB relative to the fundamental.

```lua
out { (sine { 55 } + sine { 110 } * dbamp { -12 }) * 0.1 }
```

##### `eq`

Takes two values and returns 1 when they are equal, or 0 otherwise. Add
`mute = 0` to the synth's control defaults to let a tone through until muted.

```lua
out { sine { 220 } * eq { mute, 0 } * 0.1 }
```

##### `ne`

Takes two values and returns 1 when they differ, or 0 otherwise. Add
`enabled = 0` to the synth's control defaults and set it to any nonzero value
to mix in a noise layer.

```lua
out { (sine { 220 } + hpf { noise {}, cutoff = 6000 } * ne { enabled, 0 } * 0.2) * 0.1 }
```

##### `lt`

Takes two values and returns 1 when the first is less than the second, or 0
otherwise. Gate a noise burst during the first quarter of a repeating ramp.

```lua
out { hpf { noise {}, cutoff = 6000 } * lt { phasor { 4 }, 0.25 } * 0.1 }
```

##### `le`

Takes two values and returns 1 when the first is less than or equal to the
second, or 0 otherwise. Add `midi_note = 48` to the synth's control defaults.
The sub oscillator sounds on MIDI note 48 and below.

```lua
local hz = midicps { midi_note }
out { (sine { hz } + sine { hz / 2 } * le { midi_note, 48 }) * 0.1 }
```

##### `gt`

Takes two values and returns 1 when the first is greater than the second,
or 0 otherwise. Open a noise gate when the smoothed level clears a
threshold. This example reads the first capture channel on a stereo engine
with capture enabled.

```lua
local mic = input { bus = 3 }
local level = lag { abs { mic }, time = 0.01 }
out { mic * lag { gt { level, 0.02 }, time = 0.005 } }
```

##### `ge`

Takes two values and returns 1 when the first is greater than or equal to
the second, or 0 otherwise.

Add `midi_note = 72` to the synth's control defaults.
The octave layer sounds on MIDI note 72 and above.

```lua
local hz = midicps { midi_note }
out { (sine { hz } + sine { hz * 2 } * ge { midi_note, 72 } * 0.3) * 0.1 }
```

##### `select`

Takes a condition, the value for a nonzero condition, and the value for zero.
Both candidate signals are computed. Add `bright = 0` to the synth's
control defaults and set it to 1 to switch from the sine to the saw.

```lua
out { select { bright, saw { 110 }, sine { 110 } } * 0.1 }
```

##### `sum`

Adds the entries of a sequence. Mix three oscillators to make an organ tone.

```lua
out { sum { sine { 110 }, sine { 220 } * 0.4, sine { 330 } * 0.2 } * 0.1 }
```

#### Oscillators and noise

Oscillator frequency is in Hz. Supply it as the first argument or use the
`frequency` field. Phase defaults to zero. `sine` uses radians for phase.
`oscillator`, `phasor`, `saw`, and `pulse` use cycles.

##### `sine`

Generates a sine wave. Takes frequency and optional `phase` and wavetable
`size`. Add a sine an octave below a saw for a bass foundation.

```lua
out { (saw { 110 } * 0.07 + sine { 55 } * 0.1) }
```

##### `phasor`

Emits a ramp in `[0, 1)`. Takes frequency, optional `phase`, and optional
`sync` (default 0). A rising zero crossing on `sync` resets the accumulator.
Hard-sync a sine to a lower oscillator for a pitched tone with extra harmonics.

```lua
local phase = phasor { 275, sync = pulse { 110 } }
out { sin { phase * (2 * math.pi) } * 0.1 }
```

##### `saw`

Generates a sawtooth with PolyBLEP edge correction. Takes frequency and
optional `phase`. Mix two slightly detuned saws for a bass with slow beating.

```lua
out { lpf { saw { { 110, 111 } }:sum(), cutoff = 900 } * 0.05 }
```

##### `pulse`

Generates a PolyBLEP pulse wave. Takes frequency, optional `phase`, and
`width` (default 0.5, clamped to `[0, 1]`). Modulate the width to animate
a held chord.

```lua
local width = sine { 0.4 }:range(0.15, 0.85)
out { pulse { { 220, 277.18, 329.63 }, width = width }:sum() * 0.04 }
```

##### `noise`

Generates reproducible noise in `[-1, 1]`. Takes an optional unsigned 32-bit
integer `seed` (default 1). Shape high-passed noise into a closed hi-hat.

```lua
local hit = envelope { points = { { 1, time = 0.05 }, 0 } }
out { hpf { noise { seed = 37 }, cutoff = 7000 } * hit * 0.15 }
```

##### `oscillator`

Plays an interpolated wavetable. Takes frequency, a `waveform` object,
optional `phase`, and optional `size` (a power of two, default 4096).

Use odd partials to make a hollow, reed-like bass tone.

```lua
local reed = waveform.partials { [1] = 1, [3] = 0.3, [5] = 0.12 }
out { oscillator { 110, waveform = reed } * 0.1 }
```

Inside a synth body, `waveform` is available as a helper. In ordinary Lua
use `require "luason.waveform"`. `waveform.draw(fn)` samples a function of
phase in cycles. `waveform.partials { [1] = 1, [3] = { 0.2, 0.25 } }` gives
the third harmonic a quarter-cycle offset. `waveform.harmonics { ... }` accepts
a dense list of amplitudes. `waveform.pulse` and `waveform.triangle` build
Fourier approximations from a `max_harmonic` setting. Use `:normalize()` to
scale a waveform or `:to_table { size = 4096 }` to inspect sampled values.

#### Sample playback

##### `playbuf`

Plays an installed audio buffer with linear interpolation. Pass the buffer slot
as `bufnum` or as the first positional argument. Slots are numbered from **0**,
unlike audio buses, which start at 1. The slot must be instance-constant: use a
literal or a creation-only control.

```lua
-- Play a stereo buffer from slot 0 at half speed, looping both channels together.
out { playbuf { bufnum = 0, channels = 2, ratio = 0.5, loop = 1 } }
```

| Input | Default | Meaning |
| --- | --- | --- |
| `bufnum` | Required | Buffer slot in this engine. |
| `channels` | `1` | Fixed output count, chosen when building the graph. Must match the installed buffer’s channel count. |
| `ratio` | `1` | Playback speed relative to the buffer’s original sample rate. `1` preserves pitch even when the engine and buffer rates differ; a negative value plays backwards, and `0` holds the current position. |
| `start` | `0` | Position in **zero-based source frames**, sampled on each trigger. Fractional positions are allowed. |
| `loop` | `0` | A positive value wraps playback at either end. Otherwise playback stops when the position leaves the buffer. |
| `trigger` | `1` | A transition from nonpositive to positive starts or restarts playback at `start`. The default starts on the first sample. |

A mono player returns one signal. A multichannel player returns one port per
channel, all sharing one playhead. To play a buffer backwards from the end,
use `ratio = -1` and `start = frames - 1`; reversing direction does not change
the starting position automatically.

An empty slot, zero-frame buffer, or channel mismatch stops playback and
produces silence. Installing a buffer after the player has stopped does not
retrigger it. Finishing playback silences the player; it does not remove the
synth node.

#### Envelopes, modulation, and delay

##### `envelope`

Takes at least two `points`. Each nonfinal point is
`{ level, time = seconds }` and the final point is a level. Levels and
times use constants or block-rate controls. The gate is optional and defaults
to 1. Supply it as the first positional input or as `gate`.

A rising gate starts or retriggers the envelope. With `release_node = 0`
(the default), it runs through the points as a one-shot. A positive
`release_node` identifies the point where it holds while the gate stays
positive. A falling gate starts that point's release segment from the current
level. `on_complete = "continue"` holds the final level and keeps the synth
active (the default). `on_complete = "remove"` asks the engine to retire it.

Give a rim hit a short attack and decay, then retire the synth.

```lua
local hit = envelope {
  points = { { 0, time = 0.001 }, { 1, time = 0.08 }, 0 },
  on_complete = "remove"
}
out { (sine { 520 } + sine { 810 } * 0.4) * hit * 0.12 }
```

##### `adsr`

Builds an attack, decay, sustain, and release envelope. Supply the optional
gate as the first positional input or as `gate` (default 1). Options include
`attack` (0.01 s), `decay` (0.1 s), `sustain` (level 0.7), `release`
(1 s), and `on_complete` as in `envelope`. Add `gate = 1` to the synth's
control defaults to fade in a pad at note onset. Set `gate` to 0 to fade it
out and retire the synth.

```lua
local level = adsr { gate, attack = 0.25, release = 0.8, on_complete = "remove" }
out { splay2 { { sine { 220 }, sine { 277.18 }, sine { 329.63 } } } * level * 0.07 }
```

##### `lag`

Takes a signal and required `time` in seconds. Smooths the signal
exponentially with that time constant. Nonpositive times pass the input
through. Add `freq = 220` to the synth's control defaults. Changes to
`freq` glide to the new pitch.

```lua
out { sine { lag { freq, time = 0.05 } } * 0.1 }
```

##### `latch`

Takes a signal and trigger, positional or given as `signal` and `trig`.
Samples the signal when the trigger crosses above zero and holds it. At least
one input must vary at block or audio rate. Build a filter sweep that jumps
to a new random cutoff four times a second.

```lua
local cutoff = 1000 + 700 * latch { noise {}, pulse { 4 } }
out { lpf { saw { 110 }, cutoff = cutoff } * 0.1 }
```

##### `dcblock`

A one-pole DC blocker. Takes a signal and optional `pole` (default 0.995).
Remove the bias after asymmetric saturation.

```lua
local driven = tanh { sine { 110 } * 2 + 0.3 }
out { dcblock { driven } * 0.1 }
```

##### `delay`

Takes a signal, required `time` in seconds, and fixed `max_time` in seconds.
Interpolates fractional sample delays and clamps `time` to the allocated
range. Pan a note left and its quieter echo right.

```lua
local pluck = sine { 440 } * envelope { points = { { 1, time = 0.07 }, 0 } }
out { pluck * 0.1, delay { pluck, time = 0.15, max_time = 0.2 } * 0.05 }
```

#### Filters

##### `biquad`

A two-pole filter selected by `type`. The aliases below each set a fixed
type and accept the same arguments. Supply the input positionally or as
`signal`, and the required frequency in Hz as `cutoff` or `frequency`.
For Q-based filters, `q` defaults to `1 / math.sqrt(2)`. For EQ types,
`gain_db` defaults to 0, and for shelves `slope` defaults to 1.

For block-rate parameters, `smooth` controls the coefficient ramp in
seconds and defaults to one engine block. Set `smooth = 0` for immediate
changes. If any filter parameter is audio-rate, the coefficients are
computed per sample.

Use a low-pass biquad to darken a pulse as a note decays.

```lua
local sweep = envelope { points = { { 2200, time = 0.15 }, 500 } }
out { biquad { pulse { 110 }, type = "lowpass", cutoff = sweep } * 0.1 }
```

##### `lpf`

Uses the `"lowpass"` biquad type. Passes low frequencies. Remove the upper
harmonics of a saw bass.

```lua
out { lpf { saw { 110 }, cutoff = 800 } * 0.1 }
```

##### `hpf`

Uses the `"highpass"` biquad type. Passes high frequencies. Strip
low-frequency rumble from a signal routed to bus 5.

```lua
out { hpf { input { bus = 5 }, cutoff = 70 } }
```

##### `bpf`

Uses the `"bandpass"` biquad type. Passes a band with unity peak gain.

Color a noise transient by concentrating its energy near 2.6 kHz.

```lua
local hit = envelope { points = { { 1, time = 0.09 }, 0 } }
out { bpf { noise {}, cutoff = 2600, q = 2 } * hit * 0.2 }
```

##### `brf`

Uses the `"notch"` biquad type. Rejects a band.

Reduce 60 Hz hum in a signal routed to bus 5.

```lua
out { brf { input { bus = 5 }, cutoff = 60, q = 10 } }
```

##### `apf`

Uses the `"allpass"` biquad type. Shifts phase while preserving magnitude.
Mix a phase-shifted copy with the dry signal to create a moving notch.

```lua
local dry = saw { 110 }
local shifted = apf { dry, cutoff = sine { 0.3 }:range(300, 1800) }
out { (dry + shifted) * 0.05 }
```

##### `rlpf`

Uses the `"resonant_lowpass"` biquad type. Passes low frequencies and
emphasizes the cutoff region. Sweep the resonant peak down over a saw pluck.

```lua
local cutoff = envelope { points = { { 2200, time = 0.18 }, 240 } }
out { rlpf { saw { 110 }, cutoff = cutoff, q = 4 } * 0.08 }
```

##### `rhpf`

Uses the `"resonant_highpass"` biquad type. Passes high frequencies and
emphasizes the cutoff region. Add a resonant edge to a burst of noise.

```lua
local hit = envelope { points = { { 1, time = 0.08 }, 0 } }
out { rhpf { noise {}, cutoff = 4000, q = 3 } * hit * 0.08 }
```

##### `peq`

Uses the `"peak"` biquad type. Boosts or cuts around a center frequency.
Cut a narrow band around 1.1 kHz in a mix bus.

```lua
out { peq { input { bus = 5 }, cutoff = 1100, q = 2, gain_db = -6 } }
```

##### `lshelf`

Uses the `"lowshelf"` biquad type. Boosts or cuts the low end. Add 3 dB of
weight to a bass bus.

```lua
out { lshelf { input { bus = 5 }, cutoff = 160, gain_db = 3 } }
```

##### `hshelf`

Uses the `"highshelf"` biquad type. Boosts or cuts the high end. Reduce
brightness across a stereo send on buses 5 and 6.

```lua
local stereo = input { bus = 5, channels = 2 }
out { hshelf { stereo, cutoff = 3500, gain_db = -4, slope = 0.8 } }
```

##### `svf`

Takes a signal, required `cutoff` or `frequency` in Hz, and optional `q`
(default `1 / math.sqrt(2)`). The five ports are low-pass, band-pass,
high-pass, notch, and all-pass, in that order. Use ports 1 and 3 to blend a
bass tone with some of its upper harmonics.

```lua
local bands = svf { saw { 110 }, cutoff = 650, q = 1 }
out { (bands[1] + bands[3] * 0.2) * 0.1 }
```

##### `ladder`

A four-pole low-pass filter. Takes a signal, required `cutoff` in Hz, and
optional `resonance` (default 0, clamped to `[0, 1]`).

Use a falling cutoff to shape a resonant bass note.

```lua
local cutoff = envelope { points = { { 1400, time = 0.2 }, 300 } }
out { ladder { saw { 55 }, cutoff = cutoff, resonance = 0.7 } * 0.15 }
```

#### Panning and buses

Buses are numbered from 1. The first buses correspond to output channels.
Capture channels, when present, follow the outputs. Buses also carry signals
between synths. Place a bus writer before its reader in the node tree so the
reader can use the signal in the current block. The bus passed to `out` or
`input` must be instance-constant, such as a literal or a creation-only
control.

##### `pan2`

Takes a mono signal and optional `position` (default 0). Returns left and
right ports with equal-power gains across positions from `-1` to `1`.

Move a sustained tone back and forth across the stereo field.

```lua
out { pan2 { sine { 330 } * 0.1, position = sine { 0.25 } } }
```

##### `splay2`

Takes a sequence of mono signals, optional `spread` (default 1),
and optional `center` (default 0). It spaces the voices evenly from
`center - spread` to `center + spread` and sums them to stereo without
normalizing. A single voice uses `center`.

Spread three chord tones across the stereo field.

```lua
local chord = sine { { 220, 261.63, 329.63 } } * 0.07
out { splay2 { chord, spread = 0.7 } }
```

##### `out`

Takes one or more signals and optional `bus` (default 1). Flattens nested
signal sequences and mixes them into consecutive buses.

Keep the dry signal on the stereo outputs and send a quieter copy to an effects bus.

```lua
local stereo = pan2 { sine { 220 } * 0.1, position = -0.3 }
out { stereo }
out { stereo * 0.3, bus = 5 }
```

##### `input`

Takes optional `bus` and `channels` (both default to 1). Reads one bus as a
signal or several consecutive buses as a sequence. Reading an unwritten bus
gives silence. In an effects synth placed after the preceding `out` example,
read the stereo send from buses 5 and 6 and mix a delayed copy into the outputs.
The compiler also exposes the same constructor as `_ENV["in"]`.

```lua
local send = input { bus = 5, channels = 2 }
out { delay { send, time = 0.15, max_time = 0.2 } * 0.5 }
```

### The DSP engine and audio buffers

`require "luason.dsp"` gives access to the engine, message interface, and
offline renderer. `dsp.new(options)` creates an engine without opening an
audio device. The engine defaults to 48 kHz, 64 frames per block, and 1024
audio buses. For realtime playback, `luason.start` connects an engine to
a miniaudio device at the device's sample rate. Its `audio` options include
`mode` (`"playback"`, `"capture"`, or `"duplex"`), `sample_rate`, and
`playback_channels` and `capture_channels`.

Use `engine:group { ... }` and `engine:synth { name = ..., controls = ... }`
to add nodes immediately or schedule their creation with `when`. Both accept
an optional `id` and one placement field. `append_to = group` and
`prepend_to = group` place the node at the end or beginning of a group.
`before = node` and `after = node` place it beside a sibling. Targets can be
node handles or numeric IDs.

`dsp.new` queues the creation of default group 1 inside root group 0.
With no placement field, both constructors use
`append_to = engine:default_group()`. Use `append_to = 0` to add a node
directly to the root. The two groups count toward `node_capacity` and
reserve IDs 0 and 1. Use
`:set_at(when, control, value)` or `:free_at(when)` to schedule updates or
removal. `:set(control, value)` and `:free()` request immediate action.

Both the renderer and `engine:send(message)` accept timestamped DSP message
tables. Supply a numeric placement target in raw node creation messages.
For realtime messages, use `0` for immediate processing or a future
absolute timestamp from the monotonic clock returned by `dsp.time()`. Offline
timestamps are seconds from the start of the render. For example, these two
messages start a registered `"default"` instance and release it a quarter of
a second into an offline render.

```lua
local events = {
  { 0, "add_synth", "default", id = 1, append_to = 0, controls = { freq = 330 } },
  { 0.25, "set", 1, "gate", 0 },
}

local dsp = require "luason.dsp"
local default_instrument = require "luason.instruments.default"
local buffer = dsp.render {
  synths = { default_instrument },
  events = events,
  tail = 0.5,
}
print(buffer)
```

For realtime notifications, `engine:on("node_removed", callback)` installs
a listener. Use `listener:off()` to remove it. `engine:subscribe(event_type)`
queues matching events for `:receive()` and can be closed with `:close()`.
Both registration methods accept `"*"` for all events and an optional filter
table or predicate. `engine:poll()` returns a batch and dispatches it to
listeners and subscriptions. The terminal REPL polls automatically. Use
`engine:send { 0, "status" }` to request an event containing `cpu_percent`,
`group_count`, and `synth_count`.

| `dsp.render` option | Meaning |
| --- | --- |
| `synths`, `events` | Required lists of instrument definitions and timestamped DSP messages. Either list can be empty. |
| `sample_rate`, `output_channels` | Output format. Defaults are 44,100 Hz and two channels. |
| `duration`, `tail` | Use `duration` for a fixed length in seconds or `tail` for seconds beyond the last DSP message. With both omitted, the render runs through the last message's sample. Trailing rests produce no messages, so supply an explicit duration to include their silence. |
| `output_file` | Path to a floating-point WAV. If omitted, the function returns an audio buffer. |
| `input_file` | Optional audio read through libsndfile. Its sample rate must match the render. Its channels occupy buses immediately after the outputs. Input past EOF is silent. |
| `frames_per_block`, `audio_bus_channels`, `node_capacity` | Override the private engine configuration. |
| `buffer_capacity` | Number of audio buffer slots in the engine (default `1024`). Valid slot numbers are `0` through `buffer_capacity - 1`. |

An audio buffer exposes `channels`, `frames`, and `sample_rate`. `#buffer`
returns its frame count. Read and write samples with
`buffer:get(channel, frame)` and `buffer:set(channel, frame, value)` using
1-based indices. Use `buffer:clear()` to zero it or `buffer:fill(value)` to
set every sample. Use `dsp.audio_buffer { filename = "house.wav" }` to load a
file or `dsp.audio_buffer { channels = 2, frames = 48000, sample_rate = 48000 }`
to allocate a blank buffer.

#### Install a buffer and play it in another render

A buffer created by `dsp.audio_buffer` or returned by `dsp.render` belongs to
Lua until you install it in an engine. Two timestamped messages manage slots:

```lua
{ when, "install_buffer", bufnum, buffer }  -- Install or replace.
{ when, "free_buffer",    bufnum }          -- Empty the slot; no-op if empty.
```

Installation transfers the existing samples without copying them. For a
realtime engine, `engine:send` transfers ownership when the send succeeds,
even if `when` is in the future. The slot changes at `when`. In an offline
render, buffers are handed off while the renderer converts the score; the
messages then take effect at their score timestamps.

After handoff, Lua can still read `buffer.channels`, `buffer.frames`,
`buffer.sample_rate`, and `#buffer`, but it can no longer read, modify,
analyze, or hand off the samples again. Freeing the slot does not return
ownership to Lua.

Here is a complete round trip without a sound file or audio device. The first
render produces a short stereo tone. The second installs that audio in slot 0
and plays it back. At equal sample rates and unit speed, each output sample
should match the original exactly.

```lua
local def = require("luason.compiler").def
local dsp = require "luason.dsp"

local tone = def "buffer_tone" {} [[
  out { sine { 256 } * 0.5, sine { 640 } * 0.25 }
]]

local player = def "buffer_player" {} [[
  out { playbuf { bufnum = 0, channels = 2 } }
]]

local function render(graph, events)
  return dsp.render {
    synths = { graph },
    events = events,
    sample_rate = 8192,
    output_channels = 2,
    duration = 150 / 8192,
  }
end

local source = render(tone, {
  { 0, "add_synth", "buffer_tone", id = 2, append_to = 0 },
})

-- Save the samples to compare while Lua still owns them.
local expected = { {}, {} }
for ch = 1, source.channels do
  for frame = 1, source.frames do
    expected[ch][frame] = source:get(ch, frame)
  end
end

-- At equal timestamps, score order matters: install before starting playback.
local replay = render(player, {
  { 0, "install_buffer", 0, source },
  { 0, "add_synth", "buffer_player", id = 2, append_to = 0 },
})

assert(replay.channels == 2 and replay.frames == 150)
for ch = 1, replay.channels do
  for frame = 1, replay.frames do
    assert(replay:get(ch, frame) == expected[ch][frame],
      ("sample mismatch at channel %d, frame %d"):format(ch, frame))
  end
end
print("All 150 stereo frames match.")
```

### Other modules and examples

- [GCC JIT binding reference](gccjit.md) covers `luason.jit` for generating
  native functions directly. The [compiler source](luason/compiler.lua) describes
  the hooks for registering a new DSP primitive with `defprim`.
- [Virtual scheduler](luason/virtual_scheduler.lua) advances to the next deadline
  each time you call `scheduler.step()`. [Freewheel](luason/freewheel.lua)
  uses it to collect DSP messages without sleeping. Use
  `player:poll_before(end_seconds, budget)` to advance through deadlines
  strictly before `end_seconds` in bounded batches,
  or `player:finish(budget)` to drain a finite score. Both return a completion
  flag and the number of scheduler steps processed.
- [Routines](luason/routine.lua) provides `sequential`, `parallel`, and `delay`
  for composing yielding functions.
- [Control specs](luason/control_spec.lua) map normalized values to control ranges.
  For example, `require("luason.control_spec")("freq").map(0.5)` maps the
  midpoint of a normalized control to the middle of the exponential frequency range.
- [UI demos](demo/) show how to build terminal widgets with `luason.ui`.
  [Scheduler buttons](demo/ui-sched.lua) run inside ncurses, and the
  [string-rendering demo](demo/ui-tostring.lua) renders layout without opening
  an interactive UI.

Run the pattern, scheduler, and DSP smoke tests from the repository root.

```bash
lua test/pattern.lua
lua test/virtual_scheduler.lua
lua test/render.lua
```
