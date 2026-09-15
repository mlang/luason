local Event = require 'luason.event'
local fm_prism = require 'luason.instruments'.fm_prism
return function(event)
  local parent = Event.new({ instrument = fm_prism }, event)
  event.dsp:register_synth(fm_prism)

  return function(now)
    -- Each instance already plays a four-note voicing.
    -- Keep the roots low enough to leave room for the FM sidebands.
    local progression = {
      { root = 45, third = 6 / 5, ninth = 9 / 4 }, -- A minor add9
      { root = 41, third = 5 / 4, ninth = 9 / 4 }, -- F add9
      { root = 48, third = 5 / 4, ninth = 9 / 4 }, -- C add9
      { root = 43, third = 4 / 3, ninth = 9 / 4 }, -- G sus4 add9
    }

    -- First pass: warm and spacious.
    -- Second pass: brighter, more metallic, and more animated.
    local passes = {
      {
        index = 1.1,
        cutoff = 2400,
        drive = 1.2,
        feedback_color = 0.15,
        formant = 0.12,
        motion = 0.2,
        speed = 0.11,
        mode = 0,
      },
      {
        index = 3.2,
        cutoff = 4800,
        drive = 2.2,
        feedback_color = 0.55,
        formant = 0.3,
        motion = 0.55,
        speed = 0.23,
        mode = 1,
      },
    }

    for _, timbre in ipairs(passes) do
      local section = Event.new(timbre, parent)

      for step, chord in ipairs(progression) do
        local note = Event.new({
          midi_note = chord.root,
          third = chord.third,
          fifth = 3 / 2,
          ninth = chord.ninth,

          beats = 4,
          legato = 0.85,
          gain = 0.16,

          detune = 0.003 + (step - 1) * 0.001,
          width = 0.95,
        }, section)

        -- Resolves the inherited default.play pseudo-method, schedules
        -- note-on and gate-off, then yields for note.duration.
        now = note.play(now)
      end
    end

    -- Scheduled gate-offs and envelope-driven removal remain active
    -- after this task finishes.
    return now
  end
end
