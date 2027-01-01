# Compiled FIRST by `crystal spec` (before every spec file). Shared
# fakes live here: every spec file lands in ONE binary, so a fake
# defined twice (two files reopening `Egui::SystemPorts::FileOpen`)
# compiles to a single winner — the last `def self.show` — and every
# other spec silently records into nothing. One stub, many readers.

require "spec"

module Egui
  module SpecSpy
    # Every `SystemPorts::FileOpen.show` lands here; each spec resets
    # the list in its session helper and asserts on it.
    FILE_OPEN_PATHS = [] of String
  end

  module SystemPorts
    module FileOpen
      # The real port spawns the system picker / `open` — nothing of the
      # sort from a spec.
      def self.show(path : String) : Bool
        SpecSpy::FILE_OPEN_PATHS << path
        true
      end
    end
  end
end
