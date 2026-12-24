class Tput
  # Keyboard modifiers, as a bitmask.
  #
  # The bit order matches the modifier encoding shared by xterm
  # (`modifyOtherKeys`) and the kitty keyboard protocol: the on-the-wire value
  # is `1 + bitmask`, with `shift = 1`, `alt = 2`, `ctrl = 4`, `super = 8`,
  # `hyper = 16`, `meta = 32`, `caps_lock = 64`, `num_lock = 128`. So a raw
  # modifier parameter `Pm` maps to `Modifiers.new(Pm - 1)` (see
  # `KeyEvent.from_csi`).
  @[Flags]
  enum Modifiers
    Shift
    Alt
    Ctrl
    Super
    Hyper
    Meta
    CapsLock
    NumLock

    # Picks among the four legacy nav-key variants (base/shift/alt/ctrl) after
    # dropping the ambient lock bits. The kitty protocol folds CapsLock/NumLock
    # into this field; without stripping them, a commonly-on NumLock would make
    # modified nav keys (Ctrl+Up, Shift+Home) fail the exact match below and
    # degrade to base. Only a single shift/alt/ctrl selects a distinct member;
    # any other combination (or super/meta) falls back to base.
    #
    # Shared by the legacy CSI parser (`Key.csi_modified`) and the
    # enhanced-keyboard projection (`KeyEvent#nav`).
    def pick_nav(base : Key, shift : Key, alt : Key, ctrl : Key) : Key
      effective = self & ~(CapsLock | NumLock)
      return shift if effective == Shift
      return alt if effective == Alt
      return ctrl if effective == Ctrl
      base
    end
  end

  # A single, normalized **key** event — the keyboard counterpart of
  # `Tput::Mouse::Event`.
  #
  # The legacy parser (`Tput::Key.read_control`) collapses every keystroke into
  # a flat `Key` enum value, which can't carry a modifier bitmask, a key
  # *release*, auto-repeat, or a lone modifier press. When the terminal speaks
  # an enhanced keyboard protocol (kitty, or xterm `modifyOtherKeys`),
  # `Tput::Input#listen` parses those into a `KeyEvent` alongside the legacy `Key`.
  #
  # The encodings understood (all re-parsed from the raw sequence by
  # `Input#parse_key_event`):
  #
  #   * kitty / `modifyOtherKeys` format 1 — `CSI number ; mods : event ; text u`
  #   * `modifyOtherKeys` format 0          — `CSI 27 ; mods ; number ~`
  #   * kitty modified nav/function keys    — a legacy final byte (`A`-`H`, `~`)
  #     carrying an event-type sub-parameter, e.g. `CSI 1 ; 5 : 3 A` (Ctrl+Up
  #     release).
  struct KeyEvent
    # Whether the event is a press, auto-repeat, or release. Only kitty (with
    # *report event types*) distinguishes these; everything else is `Press`.
    enum Type
      Press   = 1
      Repeat  = 2
      Release = 3
    end

    # The primary key number from the sequence. For a `u`-final (kitty/
    # modifyOtherKeys-1) event this is the Unicode codepoint or kitty functional
    # key code; for legacy-final forms it's the legacy CSI parameter (`final`
    # identifies the key instead).
    getter number : Int32

    # The CSI final byte of the originating sequence (`'u'`, `'~'`, or a cursor
    # letter such as `'A'`). Together with `number` it determines the key.
    getter final : Char

    # The active modifiers.
    getter mods : Modifiers

    # Press / repeat / release.
    getter type : Type

    # kitty *alternate keys*: shifted and base-layout codepoints, when reported
    # (*report alternate keys* flag). `nil` otherwise.
    getter shifted : Int32?
    getter base : Int32?

    # kitty *associated text*: the text the key would produce, when reported
    # (*report associated text* flag). `nil` otherwise.
    getter text : String?

    # kitty functional key codes for the standalone modifier keys. A `u`-final
    # event whose `number` is one of these is a lone modifier press/release —
    # the basis for gestures like "tap Alt" (see `#modifier_key`).
    MODIFIER_KEYS = {
      57441 => :left_shift, 57442 => :left_control, 57443 => :left_alt,
      57444 => :left_super, 57445 => :left_hyper, 57446 => :left_meta,
      57447 => :right_shift, 57448 => :right_control, 57449 => :right_alt,
      57450 => :right_super, 57451 => :right_hyper, 57452 => :right_meta,
    }

    # kitty functional key codes for the numeric keypad, `KP_0` (57399)
    # through `KP_BEGIN` (57427). Under the kitty protocol the keypad reports
    # these; `Input#listen` gives an application-keypad (DECKPAM) key the same
    # code (`.from_ss3_keypad`), so `#keypad?` tells a keypad key apart
    # whichever way it arrived, as Qt marks one with `Qt::KeypadModifier`.
    KEYPAD = 57399..57427

    # kitty's keypad code for the final byte of an application-keypad SS3
    # sequence (`\eO` + final), after xterm's table.
    SS3_KEYPAD = {
      'M' => 57414, # KP_ENTER
      'X' => 57415, # KP_EQUAL
      'j' => 57411, # KP_MULTIPLY
      'k' => 57413, # KP_ADD
      'l' => 57416, # KP_SEPARATOR
      'm' => 57412, # KP_SUBTRACT
      'n' => 57409, # KP_DECIMAL
      'o' => 57410, # KP_DIVIDE
      'p' => 57399, # KP_0 … KP_9
      'q' => 57400,
      'r' => 57401,
      's' => 57402,
      't' => 57403,
      'u' => 57404,
      'v' => 57405,
      'w' => 57406,
      'x' => 57407,
      'y' => 57408,
    }

    def initialize(@number, @final, @mods = Modifiers::None, @type = Type::Press,
                   @shifted = nil, @base = nil, @text = nil)
    end

    # The event for an application-keypad key, `\eO` followed by *final*
    # (`M` for Enter, `p` for 0, …): a press of kitty's code for that key, or
    # `nil` for a final that is no keypad key.
    def self.from_ss3_keypad(final : Char) : KeyEvent?
      if code = SS3_KEYPAD[final]?
        new code, 'u'
      end
    end

    # The event for a key sent with an `ESC` prefix (`\e` + *c*), the legacy
    # form of a key pressed with Alt held: a press of that key with `Alt`, in
    # the shape an enhanced keyboard protocol reports it. An uppercase ASCII
    # letter is its lowercase key with Shift (`\eA` is Alt+Shift+a), a C0
    # control the key it is the Ctrl form of (`\e\x01` is Ctrl+Alt+a), DEL is
    # Backspace. `nil` for a C1 control, which is no key.
    def self.from_esc_prefixed(c : Char) : KeyEvent?
      cp = c.ord
      alt = Modifiers::Alt
      case cp
      when 9, 13, 27, 127 then new cp, 'u', alt
      when 0              then new ' '.ord, 'u', alt | Modifiers::Ctrl
      when 1..26          then new cp + 'a'.ord - 1, 'u', alt | Modifiers::Ctrl
      when 28..31         then new cp + '\\'.ord - 28, 'u', alt | Modifiers::Ctrl
      when 0x80..0x9f     then nil
      when 'A'.ord..'Z'.ord
        new cp + 'a'.ord - 'A'.ord, 'u', alt | Modifiers::Shift, shifted: cp
      else
        new cp, 'u', alt
      end
    end

    # Whether this is a numeric-keypad key (kitty's `KP_*` codes), Qt's
    # `Qt::KeypadModifier`. Widgets mostly treat it as the key it stands
    # for (`#main_key`): the keypad's Enter as Return, its digits as digits.
    def keypad? : Bool
      final == 'u' && KEYPAD.includes?(number)
    end

    # For a keypad key, the main-keyboard key it stands for, with the same
    # modifiers, type and text: Enter for `KP_ENTER`, the character for the
    # digits and operators, the cursor and editing keys for the keypad's
    # navigation keys (NumLock off). `nil` for any other key, and for
    # `KP_BEGIN` (the keypad's 5 with NumLock off), which stands for none.
    def main_key : KeyEvent?
      return unless keypad?
      main =
        case number
        when 57399..57408 then {'0'.ord + number - 57399, 'u'} # KP_0-KP_9
        when 57409        then {'.'.ord, 'u'}
        when 57410        then {'/'.ord, 'u'}
        when 57411        then {'*'.ord, 'u'}
        when 57412        then {'-'.ord, 'u'}
        when 57413        then {'+'.ord, 'u'}
        when 57414        then {13, 'u'} # KP_ENTER: Return
        when 57415        then {'='.ord, 'u'}
        when 57416        then {','.ord, 'u'}
        when 57417        then {1, 'D'} # KP_LEFT
        when 57418        then {1, 'C'} # KP_RIGHT
        when 57419        then {1, 'A'} # KP_UP
        when 57420        then {1, 'B'} # KP_DOWN
        when 57421        then {5, '~'} # KP_PAGE_UP
        when 57422        then {6, '~'} # KP_PAGE_DOWN
        when 57423        then {1, 'H'} # KP_HOME
        when 57424        then {1, 'F'} # KP_END
        when 57425        then {2, '~'} # KP_INSERT
        when 57426        then {3, '~'} # KP_DELETE
        end
      if main
        KeyEvent.new main[0], main[1], mods, type, text: text
      end
    end

    # The Unicode codepoint for `u`-final events. Meaningless for legacy-final
    # forms (where `number` is a CSI parameter).
    def codepoint : Int32
      number
    end

    def press? : Bool
      type.press?
    end

    def release? : Bool
      type.release?
    end

    def repeat? : Bool
      type.repeat?
    end

    {% for m in %w[shift alt ctrl super hyper meta] %}
      def {{ m.id }}? : Bool
        mods.{{ m.id }}?
      end
    {% end %}

    # Whether this event is a standalone modifier key press (Left/Right Shift,
    # Ctrl, Alt, Super, Hyper, Meta) — only reported under kitty's *report all
    # keys* flag.
    def modifier_key? : Bool
      final == 'u' && MODIFIER_KEYS.has_key?(number)
    end

    # Which standalone modifier key this is (`:left_alt`, `:right_ctrl`, …), or
    # `nil` if not a lone modifier. A `release?` of one of these is the
    # "modifier tapped" gesture.
    def modifier_key : Symbol?
      MODIFIER_KEYS[number]? if final == 'u'
    end

    # The printable character this key would produce, for press/repeat events
    # with no control-style modifier held — so plain typing keeps flowing
    # through `Input#listen`'s `char` argument even under an enhanced protocol.
    # `nil` for releases, control combos, and non-text keys.
    #
    # Prefers the terminal-supplied associated *text* (handles layouts, caps
    # lock, dead keys); else the shifted codepoint when Shift is held and
    # reported (`Shift+a` → `A`), else the base codepoint.
    def char : Char?
      return unless press? || repeat?
      return main_key.try(&.char) if keypad?
      if t = text
        return t[0]?
      end
      return unless final == 'u'
      # Don't surface a character when ctrl/alt/super/meta is held — those are
      # control combinations, represented through `to_legacy_key`/`mods`.
      return if ctrl? || alt? || super? || meta? || hyper?
      cp = (shift? ? shifted : nil) || number
      # kitty functional key codes (arrows, F-keys, modifiers, …) occupy the
      # Unicode Private Use Area U+E000..U+F8FF; not text. Codepoints above that
      # range (emoji, supplementary-plane chars) are real text and pass through.
      return if cp < 0x20 || (0xE000 <= cp <= 0xF8FF)
      cp.chr rescue nil
    end

    # Projects this event back onto the flat `Key` enum, for consumers that only
    # understand legacy keys. Returns `nil` when there's no legacy equivalent (a
    # plain printable key — use `#char` — a lone modifier, or an unexpressable
    # combination).
    #
    # Releases return `nil` deliberately, so a legacy consumer never mistakes a
    # release for a press. Auto-repeats do project.
    def to_legacy_key : Key?
      return unless press? || repeat?
      # A keypad key projects as the key it stands for (`KP_ENTER` → `Enter`).
      return main_key.try(&.to_legacy_key) if keypad?

      case final
      when 'A', 'B', 'C', 'D', 'H', 'F'
        # Cursor/Home/End keys; base/shift/alt/ctrl table shared with the legacy
        # parser (`Key.csi_letter_keys`), `nav` applies this event's mods.
        if keys = Key.csi_letter_keys final
          nav(*keys)
        end
      when '~' then tilde_key
      when 'u' then u_key
        # Modified F1-F4 reported by an enhanced protocol (`CSI 1 ; mods : event
        # P/Q/R/S`). No distinct modified-F-key members exist, so mods are
        # dropped (matching the legacy parser's `Key.classify_csi`).
      when 'P' then Key::F1
      when 'Q' then Key::F2
      when 'R' then Key::F3
      when 'S' then Key::F4
      end
    end

    # Re-encodes this event as the **legacy byte sequence** a terminal with no
    # enhanced protocol active would have sent — what a child process that
    # never negotiated kitty/`modifyOtherKeys` expects on its tty: Ctrl+C →
    # `0x03`, Esc → `"\e"`, Alt+x → `"\ex"`, nav/function keys → their legacy
    # CSI/SS3 forms, plain text → the character itself. Used by embedded
    # terminals to forward host keystrokes to a legacy-mode child.
    #
    # Returns `nil` when a legacy terminal would have sent nothing: releases,
    # lone modifier presses, and functional keys with no legacy encoding
    # (kitty Private-Use-Area codes such as media keys). A keypad key sends
    # what the key it stands for sends (`#main_key`), as the keypad does in a
    # legacy terminal's numeric keypad mode.
    def to_legacy_bytes : String?
      return unless press? || repeat?
      return if modifier_key?
      return main_key.try(&.to_legacy_bytes) if keypad?

      case final
      when 'u'                          then u_legacy_bytes
      when 'A', 'B', 'C', 'D', 'H', 'F' then csi_letter_legacy_bytes
      when '~'                          then tilde_legacy_bytes
      when 'P', 'Q', 'R', 'S'           then ss3_fn_legacy_bytes
      end
    end

    # Modifiers relevant to a legacy encoding: legacy terminals never encode
    # the ambient lock state, so CapsLock/NumLock are dropped (same stripping
    # as `Modifiers#pick_nav`).
    private def effective_mods : Modifiers
      mods & ~(Modifiers::CapsLock | Modifiers::NumLock)
    end

    # The xterm on-the-wire modifier parameter (`1 + bitmask`) for the
    # effective (lock-stripped) modifiers. `1` means unmodified.
    private def legacy_modval : Int32
      1 + effective_mods.value
    end

    # Cursor/Home/End (`A`-`D`, `H`, `F` finals): `\e[A` unmodified, xterm
    # modified form `\e[1;<mod>A` otherwise.
    private def csi_letter_legacy_bytes : String
      m = legacy_modval
      m == 1 ? "\e[#{final}" : "\e[1;#{m}#{final}"
    end

    # Nav/function tilde keys (`\e[5~` PageUp, `\e[15~` F5, …). `number` is the
    # tilde parameter itself (the `~`-final `KeyEvent` shape; the
    # modifyOtherKeys format-0 `CSI 27;…~` shape was normalized to a `u` final
    # by `from_csi` and never reaches here).
    #
    # F1-F4 (`\e[11~`-`\e[14~`; kitty sends F3 as `\e[13~`) go out in the
    # xterm form instead, see `#ss3_fn_legacy_bytes`.
    private def tilde_legacy_bytes : String
      return ss3_fn_legacy_bytes 'P' + (number - 11) if 11 <= number <= 14
      m = legacy_modval
      m == 1 ? "\e[#{number}~" : "\e[#{number};#{m}~"
    end

    # F1-F4 (`P`-`S` finals): unmodified legacy form is SS3 (`\eOP`), the
    # modified form is CSI (`\e[1;<mod>P`) — matching xterm.
    private def ss3_fn_legacy_bytes(final : Char = self.final) : String
      m = legacy_modval
      m == 1 ? "\eO#{final}" : "\e[1;#{m}#{final}"
    end

    # Legacy bytes for a `u`-final (kitty / modifyOtherKeys) event, where
    # `number` is a Unicode codepoint or kitty functional code.
    private def u_legacy_bytes : String?
      eff = effective_mods
      # Alt/Meta prefix the base encoding with ESC (xterm meta-sends-escape).
      prefix = (eff.alt? || eff.meta?) ? "\e" : ""

      # C0-coded keys kitty reports by their legacy codepoint.
      case number
      when  27 then return prefix + "\e"
      when  13 then return prefix + "\r"
      when   9 then return eff.shift? ? "\e[Z" : prefix + "\t"
      when 127 then return prefix + (eff.ctrl? ? "\b" : "\x7f")
      end

      # Text with no key behind it (an input method's), which kitty reports
      # with the key number 0.
      return text if number == 0

      # Remaining C0 numbers and kitty functional codes (Private Use Area:
      # media keys, lone locks, F13+…) have no legacy encoding.
      return if number < 0x20 || (0xE000 <= number <= 0xF8FF)

      if eff.ctrl?
        if code = ctrl_code(number)
          return prefix + code.chr
        end
        # No control-char mapping (e.g. Ctrl+1): legacy terminals send the
        # plain character — fall through.
      end

      # Text keys. Prefer the terminal-supplied associated text (layout,
      # caps lock and dead keys correct); else the shifted codepoint when
      # Shift is held and reported; else the key's own codepoint.
      if (t = text) && !t.empty? && !eff.ctrl?
        return prefix + t
      end
      cp = (eff.shift? ? shifted : nil) || number
      # The shifted codepoint is only reported on request; for a letter it is
      # known without (Alt+Shift+a is `\eA`).
      cp -= 0x20 if eff.shift? && 'a'.ord <= cp <= 'z'.ord
      ch = cp.chr rescue return
      prefix + ch
    end

    # The C0 control byte a legacy terminal sends for Ctrl+<codepoint>, or
    # `nil` when the combination has no control-char form (in which case
    # xterm sends the plain character).
    private def ctrl_code(cp : Int32) : Int32?
      case cp
      when 'a'.ord..'z'.ord then cp - 'a'.ord + 1
      when 'A'.ord..'Z'.ord then cp - 'A'.ord + 1
      when ' '.ord, '@'.ord then 0
      when '['.ord          then 27
      when '\\'.ord         then 28
      when ']'.ord          then 29
      when '^'.ord          then 30
      when '_'.ord, '/'.ord then 31
      when '?'.ord          then 127
      end
    end

    # Picks the legacy enum member for a cursor/nav key given the held modifier.
    # Only single shift/alt/ctrl map to distinct members; anything else (a
    # combination, or super/meta) falls back to the unmodified key.
    private def nav(base : Key, shift : Key, alt : Key, ctrl : Key) : Key
      mods.pick_nav base, shift, alt, ctrl
    end

    private def tilde_key : Key?
      # Navigation keys carry distinct modified members (via `nav`, table shared
      # with `Key.csi_tilde_keys`); function keys (`\e[15;1:1~` F5, …) don't —
      # delegate to `Key.function_key` so a kitty-reported F-key still projects.
      if keys = Key.csi_tilde_keys number
        nav(*keys)
      else
        Key.function_key(number)
      end
    end

    # Maps a `u`-final key number to a legacy `Key`, applying ctrl/alt like the
    # legacy parser (`Ctrl+A`, `Alt+A`, …). Plain printable keys, lone modifiers,
    # and unknown functional codes return `nil` (use `#char`).
    private def u_key : Key?
      case number
      when 27               then Key::Escape
      when 13               then alt? ? Key::AltEnter : Key::Enter
      when 9                then mods.shift? ? Key::ShiftTab : Key::Tab
      when 127              then Key::Backspace
      when 'a'.ord..'z'.ord then ctrl_alt_letter number
      when 'A'.ord..'Z'.ord then ctrl_alt_letter number - 'A'.ord + 'a'.ord
      when 57363            then Key::Menu
      when 57376..57387     then Key.from_value?(Key::F13.value + (number - 57376))
      end
    end

    # Maps a lowercase letter codepoint to its Ctrl-/Alt-modified legacy key
    # (`CtrlA`..`CtrlZ`/`AltA`..`AltZ`), or `nil` when neither modifier is held
    # (plain letter, use `#char`). Shared by the `a`-`z` and `A`-`Z` branches of
    # `#u_key`.
    private def ctrl_alt_letter(lower : Int32) : Key?
      if ctrl?
        Key.from_value?(lower - 'a'.ord + 1) # CtrlA..CtrlZ
      elsif alt?
        Key.from_value?(Key::AltA.value + (lower - 'a'.ord))
      end
    end

    # Builds a `KeyEvent` from the parsed CSI sub-parameters and the *final*
    # byte: first three sub-params of group 0 (`number : shifted : base`),
    # first two of group 1 (`mods : event`), group 2 in full (associated-text
    # codepoints). See `Input#parse_key_event`.
    def self.from_csi(final : Char, g0_0 : Int32?, g0_1 : Int32?, g0_2 : Int32?,
                      g1_0 : Int32?, g1_1 : Int32?, g2 : Array(Int32?)?) : KeyEvent
      if final == '~' && g0_0 == 27
        # modifyOtherKeys format 0: CSI 27 ; mods ; number ~
        modval = g1_0 || 1
        number = g2.try(&.[0]?) || 0
        return new number, 'u', mods_from(modval), Type::Press
      end

      number = g0_0 || 0
      modval = g1_0 || 1
      event = g1_1 || 1
      text = decode_text g2

      new number, final, mods_from(modval), (Type.from_value?(event) || Type::Press),
        g0_1, g0_2, text
    end

    private def self.mods_from(value : Int32) : Modifiers
      return Modifiers::None if value <= 0
      Modifiers.from_value((value - 1) & 0xFF)
    end

    private def self.decode_text(group : Array(Int32?)?) : String?
      return unless group
      # One codepoint is the rule, and this runs on every keystroke when all
      # keys are reported.
      if group.size == 1
        return group[0].try &.chr.to_s
      end
      return if group.none?
      String.build { |io| group.each { |cp| io << cp.chr if cp } }
    rescue
      nil
    end
  end
end
