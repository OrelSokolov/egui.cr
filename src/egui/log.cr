# Minimal colored stderr output — no external deps, raw ANSI escapes.
#
# Colors are on only when stderr is a terminal; redirected output and
# NO_COLOR / EGUI_NO_COLOR stay plain, so log scraping still works.
#
# Prefixed helpers:
#
#   Log.warn "page not found: main/edit_field"  # egui: warning: … (yellow)
#   Log.error "boom"                            # egui: error: …  (red)
#
# Raw colors for selftest verdicts, frame-debug lines and other
# project-prefixed messages:
#
#   Log.red "selftest: ❌ main/settings"
#   Log.yellow "[A-frame] %8.3f full: %.1fms" % {now, ms}

module Egui
  module Log
    private ENABLED = STDERR.tty? && !ENV["NO_COLOR"]? && !ENV["EGUI_NO_COLOR"]?

    private RED    = "\e[31m"
    private GREEN  = "\e[32m"
    private YELLOW = "\e[33m"

    private def self.paint(code : String, message : String) : String
      ENABLED ? "#{code}#{message}\e[0m" : message
    end

    def self.warn(message : String) : Nil
      STDERR.puts paint(YELLOW, "egui: warning: #{message}")
    end

    def self.error(message : String) : Nil
      STDERR.puts paint(RED, "egui: error: #{message}")
    end

    def self.red(message : String) : Nil
      STDERR.puts paint(RED, message)
    end

    def self.green(message : String) : Nil
      STDERR.puts paint(GREEN, message)
    end

    def self.yellow(message : String) : Nil
      STDERR.puts paint(YELLOW, message)
    end
  end
end
