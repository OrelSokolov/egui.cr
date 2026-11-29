# NavHistory — the global navigation journal: the app's last
# ROUTE_LIMIT transitions as a linear log with a walking pointer,
# plus the modal overlay stack (modals are NOT journal entries).
#
# Deliberately a module of globals like InputLog/CrashReport: the
# journal is APPLICATION STATE — it outlives any widget, and any
# thread may read it for diagnostics. All access is mutex-guarded
# (mutations run on the frame thread; the freeze watchdog and crash
# reports read cross-thread). A fresh Router (a new app boot) resets
# it via #reset.
#
# Semantics (plans/todo/back_forward_events.md) — browser-like:
# every page transition truncates the log above the pointer and
# appends the route as a NEW entry at the end (a revisit is a new
# visit — the log records the walk order, not the set of visited
# pages); back and forward move the pointer; the log is capped at
# ROUTE_LIMIT entries (the oldest shifts out). Showing/dismissing a
# modal never touches the journal.

module Egui
  module NavHistory
    # The ring capacity — "the last 10 transitions".
    ROUTE_LIMIT = 10

    @@mu = Thread::Mutex.new
    @@log : Array(Route) = [Route.root]
    @@pos : Int32 = 0
    # Modal overlay routes, bottom first. Modals ride ABOVE the
    # journal page and are never journal entries themselves.
    @@modals : Array(Route) = [] of Route

    # A fresh app boot: journal back to [main/root], no overlays.
    def self.reset : Nil
      @@mu.synchronize do
        @@log = [Route.root]
        @@pos = 0
        @@modals = [] of Route
      end
    end

    # The journal page under the overlays — where back/forward walk.
    def self.page : Route
      @@mu.synchronize { @@log[@@pos] }
    end

    # The address on screen: the top modal when one is open, the
    # journal page otherwise.
    def self.current : Route
      @@mu.synchronize { @@modals.last? || @@log[@@pos] }
    end

    # The journal, oldest first (a copy — callers may not mutate).
    def self.journal : Array(Route)
      @@mu.synchronize { @@log.dup }
    end

    # The pointer's index into #journal (diagnostics/UI status).
    def self.pos : Int32
      @@mu.synchronize { @@pos }
    end

    # The open modal overlays, bottom first (a copy).
    def self.modals : Array(Route)
      @@mu.synchronize { @@modals.dup }
    end

    def self.open_modal? : Bool
      @@mu.synchronize { !@@modals.empty? }
    end

    # Is there anywhere to go back to (a journal entry below, or a
    # modal to dismiss)?
    def self.can_back? : Bool
      @@mu.synchronize { !@@modals.empty? || @@pos > 0 }
    end

    # Is forward available (no modal in the way, pointer not at the
    # journal's end)?
    def self.can_forward? : Bool
      @@mu.synchronize { @@modals.empty? && @@pos < @@log.size - 1 }
    end

    # A page transition, browser-style: the entries ABOVE the pointer
    # die (back keeps them reachable, a fresh navigate commits to a
    # new branch), then the route appends at the end as a NEW entry —
    # a revisit is a new visit, never a jump back to an old index
    # (the log records the walk order, not the set of visited pages).
    # The log caps at ROUTE_LIMIT (the oldest entry shifts out).
    # Idempotent for the page the pointer already sits on
    # (immediate-mode pages re-navigating every frame must not grow
    # the journal). Navigating to a page closes the open overlays.
    # Returns true when the journal moved.
    def self.go_to(route : Route) : Bool
      @@mu.synchronize do
        return false if @@log[@@pos].page_id == route.page_id
        @@modals = [] of Route
        @@log.pop(@@log.size - @@pos - 1) # the forward entries die
        @@log << route
        @@log.shift if @@log.size > ROUTE_LIMIT
        @@pos = @@log.size - 1
        true
      end
    end

    # Overwrite the journal entry under the pointer (no new
    # transition — `replace` semantics) and close the overlays.
    def self.replace_page(route : Route) : Nil
      @@mu.synchronize do
        @@modals = [] of Route
        @@log[@@pos] = route
      end
    end

    # Show a modal overlay (idempotent while it is already on top).
    def self.show_modal(route : Route) : Bool
      @@mu.synchronize do
        return false if @@modals.last?.try(&.page_id) == route.page_id
        @@modals << route
        true
      end
    end

    # Back: dismiss a modal when one is open (no journal entry —
    # modals are not navigation); otherwise step the pointer back.
    # Returns true when something moved.
    def self.back : Bool
      @@mu.synchronize do
        if @@modals.last?
          @@modals.pop
          true
        elsif @@pos > 0
          @@pos -= 1
          true
        else
          false
        end
      end
    end

    # Forward: step the pointer toward the journal's end. A no-op
    # while a modal is open — back out of the dialog first. Returns
    # true when the pointer moved.
    def self.forward : Bool
      @@mu.synchronize do
        return false unless @@modals.empty?
        if @@pos < @@log.size - 1
          @@pos += 1
          true
        else
          false
        end
      end
    end

    # Self-heal for the pre-first-frame window: a modal addressed
    # before the app ever declared its pages lands in the journal as
    # a page (the modal registry was empty at navigate time). When
    # the pointer sits on an entry that has since registered as a
    # modal, move it out of the journal into the overlays.
    def self.move_pointer_to_modals : Nil
      @@mu.synchronize do
        return if @@modals.any?
        return if @@log.size <= 1 # a base page must stay under it
        if @@pos == @@log.size - 1
          @@modals << @@log.pop
          @@pos -= 1
        else
          # Mid-log: the entry at the pointer leaves; the pointer now
          # addresses the entry that shifted into its place.
          @@modals << @@log.delete_at(@@pos)
        end
      end
    end
  end
end
