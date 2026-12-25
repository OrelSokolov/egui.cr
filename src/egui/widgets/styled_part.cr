# `StyledPart` — a meta-only Widget stand-in for UI painted in place
# (menu rows, title-bar tab cards): code that calls `ctx.interact` /
# `ui.interact` directly with painter calls instead of living through
# `Ui#add`. Without a Widget instance the inspector records NO meta for
# those interacts — the widget is unpickable and shows nothing to edit.
#
# A StyledPart carries exactly what the inspector needs (kind, style
# class, property declarations, label) plus public cascade readers so
# the site reads its keys through the SAME layers real widgets use
# (class rules + per-element inspector overrides — `Widget#style_vars`
# is protected, so the readers live here on the part itself):
#
#   part = TabPart.new(title)
#   ctx.with_inspector_widget(part) { ctx.interact(id, rect, Sense.click) }
#   vars = part.vars(ctx, id)              # class + per-id override
#   hover = part.vars(ctx, id, "hover")    # … with the state overlay
#
# Scope chaining: a BARE part name ("tab", no dot) inside a live style
# scope (`Ui#with_style_scope`) resolves as "{scope}.tab" — exactly the
# path real widgets derive — while a dotted path ("sidebar.tab") stays
# explicit as given (legacy wiring). The ui-overload of #vars reads
# `ui.style_scope`, the ctx-overload the Context's mirror.
module Egui
  class StyledPart
    include Widget

    def initialize(@kind : String, @style_class : String?,
                   @props : Array(StyleProp), @label : String? = nil)
    end

    # StyledParts never run through `Ui#add` — they only describe a
    # paint-in-place site. Hitting this is a wiring bug.
    def ui(ui : Ui) : Response
      raise "#{@kind} is a paint-in-place part — no #ui"
    end

    def style_class : String?
      @style_class
    end

    def style_properties : Array(StyleProp)
      @props
    end

    def inspector_kind : String
      @kind
    end

    def inspector_label : String?
      @label
    end

    # The part's live class chain: a bare name chains onto the scope,
    # a dotted path is explicit (single-element chain). The inspector
    # meta records this, not the raw #style_class.
    def style_classes(ctx : Context) : Array(String)
      if (path = effective_class(ctx.current_style_scope))
        [path]
      else
        [] of String
      end
    end

    # The merged vars for this part's class (+ optional state overlay)
    # with the per-element inspector override on top — the public face
    # of `Widget#style_vars` for paint-in-place sites.
    def vars(ctx : Context, id : Id, state : String? = nil) : StyleVars
      class_vars = vars_bag(ctx, id, ctx.current_style_scope, state)
      merged = merge_element_override(ctx, id, state, class_vars)
      # memo_kind: nil — parts of one class may carry different
      # declarations, the per-bag memo is unsafe for them (the
      # global warn-once keeps the console quiet anyway).
      warn_unread_style_keys(merged, style_classes(ctx), memo_kind: nil)
      merged
    end

    def vars(ui : Ui, id : Id, state : String? = nil) : StyleVars
      class_vars = vars_bag(ui.ctx, id, ui.style_scope, state)
      merged = merge_element_override(ui.ctx, id, state, class_vars)
      warn_unread_style_keys(merged, style_classes(ui.ctx), memo_kind: nil)
      merged
    end

    # The raw `:state` overlay ALONE (the class's state layer plus the
    # per-element state override) — no base class keys, unlike #vars.
    # Sites that must tell "the state was actually styled" from "the
    # base rule happens to set the key" read this instead: a base
    # `menu.item { text_color }` must not mask the built-in disabled
    # fade the way a merged bag would report it.
    def state_vars(ui : Ui, id : Id, state : String) : StyleVars?
      bag = if (path = effective_class(ui.style_scope))
              ui.ctx.stylesheet.state_vars(path, state)
            end
      if (ov = ui.ctx.id_style_state_vars(id, state))
        merged = StyleVars.new
        merged.merge!(bag) if bag
        merged.merge!(ov)
        merged
      else
        bag
      end
    end

    # protected for the same reason as #vars_bag (see below).
    protected def effective_class(scope : String?) : String?
      cls = @style_class
      return nil unless cls
      if scope && !scope.empty? && !cls.includes?('.')
        "#{scope}.#{cls}"
      else
        cls
      end
    end

    # protected: paint-in-place parts that live INSIDE the debug panels
    # (Inspector::TabPart) re-target the resolution at the APP's sheet
    # (Context#app_stylesheet) — the panels render under their own
    # theme (Context#with_theme), but their customization contract is
    # the app-facing `ctx.stylesheet.rule("inspector.tab", …)`.
    protected def vars_bag(ctx : Context, id : Id, scope : String?,
                           state : String?) : StyleVars
      if (path = effective_class(scope))
        ctx.stylesheet.resolve(path, state)
      else
        StyleVars.new
      end
    end
  end
end
