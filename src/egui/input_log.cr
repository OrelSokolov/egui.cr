# InputLog — the global input history: the last 50 CLICKS, each entry
# saying WHAT was pressed (widget kind + label) and WHERE (the routed
# page it happened on). Written from the frame thread by the one
# funnel every clickable returns through (Ui#add — including the
# paint-cache replay path, which never re-enters Widget#ui), read by
# the crash reports: every bug report carries "last page / last
# input" plus the recent trail, so a crash reproduces from what the
# user pressed, not from guesswork.
#
# Deliberately a module of globals, like CrashReport: the log outlives
# any single Context and the freeze watchdog reads it from its own
# thread (plain reference reads — strings and struct entries are
# immutable, the worst case is one entry of staleness, fine for
# diagnostics; same contract as Router.last_page).

module Egui
  module InputLog
    # Ring-buffer capacity — 50 clicks is roughly "what did I do this
    # session" without becoming noise.
    LIMIT = 50

    struct Entry
      getter what : String  # `button "Save"` — kind + label
      getter page : String? # "main/settings"; nil in non-routed apps
      getter at : Time::Instant # monotonic click time

      def initialize(@what : String, @page : String?)
        @at = Time.instant
      end

      # Seconds since the click, for the "(0.8 s ago)" tails.
      def age : Float64
        (Time.instant - @at).total_seconds
      end
    end

    @@entries = Deque(Entry).new

    def self.record(what : String, page : String?) : Nil
      # The crash window's own buttons (Copy report / Quit) would be
      # noise on top of the interesting trail — stop recording once a
      # crash is captured.
      return if CrashReport.captured?
      @@entries.push(Entry.new(what, page))
      while @@entries.size > LIMIT
        @@entries.shift
      end
    end

    # The whole buffer, oldest first.
    def self.entries : Array(Entry)
      @@entries.to_a
    end

    def self.last : Entry?
      @@entries.last?
    end

    # "button \"Save\" (main/settings, 0.8 s ago)" — the one-line tail
    # exception messages and STDERR breadcrumbs carry. Nil when the
    # user has clicked nothing (yet).
    def self.last_description : String?
      return unless (e = @@entries.last?)
      String.build do |io|
        io << e.what
        io << " (" << e.page << ", " << age_s(e) << ")" if e.page
      end
    end

    # The spec hook (also pulled by CrashReport.reset — one call, one
    # clean slate).
    def self.reset : Nil
      @@entries.clear
    end

    private def self.age_s(e : Entry) : String
      s = e.age
      s < 1.0 ? "#{(s * 1000).round.to_i} ms ago" : "#{s.round(1)} s ago"
    end

    # The report block (see CrashReport.report_text): last page, last
    # input, then the trail newest-first. Nothing when the app crashed
    # before any input (the startup path).
    def self.format(io : IO) : Nil
      return if @@entries.empty? && Router.last_page.nil?
      io << "\nInput context:\n"
      io << "  Last page: " << (Router.last_page || "—") << '\n'
      if (e = @@entries.last?)
        io << "  Last input: " << e.what
        io << " (" << e.page << ", " << age_s(e) << ")" if e.page
        io << '\n'
      end
      unless @@entries.empty?
        io << "  Recent clicks (" << @@entries.size << " of " << LIMIT \
               << ", newest first):\n"
        @@entries.reverse_each do |e|
          io << "    " << e.what
          io << " — " << e.page if e.page
          io << " (" << age_s(e) << ")\n"
        end
      end
    end
  end
end
