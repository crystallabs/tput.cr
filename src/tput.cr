require "log"

require "term-screen"

require "base64"
require "uri"

require "unibilium"
require "unibilium-shim"
require "crystallabs-helpers"

require "./tput/config"

require "./tput/ext"
require "./tput/namespace"
require "./tput/unicode"
require "./tput/keys"
require "./tput/key_event"
require "./tput/mouse"
require "./tput/keyboard"
require "./tput/output"
require "./tput/input"
require "./tput/coordinates"
require "./tput/acsc"
require "./tput/features"
require "./tput/emulator"
require "./tput/probe"
require "./tput/response"
require "./tput/dump"

# Many Tput methods correspond to terminal sequences. Often times methods are named
# according to their purpose, and then aliased to the names of sequences used behind
# the scenes.
#
# For example, method `#delete_columns` is directly implemented using sequence `decdc`.
# Therefore, it is also accessible under the alias `#decdc`.
#
# Furthermore, for understanding the instructions on terminal sequences, the following
# names are important:
#
#     ESC - Sequence starting with ESC (\e)
#     CSI - Control Sequence Introducer: sequence starting with ESC [ (7bit) or CSI (\x9B, 8bit)
#     DCS - Device Control String: sequence starting with ESC P (7bit) or DCS (\x90, 8bit)
#     OSC - Operating System Command: sequence starting with ESC ] (7bit) or OSC (\x9D, 8bit)
#     C0: single byte command (7bit control codes, byte range \x00 .. \x1F, \x7F)
#     C1: single byte command (8bit control codes, byte range \x80 .. \x9F)
#
# Some sequences accept arguments. Their naming and types correspond to those used in
# XTerm documentation:
#
#     Ps: A single (usually optional) numeric parameter, composed of one or more decimal digits.
#     Pm: A multiple numeric parameter composed of any number of single numeric parameters, separated by ";", e.g. ` Ps ; Ps ; … `.
#     Pt: A text parameter composed of printable characters.
#
# In all of the examples above, spaces exist just for clarity and are not part of actual escape
# sequences. For example, in "ESC [" or " Ps ; Ps ;" there are no actual spaces.
class Tput
  VERSION = "2.4.0"
  include Namespace
  include JSON::Serializable
  include Crystallabs::Helpers::Logging

  ESC  = "\e"
  CSI7 = "\e["
  CSI8 = "\x9b"
  DCS7 = "\eP"
  DCS8 = "\x90"
  OSC7 = "\e]"
  OSC8 = "\x9d"

  DEFAULT_SCREEN_SIZE = Size.new 80, 24 # Opinions vary: 24, 25, 27

  @[JSON::Field(ignore: true)]
  property input : IO

  @[JSON::Field(ignore: true)]
  property output : IO

  @[JSON::Field(ignore: true)]
  property error : IO

  @[JSON::Field(ignore: true)]
  @mode : LibC::Termios? = nil

  @[JSON::Field(ignore: true)]
  getter terminfo : Unibilium?

  @[JSON::Field(ignore: true)]
  getter shim : Unibilium::Terminfo::Shim?

  getter! features : Features
  getter! emulator : Emulator

  getter? cursor_hidden : Bool = false

  @[JSON::Field(ignore: true)]
  getter? force_unicode : Bool

  # Resolved primary terminal name — from the loaded terminfo entry, else
  # `$TERM`, else the `"xterm"` fallback — downcased.
  getter name : String

  # Terminfo aliases for `#name` (downcased), e.g. `["xterm-256color"]`. Empty
  # when no terminfo entry is loaded.
  getter aliases : Array(String) = [] of String

  getter _title : String = ""

  getter screen : Size
  getter cursor : Point
  getter saved_cursor : Point?

  # Internal cursor-save state. Keys can be Symbol/UInt64, which aren't valid
  # JSON object keys, so it's excluded from serialization.
  @[JSON::Field(ignore: true)]
  property _saved = Hash(String | Symbol | UInt64, CursorState).new

  @[JSON::Field(ignore: true)]
  @_buf = IO::Memory.new

  # Memoizes `#_attr` output. Attribute specs (`"bold"`, `"red fg"`,
  # `"green fg, bold"`) are a small recurring set parsing to a deterministic
  # escape sequence, so the parse is done once per (spec, on/off).
  #
  # Bounded by `#attr_cache_limit` via FIFO eviction so dynamic/unbounded
  # inputs (e.g. a distinct truecolor per cell) can't grow it unbounded.
  @[JSON::Field(ignore: true)]
  @_attr_cache = Hash(Tuple(String, Bool), String).new

  # Upper bound on `@_attr_cache`; once reached, the oldest-inserted entry is
  # evicted before each new insert. `0` disables the attribute cache entirely.
  @[JSON::Field(ignore: true)]
  property attr_cache_limit : Int32 = Superconf.tput_attr_cache_limit

  getter? use_buffer : Bool

  property? _exiting = false

  # Whether xterm mouse reporting is currently enabled (tracked by
  # `#enable_mouse`/`#disable_mouse`). Used by `#pause` to restore it on resume.
  getter? mouse_enabled = false

  # When SGR-Pixels (DEC private mode 1016) mouse reporting is active, the
  # terminal's cell size in pixels (`{cell_w, cell_h}`) used to derive cell
  # coordinates from the pixel coordinates the terminal now reports; `nil`
  # (the default) means pixel mode is off and `\e[<…M/m` reports are decoded
  # as ordinary SGR (1006) cell coordinates. Set by `#enable_mouse`/
  # `#set_mouse` and consulted by the mouse parser (`#read_sgr`).
  property mouse_cell_pixels : Tuple(Int32, Int32)? = nil

  # Whether FocusIn/FocusOut reporting (DEC private mode 1004) is currently
  # enabled (tracked by `#enable_mouse`/`#disable_mouse`). Kept so `#disable_mouse`
  # and `#_teardown_terminal` can turn mode 1004 back off, and so `#pause` can
  # restore it on resume.
  getter? mouse_focus_enabled = false

  # The enhanced keyboard protocol currently enabled (tracked by
  # `#enable_keyboard_protocol`/`#disable_keyboard_protocol`), or `nil` when only
  # the always-available `Legacy` baseline is active. Used by `#pause`. See
  # `Tput::Keyboard`.
  @[JSON::Field(ignore: true)]
  getter keyboard_protocol : KeyboardProtocol? = nil

  # Whether the enabled keyboard protocol was asked to also report modifier/key
  # event types (so `#resume` can restore it with the same flags).
  @[JSON::Field(ignore: true)]
  @keyboard_events = false

  # Whether bracketed paste (DEC 2004) is currently enabled. Tracked so `#pause`
  # can restore it on resume. See `Tput::Input#enable_bracketed_paste`.
  @[JSON::Field(ignore: true)]
  getter? bracketed_paste_enabled = false

  # Whether in-band resize notifications (DEC 2048) are currently enabled.
  # Tracked so `#pause` can restore them on resume.
  @[JSON::Field(ignore: true)]
  getter? in_band_resize_enabled = false

  @[JSON::Field(ignore: true)]
  property ret : IO? = nil

  getter is_alt = false

  getter scroll_top = 0
  getter scroll_bottom = 0

  # Resume continuation set by `#pause` and invoked by `#resume`.
  @[JSON::Field(ignore: true)]
  @_resume : Proc(Nil)? = nil

  # Last reported cursor position (parsed from a DSR response), used by
  # `#restore_reported_cursor`.
  @_rx : Int32? = nil
  @_ry : Int32? = nil

  # Timeout when reading escape sequences: an ESC on input could be a lone ESC
  # key or the start of an escape sequence, so we wait this long for more
  # input before treating it as a key press (same approach Vi and others use).
  # Default is 400ms, matching Qt.
  @[JSON::Field(ignore: true)]
  getter read_timeout : Time::Span = Superconf.tput_read_timeout

  # How long a bracketed paste may stall before it is taken to be over without
  # its `\e[201~` terminator. A paste otherwise ends only at the terminator (or
  # EOF / `#stop_listen`), however slowly it arrives: cutting it short at the
  # escape timeout would run the rest of the pasted text as keystrokes. The
  # bound is there for a terminator that never comes (a terminal that died or
  # dropped the mode mid-paste), so that it cannot turn everything typed
  # afterwards into paste text for good: after this much silence the paste is
  # delivered as it stands and input is read as keys again.
  @[JSON::Field(ignore: true)]
  getter paste_timeout : Time::Span = Superconf.tput_paste_timeout

  # The running `#listen`'s byte source.
  @[JSON::Field(ignore: true)]
  @listen_input : ListenInput? = nil

  include Coordinates

  def initialize(
    @terminfo = nil,
    @input = STDIN,
    # NOTE: not `.dup` — `Object#dup` shallow-copies the IO and aliases the same
    # fd with close_on_finalize=true; the discarded alias closes the shared fd on
    # GC, causing spurious EBADF ("File not open for ...") errors. Use the std
    # stream directly (a single, never-collected global).
    @output = STDOUT,
    @error = STDERR,
    force_unicode = nil,
    @use_buffer = Superconf.tput_use_buffer,
    screen_size = nil,
    probe = Superconf.tput_probe,
  )
    # Honor the constructor argument; default (nil) means auto-detect, so the
    # locale/TERM logic in `Features#detect_unicode` runs instead of being
    # short-circuited to always-on.
    @force_unicode = force_unicode || false

    @screen = screen_size || get_screen_size
    @cursor = Point.new

    @name = (@terminfo.try(&.name) || ENV["TERM"]? || "xterm").downcase
    @aliases = (@terminfo.try(&.aliases.map(&.downcase))) || [] of String
    Log.trace { my @name, @aliases }

    @shim = @terminfo.try { |t| Unibilium::Terminfo::Shim.new t }

    @features = Features.new self
    @emulator = Emulator.new self

    # Augment the static (ENV/terminfo) detection above with live probing:
    # round-trip a batch of query sequences and read the terminal's replies.
    # Only runs when attached to a real terminal; safely skipped for pipes,
    # files, and test doubles.
    probe! if probe && probe_capable?
  end

  # Suspends the program as Ctrl-Z would, with the terminal handed back first
  # (`#pause`), and restores it on `SIGCONT`, running *callback* after.
  #
  # The stop is delivered as `SIGSTOP` to the process group, not `SIGTSTP`:
  # this is called from the program's own `SIGTSTP` handler, so raising
  # `SIGTSTP` again would only run that handler again, forever, and never
  # stop the process. `SIGSTOP` cannot be caught, so it stops it.
  def sigtstp(callback = nil)
    r = pause
    Signal::CONT.trap do
      Signal::CONT.ignore
      r.call
      callback.try &.call
    end

    Process.signal Signal::STOP, 0
  end

  def name?(nam : String)
    # Aliases checked first since aliases[0] is *the* emulator name.
    # XXX possibly turn the check into /(word)\b/, so that it matches e.g.
    # xterm and xterm-256color, but not xterminator.
    return true if @aliases.any? &.starts_with?(nam)
    @name.starts_with? nam
  end

  def name?(*names)
    names.any? { |name| name? name }
  end

  def has?(&)
    @shim.try { |s| yield(s) ? true : false }
  end

  # Outputs a string capability to `@output`, if it exists. Requires the
  # instance to be initialized with Terminfo data; returns `nil` otherwise.
  #
  # ```
  # put &.smcup?
  #
  # put &.cursor_pos?(10, 20)
  # ```
  def put(&)
    @shim.try do |s|
      yield(s).try do |data|
        _put_write data
      end
    end
  end

  # Writes capability output, honoring the terminal's padding feature: routes
  # through `#_pad_write` (which interprets embedded `$<...>` delays) when
  # padding is enabled, and the plain `#_write` otherwise. Shared by `#put` and
  # `#put_extended`.
  private def _put_write(data)
    features.padding? ? _pad_write(data) : _write(data)
  end

  # Like `#put`, but resolves a *user-defined* (extended) string capability by
  # name and runs it with the given arguments.
  #
  # Predefined Terminfo capabilities are exposed via the shim (used through
  # `#put`), but capabilities such as `Cr` (reset cursor color), `Cs` (set
  # cursor color), or `Ms` (store data in the clipboard) exist only as
  # terminfo *extensions*. This looks one up by name, formats it with *args*,
  # and writes the result.
  #
  # Returns `true` if the capability existed and was written, `nil`/`false`
  # otherwise (no Terminfo data, or the extension is not defined).
  #
  # ```
  # put_extended "Cr"          # reset cursor color, if the terminal defines Cr
  # put_extended "Cs", "white" # set cursor color
  # ```
  def put_extended(name : String, *args)
    @terminfo.try do |ti|
      ti.extensions.get_str?(name).try do |cap|
        data = ti.run(cap, *args)
        _put_write data
        true
      end
    end
  end

  # Suspends the program's use of the terminal: saves the cursor, leaves the
  # alternate buffer, shows the cursor, disables mouse reporting, and returns
  # input to cooked mode, leaving the terminal usable by another program (a
  # shell, `$EDITOR`, …). Returns — and stores in `@_resume` — a continuation
  # that `#resume` (or `#sigtstp`'s `SIGCONT` handler) invokes to restore
  # everything.
  #
  # The caller must not emit output between `#pause` and `#resume`; the
  # dominant use (`#sigtstp`) suspends the whole process, so this is automatic.
  #
  # Pausing a paused terminal changes nothing and returns the continuation
  # already stored (*callback* is not run on resume): what the terminal had
  # before the first pause is what `#resume` brings back, not the handed-back
  # state a second capture would see (a program's windows sharing this
  # terminal are each paused on a suspend).
  def pause(callback : Proc? = nil) : Proc(Nil)
    if paused = @_resume
      return paused
    end
    alt = is_alt
    mouse = mouse_enabled?
    # Capture SGR-Pixels cell size and focus-reporting state before teardown
    # clears them, so resume can restore mode 1016 and 1004 too.
    px = @mouse_cell_pixels
    focus = @mouse_focus_enabled
    kbd = @keyboard_protocol
    kbd_events = @keyboard_events

    paste = bracketed_paste_enabled?
    resize = in_band_resize_enabled?
    # The program's title, given back with the terminal's own while paused.
    title = title_pushed? ? @_title : nil

    lsave_cursor :pause
    # Teardown below uses the live predicates, unchanged since capture above;
    # the locals are kept for the resume continuation.
    _teardown_terminal

    @_resume = -> {
      @_resume = nil
      restore_raw_input

      alternate_buffer if alt
      title.try { |t| self.title = t }
      enable_mouse(focus: focus, pixels: px) if mouse
      enable_keyboard_protocol kbd_events if kbd
      enable_bracketed_paste if paste
      enable_in_band_resize if resize
      lrestore_cursor :pause, true
      callback.try &.call
    }
  end

  def resume
    @_resume.try &.call
  end

  # Restores the terminal to the state it was in before the program took it
  # over: shows the cursor, leaves the alternate buffer, disables mouse
  # reporting, returns input to cooked mode. For clean teardown on exit.
  # (Listener/instance bookkeeping is the caller's concern.)
  def restore_terminal : Nil
    _teardown_terminal
  end

  # Emits the sequences that hand the terminal back to another program: disable
  # mouse reporting, the enhanced keyboard protocol, bracketed paste and
  # in-band resize, put the terminal's title back (`#restore_title`, before
  # leaving the alternate buffer, whose terminfo `rmcup` may pop a title of
  # its own), leave the alternate buffer, show the cursor — then flush so
  # those reach the terminal before `#suspend_raw_input` returns input to
  # cooked mode. Shared by `#pause` and `#restore_terminal`; each `if` guards
  # on the live predicate so only active features are turned off.
  private def _teardown_terminal : Nil
    disable_mouse if mouse_enabled?
    disable_keyboard_protocol if @keyboard_protocol
    disable_bracketed_paste if bracketed_paste_enabled?
    disable_in_band_resize if in_band_resize_enabled?
    restore_title
    normal_buffer if is_alt
    show_cursor
    flush
    suspend_raw_input
  end

  # Captures the escape sequences emitted by the block and returns them as a
  # `String`, instead of writing them to the terminal.
  #
  # Equivalent of Blessed's `Program#out(name, *args)` dispatcher. Crystal has
  # no by-name dynamic dispatch (and `out` is a reserved word), so a block is
  # used instead:
  #
  # ```
  # seq = tput.capture &.cursor_pos(1, 2) # => "\e[2;3H"
  # # or:
  # seq = tput.capture { |t| t.cursor_pos 1, 2; t.bell }
  # ```
  #
  # Output is captured regardless of internal buffering, by temporarily
  # redirecting `@output`. Anything already buffered is flushed to the real
  # output first, so only what the block emits is captured.
  def capture(&) : String
    flush

    saved_output = @output
    saved_ret = @ret
    io = IO::Memory.new
    @output = io
    @ret = nil
    begin
      yield self
    ensure
      # Drain the internal buffer into the capture target before restoring the
      # real output, even if the block raised — otherwise bytes left in
      # `@_buf` would replay to the real terminal on the next `#flush`.
      flush
      @output = saved_output
      @ret = saved_ret
    end

    io.to_s
  end

  include ACSC
  include Output
  include Input
  include Keyboard
  include Probe
  include Response
end
