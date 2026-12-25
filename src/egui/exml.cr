# `.exml` — declarative UI documents for egui.cr: markup describes the
# page STRUCTURE (menus, panels, widgets, routed pages, modals), the
# binary owns the logic. The split mirrors HTML/CSS vs an application:
# ECSS carries style diffs, exml carries layout and widget trees, and
# the app reaches both through bindings — a store of named values the
# markup interpolates (`{name}`) and binds (`bind="name"`), plus named
# actions (`on_click="save"`) registered by the app.
#
# The parse happens ONCE (or on hot reload —
# `Document#reload_if_changed` stats the file like the ECSS session
# does) and is linear in file size (byte-based scan, see
# `parse_tags`); the per-frame cost is a tree walk dispatching tagged-union
# nodes to the regular egui.cr widgets, which immediate mode executes
# every frame anyway (measured in tmp/exml_proto.cr: a realistic page
# walks in tens of µs, ~0.15% of a 16 ms frame budget). What walk
# work can be done off the hot path IS: node attributes are flattened
# into fields at parse time (constants resolved once — numbers
# parsed, option lists split), repeat/component subtrees are re-pathed
# once per key instead of once per frame, and Runtime#interpolate
# caches a result while the slots it reads are unchanged — a
# steady-state frame allocates nothing for the markup chrome.
#
# Widget state (scroll, caret, selection) lives in the egui memory
# keyed by `Id`; node ids derive from the element's path in the
# document, so a hot-patched layout keeps every surviving widget's
# state — the property retained toolkits lose when a tree is swapped.
#
# What exml deliberately does NOT cover (the binary keeps it):
#   * derived values — the app computes stats and writes store slots;
#     there is no expression engine;
#   * anything needing new platform capabilities — the fixed widget
#     vocabulary is the price of "no interpreter in the loop".
#
# The window frame IS markup (the one deliberate exception from the
# old "caption hooks stay binary" rule): `<window-frame>` draws the
# stock chrome, `<window-frame-custom>` composes it — an explicit
# `<window-button type=…>` set plus arbitrary caption content — while
# the drag/resize/maximize BEHAVIOR stays inside Egui::WindowFrame
# (native move/resize handoff is not markup). The binary `.caption`
# hook remains for apps that don't use exml.
#
# Extensibility: any element name outside the built-in vocabulary
# parses as a Custom node and dispatches to a handler the APPLICATION
# registered — either per renderer instance (`Renderer#on`) or
# globally with the top-level `widget` sugar (every renderer sees
# it; an instance `#on` overrides). Custom handlers run BEFORE the
# built-in dispatch, so a registered name wins even when it IS a
# builtin (`on("label")` claims `<label>`) — no naming convention
# (hyphens) is required to add an element. Each developer extends
# the vocabulary per app — domain widgets, custom containers — with
# full access to node/ui/ctx/store and `render_each` for children;
# the module itself never needs editing.
#
# Vocabulary (lower-case elements, `name="value"` attributes):
#
#   page     id, title?, layout?, if?/unless?,   routed full-window page
#            disabled?                      (disabled — the page is OFF:
#                                            not registered, unreachable,
#                                            and the dead-page lint
#                                            stays quiet about it;
#                                            layout — the NAME of the
#                                            wrapper the page's children
#                                            render inside, see <layout>)
#   modal    id, title?, buttons="A|B|C",   routed modal page; the
#            delimiter?, on_button,          clicked label lands in
#            if?/unless?, disabled?          strings["_modal_button"]
#                                            before the action fires
#   menubar                                 ctx.menu_bar section
#   menu     label                          one menu_button dropdown
#   item     label, on_click, hint?, href?   menu row (hint = hotkey;
#                                            href routes the click)
#   central  id?                            ctx.central_panel
#   statusbar id?                           ctx.bottom_panel
#   row | column                           inline layout
#   form                                   validation scope (form.cr):
#                                          inputs inside register their
#                                          validity; button type="submit"
#                                          gates on_click on all of them
#   heading | label   text, if?/unless?, live?   live → request_repaint
#   button   text, on_click, if?/unless?, type?, href? (type="submit"
#            inside a <form>: fires only through a valid form;
#            href="main/page" routes the click — a transitions-table
#            edge, see Egui::Redirects)
#   slider   bind, min, max, on_change?
#   checkbox bind, text, on_change?
#   progress bind, text?
#   input    bind, hint?, focus_id?, on_change?   single-line editor
#            numeric?, trim?, required?, pattern? — the HTML constraint
#            attrs; an invalid field paints `text_edit:invalid` once
#            touched or after a blocked submit (pattern compiles at
#            parse time; a bad regex is a parse error);
#            password? — masked input (true/false or a {slot})
#   textarea bind, hint?, rows, frame, editor_id? multi-line; editor_id
#            interpolates and switches the child-Ui (per-tab editors),
#            auto-focusing a CHANGED id (focus follows the tab)
#   combo    bind, options="A|B|C", delimiter?, on_change?
#            :options="{list}" — a list slot (rt.lists) instead of
#            a literal split; the dynamic counterpart, same push
#            model as <repeat over=…> rows
#   openfile bind, text?, text_choosing?, text_done?,  native file
#            filters?, title?, directory?, multiple?,    dialog (never
#            label_class?, on_change?                   blocks the
#   savefile …+ default_name?                          frame) + a
#            path label. The chosen path lands in the bound string
#            slot; "bind/choosing" (bool) is true while the dialog is
#            up; a cancel keeps the old value. Button text walks the
#            three states (idle → choosing → chosen). filters are
#            pipe-separated globs ("*.png|*.jpg"); the label (class
#            "file-label", or label_class) shows the path and turns
#            off with the `visible: false` style key — which ANY
#            class-carrying element understands (see style_visible?)
#   separator
#   repeat   for="doc"?, in="items", key="id"?,    the v-for (Python
#            index="i"?                             reading order): rows
#            from a list slot (rt.rows["…"]), one scope per row — the
#            row's fields as {doc.field}, "_i" the row index (index=
#            renames it, v-for's `(item, i)`); actions fired from a
#            row write "_i" to the root store first; `key` gives
#            stable widget ids across reorders
#   markdown text, base_dir?                     the markdown widget
#   img      src, alt?, width?, height?,         a picture FILE (JPEG
#            fit? (fit: cover|contain|fill,      via the pure-Crystal
#            default cover)                      images.cr layer,
#                                               PNG/GIF/BMP via stb) —
#                                               decoded OFF-frame
#                                               (Context#load_image_
#                                               async, an Isolated
#                                               execution context);
#                                               relative src resolves
#                                               against the document's
#                                               dir. States: loading —
#                                               a spinner arc, no
#                                               background (the
#                                               folder_gallery tile);
#                                               failed — a flat gray
#                                               placeholder (alt text
#                                               is never rendered; the
#                                               attr exists for HTML
#                                               parity); ready —
#                                               object-fit into the
#                                               box (cover/contain/
#                                               fill, cover default)
#   window-frame style?, title?                  the stock client-side
#                                               window chrome — one
#                                               line, the style's
#                                               default caption; put
#                                               it first in the page
#   window-frame-custom style?, title?, height?  the composable frame:
#                                               <window-button> children
#                                               name the caption button
#                                               set, every other child
#                                               renders into the caption
#                                               (tabs, a search strip)
#   window-button type, on_click?                one caption button —
#                                               minimize/maximize/close;
#                                               on_click replaces the
#                                               native action
#   formula  tex, size?, display?, color?        LaTeX via mathjax.cr —
#            OPT-IN: require "egui/exml_formula" (a dev dependency,
#            registered as a global `widget`, not a builtin kind)
#   style                                   inline CSS, the HTML
#                                           convention: raw text
#                                           (never tag-parsed) in the
#                                           document's own grammar —
#                                           class/state rules, @media,
#                                           @keyframes, #id overrides
#                                           (the .ecss grammar, see
#                                           Egui::Ecss). Applies
#                                           document-wide wherever it
#                                           sits; the renderer applies
#                                           it to the stylesheet on
#                                           the first frame and
#                                           re-applies on hot reload
#                                           (Renderer#apply_doc_styles).
#                                           Not a widget: the node is
#                                           lifted into
#                                           Document#style_text at
#                                           parse, never rendered.
#   layout   id?                            the Rails layout: a named
#                                           WRAPPER for page content,
#                                           top-level only. A page
#                                           declares it via
#                                           `layout="name"` (or
#                                           PageController#layout —
#                                           the programmatic
#                                           declaration wins); the
#                                           name resolves to an
#                                           inline <layout id="name">
#                                           of the same document or
#                                           a layout FILE, Rails
#                                           folder semantics
#                                           ("menubar" →
#                                           layouts/menubar.exml,
#                                           "common/my" →
#                                           layouts/common/my.exml,
#                                           then <name>.exml beside
#                                           the document; the file's
#                                           root is its single
#                                           <layout>, id optional
#                                           there; hot-reloadable,
#                                           its <style> and literal
#                                           href= edges work like
#                                           the main document's).
#   yield                                   the layout's content
#                                           hole: while a layout
#                                           wraps the page being
#                                           rendered, the page's own
#                                           children render at this
#                                           spot (Rails'
#                                           <%= yield %>). Outside a
#                                           layout walk it renders
#                                           nothing (warn-once).
#   window   title?, x?, y?, width?         a movable floating
#                                           window (ctx.window) —
#                                           the desktop page idiom:
#                                           children render inside,
#                                           the title bar + resize
#                                           grip come with it
#
# Widgets carrying `id="name"` register their Response in the
# renderer's ref registry for the frame — the app reads them after
# rendering (`renderer.ref("name")`: rect, clicked?, hovered?, …).
# A component's use-site ATTRIBUTES become its props: they seed the
# site's scope as slots (interpolated against the enclosing store,
# before `setup`); structural `if`/`unless`/`id` are not props.
#
# Values interpolate from the store into ANY attribute: editor_id=
# "notepad/doc/{selected}" renders the active tab's editor.
#
# Partials — plain parse-time composition, no parameters, no scopes:
#
#   <partial id="app_menu"><menubar>…</menubar></partial>
#   <page id="main/root"><use partial="app_menu"/> … </page>
#
# `<use>` splices the partial's children in place while parsing; the
# spliced subtree is re-pathed under the USE site, so two `<use>` of
# one partial never share widget ids (state stays independent).
# Partial-in-partial works; cycles are detected statically and the
# recursive branch is dropped with a warning.
#
# Layouts — the Rails layout: shared page CHROME (one menubar markup,
# many pages). A page names a wrapper — `<page layout="menubar">` or
# the controller's `layout :menubar` class macro (PageController#layout,
# the programmatic declaration wins over the markup attr) — and its
# children render at the wrapper's `<yield/>`:
#
#   <layout id="menubar">
#     <menubar>…</menubar>
#     <yield/>
#   </layout>
#   <page id="main/root" layout="menubar">…page content…</page>
#
# The name resolves to an inline <layout> of the same document or a
# layout FILE (Rails folder semantics: "menubar" → layouts/menubar.exml,
# "common/my" → layouts/common/my.exml — the name is a path INTO the
# layouts folder; then <name>.exml beside the document as the loose
# fallback; hot-reloadable, styles and href edges included). A page
# without a layout renders exactly as before.
#
# Vue directive spellings parse as ALIASES and desugar to the
# canonical attributes above: `v-if`/`v-show` → `if=`, `v-model` →
# `bind=`, `v-text` → `text=`, `@click`/`v-on:click` → `on_click=`,
# `:title`/`v-bind:title` → `title="{title}"`, `v-else` → the previous
# sibling's inverted condition, `v-for="item in items"` (with `:key`)
# → a synthesized `<repeat>` wrapper, `ref="name"` → `id="name"` (the
# template-ref registry), `v-model.number`/`.trim` → `numeric=`/
# `trim=`, `@keyup.enter="save"` → `hotkey="enter"` + `on_keyup=`
# (window-global, the regular HotkeyMap), `v-bind="settings"` (bare,
# no `:`-argument) → `props="settings"` — the dict slot's fields
# spread as use-site props — and `<template>` — a
# parse-time group wrapper whose children splice into the parent (the
# group's `v-if`/`v-else` gate copied onto each child; `<template
# v-for>` repeats the whole group). The values stay OURS — a bare
# slot/action/field name, never a JS expression (a warned parse issue,
# `Exml.warnings`). SPEC.md §7 carries the full subset table.
#
# Component-state branches — RESERVED elements, the closed vocabulary
# STATE_WORDS: the shared widget lifecycle (idle/loading/present/empty/
# error) plus the design system's extra widget states (delete/
# transfering — the mock screens' device-widget branches):
#
#   <state-idle|loading|present|empty|error|delete|transfering in="key?">…</…>
#
# Inline v-if semantics: the element is TRANSPARENT (its children flow
# into the parent like a column's) and renders only while the state
# slot equals the tag's word. `in="devices"` reads
# rt.strings["devices_state"]; a bare <state-…> reads the nearest
# scope's "state" slot (a Component's local one, else the page's
# global — ScopedRuntime falls back). Untagged markup is the DEFAULT
# branch: it renders whenever no state element matched, so a page
# without any <state-*> renders exactly as before. An UNSET slot or a
# value outside the five falls back to "present" (warn-once) — a
# screen nobody drives shows its content, never a blank. The state
# VALUE is written by the app's controller into the slot — markup
# never mutates, the renderer just picks the branch (UI =
# f(state, data)). A typo'd tag is a parse error (attach()).
#
# `Exml.validate` lints a parsed document — element vocabulary,
# attribute names/shapes, required attributes — so markup/enum drift
# is caught at build/test time (the spec suite lints assets/*.exml),
# not when the widget fails to render.

module Egui
  module Exml
    # One element kind per enum value — the walk dispatches on this,
    # never on strings. `Custom` is the extension point: any element
    # name outside KIND_BY_NAME parses as Custom and dispatches to a
    # handler the app registered on its Renderer (`Renderer#on`) —
    # the vocabulary is open per application, no module edits needed.
    # A handler registered for a BUILT-IN name overrides the builtin
    # (custom dispatch runs first — see Renderer#render_body).
    enum Kind
      Page; Modal; MenuBar; Menu; MenuItem; Central; Statusbar
      Row; Column; Box; Heading; Label; Button; Slider; Checkbox
      Separator; Progress; Input; Textarea; Combo; Toggle
      OpenFile; SaveFile; Custom
      Partial; Use; Repeat; Markdown; FlexItem; Template
      WindowFrame; WindowFrameCustom; WindowButton; Form
      Style
      State
      Layout; Yield; Window
    end

    CONTAINERS = {Kind::Page, Kind::Modal, Kind::MenuBar, Kind::Menu,
                  Kind::Central, Kind::Statusbar, Kind::Row, Kind::Column,
                  Kind::Box, Kind::Repeat, Kind::Form}

    # Element-name → Kind (enum `parse?` is case-sensitive and has no
    # idea about aliases, so the map carries both). "exml" is the
    # grouping wrapper — a column, unwrapped at the top level.
    # "partial"/"use" are parse-time only: never reach the renderer.
    # The CLOSED component-state vocabulary — the <state-*> branch words:
    # the shared widget lifecycle (idle/loading/present/empty/error) plus
    # the design system's widget states delete/transfering (mock screens'
    # device-widget branches: режим удаления и состояние передачи). The
    # state VALUE lives in a string slot the app's controller writes; the
    # render gate (Renderer#visible?) compares it to the tag's word.
    STATE_WORDS = {"idle", "loading", "present", "empty", "error",
                   "delete", "transfering"}

    KIND_BY_NAME = {
      "page" => Kind::Page, "modal" => Kind::Modal,
      "menubar" => Kind::MenuBar, "menu" => Kind::Menu,
      "item" => Kind::MenuItem, "menuitem" => Kind::MenuItem,
      "central" => Kind::Central, "central_panel" => Kind::Central,
      "statusbar" => Kind::Statusbar, "bottom_panel" => Kind::Statusbar,
      "row" => Kind::Row, "column" => Kind::Column,
      "box" => Kind::Box,
      "form" => Kind::Form,
      "heading" => Kind::Heading, "label" => Kind::Label,
      "button" => Kind::Button, "slider" => Kind::Slider,
      "checkbox" => Kind::Checkbox, "separator" => Kind::Separator,
      "progress" => Kind::Progress, "progressbar" => Kind::Progress,
      "input" => Kind::Input, "textarea" => Kind::Textarea,
      "combo" => Kind::Combo, "combobox" => Kind::Combo,
      # `<toggle>` — the switch-style checkbox (ToggleButton)
      "toggle" => Kind::Toggle,
      # `<openfile>`/`<savefile>` — a button driving the native file
      # dialog plus a label with the bound path (see render_file_picker)
      "openfile" => Kind::OpenFile, "savefile" => Kind::SaveFile,
      "exml" => Kind::Column,
      "partial" => Kind::Partial, "use" => Kind::Use,
      "repeat" => Kind::Repeat, "markdown" => Kind::Markdown,
      # `<flex-item>` — per-child flex factors inside a flex box
      # (`<box flex="true">`): `<flex-item grow="1" order="-1">…`.
      "flex-item" => Kind::FlexItem, "fitem" => Kind::FlexItem,
      # `<template>` — parse-time group wrapper (Vue's): spliced away
      # by `desugar_vue_tree`, never reaches the renderer.
      "template" => Kind::Template,
      # `<window-frame>` / `<window-frame-custom>` — the client-side
      # window chrome (Egui::WindowFrame) as markup: the stock one
      # draws the style's default caption (title + buttons); the
      # custom one takes an explicit `<window-button>` set plus
      # arbitrary caption content (tabs, a search strip).
      "window-frame" => Kind::WindowFrame,
      "window-frame-custom" => Kind::WindowFrameCustom,
      "window-button" => Kind::WindowButton,
      # `<state-idle|loading|present|empty|error|delete|transfering>` —
      # the component-state branch: a transparent wrapper whose children
      # render only while the state slot equals the tag's word
      # (STATE_WORDS). The gate is
      # Renderer#visible? (before the dispatch), the pass-through case
      # is in render_body — children flow like a column's. `in="devices"`
      # names the slot ("devices_state"); a bare <state-…> reads the
      # nearest scope's "state" slot.
      "state-idle"       => Kind::State,
      "state-loading"    => Kind::State,
      "state-present"    => Kind::State,
      "state-empty"      => Kind::State,
      "state-error"      => Kind::State,
      "state-delete"     => Kind::State,
      "state-transfering" => Kind::State,
      # `<style>` — the HTML convention: inline CSS inside the exml
      # document (raw text, never tag-parsed). Parse-time only like
      # partial/use: Exml.parse lifts the content into
      # Document#style_text and the node never reaches the renderer.
      "style" => Kind::Style,
      # `<layout>` — a named WRAPPER for page content (the Rails layout):
      # top-level only, collected into Document#layouts, referenced by
      # `<page layout="…">` or PageController#layout. `<yield/>` inside
      # marks where the page's own children render.
      "layout" => Kind::Layout,
      # `<yield>` — the layout's content hole: while a layout wraps the
      # page being rendered, its children render here (Rails' <%= yield %>).
      "yield" => Kind::Yield,
      # `<window>` — a movable floating window (ctx.window): the
      # desktop page idiom in markup — children render inside
      # (title bar, drag, resize grip come with it)
      "window" => Kind::Window,
    } of String => Kind

    # One parsed element: kind + attributes + children + the stable
    # document path used for egui `Id`s. `name` keeps the raw element
    # name — the dispatch key for Custom elements.
    #
    # The attributes the built-in vocabulary reads are FLATTENED into
    # fields here — once, at parse time — and constants are resolved
    # while at it (numbers parsed, option/button lists split): the
    # per-frame walk reads fields instead of hashing attr keys and
    # never re-parses. `#attrs` keeps the raw map for custom-element
    # handlers, the linter and the parse-time passes; nothing mutates
    # it after parse.
    class Node
      getter kind : Kind
      getter name : String
      getter attrs : Hash(String, String)
      getter children : Array(Node)
      getter path : String

      # structural
      getter if_cond : String?            # if= (raw, may hold {slots})
      getter unless_cond : String?        # unless=
      # <state-word> — the branch word, nil for non-state elements.
      # Valid by construction: attach() rejects a typo'd state- tag.
      getter state_gate : String?
      getter ref_name : String?           # id=, non-empty — refs, route ids
      getter panel_id : String            # central/statusbar egui panel id
      # page/modal
      getter title_attr : String?
      # page: `header="false"` — suppress the router's standard page
      # header (round back button + title band); the page's own markup
      # owns the header chrome. Default true.
      getter? page_header : Bool
      # page: `scroll="false"` — opt OUT of the page body's CSS
      # overflow-y auto-scroll (see Page#show); for pages that pin
      # content to the viewport (a full-window canvas). Default true.
      getter? page_scroll : Bool
      # page: the LAYOUT name (raw, may hold {slots}) — the wrapper the
      # page's children render inside (see Exml layouts / Document#layouts)
      getter layout_attr : String?
      getter buttons_list : Array(String)
      getter on_button : String?
      # `disabled` — the raw attr (bare, "true"/"false" or a `{slot}`),
      # resolved per frame at render time like `password=`
      getter disabled_attr : String?
      # list attrs — the `delimiter=` override for options/buttons splits
      getter list_delimiter : String?
      # menus
      getter label_attr : String?
      getter hint_attr : String?
      getter on_click : String?
      # text widgets
      getter text_attr : String?
      getter live : Bool
      getter base_dir : String?
      # bound widgets
      getter bind_key : String?
      getter on_change : String?
      getter slider_min : Float64
      getter slider_max : Float64
      getter focus_id : String?
      getter editor_id : String?
      getter rows_count : Int32
      getter framed : Bool
      getter combo_options : Array(String)
      # validation (`<input required pattern>` / `<button type=submit>`
      # inside `<form>` — see form.cr): required is the HTML boolean,
      # pattern compiles ONCE here (an invalid regex is a parse error,
      # never a runtime surprise), submit marks a form-gated button.
      getter input_required : Bool
      getter input_pattern : Regex?
      getter button_type : String?
      # `:options="{list}"` — the bound variant: a list slot name the
      # app publishes (rt.lists), nil for a literal options= split
      getter options_key : String?
      # repeat
      getter repeat_for : String?
      getter repeat_in : String?
      getter repeat_key : String?
      getter repeat_index_alias : String? # index= — v-for's (item, i)
      # box
      getter box_row : Bool
      getter box_wrap : Bool
      # label: the `wrap` attr mapped tri-state (see @label_wrap)
      getter label_wrap : Bool?
      # CSS `text-align` → the label's line alignment (`align` attr:
      # "left"/"center"/"right")
      getter label_align : Symbol?
      getter box_fill : Color32 | Gradient?
      getter box_stroke : Color32?
      getter box_rounding : Float64
      getter box_padding : Float64?
      getter box_class : String?
      # flex box (`<box flex="true">`) — the container modes (CSS
      # spellings, parsed by Flex.parse_* at render time) plus the
      # definite extents a column flex needs
      getter box_flex : Bool
      getter box_justify : String?
      getter box_align : String?
      getter box_gap : Float64?
      # CSS grid emulation (`<box flex="true" grid="3">`):
      # grid-template-columns: repeat(N, 1fr)
      getter box_grid : Int32
      getter box_width : String?
      getter box_height : String?
      # flex item (`<flex-item>`) — the per-child factors
      getter flex_grow : Float64
      getter flex_shrink : Float64
      getter flex_basis : String?
      getter flex_order : Int32
      getter flex_align_self : String?
      # input extras — v-model's .number/.trim (`numeric` writes the
      # float slot, `trim` strips the write-back); `password` is the
      # raw attr (a literal true/false or a `{slot}`), resolved per
      # frame at render time
      getter numeric : Bool
      getter trim : Bool
      getter input_password : String?
      # hotkey — v-on key modifiers (`@keyup.enter`): the KEY spelling
      # plus the key event whose action it fires (window-global)
      getter hotkey_attr : String?
      getter on_key_event : String?
      # file pickers (`<openfile>`/`<savefile>`) — the per-state button
      # texts, the pipe-separated filter globs, the dialog plumbing and
      # the class of the path label ("file-label" when not given).
      # file_multiple: `<openfile multiple>` — pick several files; the
      # bound string slot holds the newline-JOINED paths.
      getter file_choosing_text : String?
      getter file_done_text : String?
      getter file_filters : Array(String)
      getter file_label_class : String?
      getter file_default_name : String?
      getter file_directory : String?
      getter? file_multiple : Bool
      # window frame (`<window-frame>`/`<window-frame-custom>`) — the
      # style NAME (a WindowFrame::STYLE_NAMES key, interpolatable for
      # live theme switching) and the custom frame's caption-height
      # override; `<window-button type=…>` — the button name
      getter frame_style : String?
      getter frame_height : Float64?
      getter button_type : String?
      # `<window>` — the movable floating window (ctx.window): x/y
      # (default position) and width, parse-time numbers
      getter win_x : Float64
      getter win_y : Float64
      getter win_width : Float64

      @children_under : Hash(String, Array(Node))? = nil
      # Memoized Id of #path (push-дифф §8 (а)): handlers and the
      # renderer fold Id.from(path) per frame — one path-string hash
      # per node lifetime instead. Rows re-path ONCE per key change
      # (#children_under), so the memo stays valid.
      @id : Id? = nil

      def id : Id
        @id ||= Id.from(@path)
      end

      def initialize(@kind, @name, @attrs, @children, @path)
        @if_cond = @attrs["if"]?
        @unless_cond = @attrs["unless"]?
        @state_gate = @kind.state? ? @name[6..] : nil
        id = @attrs["id"]?
        @ref_name = id.try { |s| s.empty? ? nil : s }
        @panel_id = id || (@kind.central? ? "central_panel" : "bottom_panel")
        @title_attr = @attrs["title"]?
        @page_header = @attrs["header"]? != "false"
        @page_scroll = @attrs["scroll"]? != "false"
        @layout_attr = @attrs["layout"]?
        @disabled_attr = @attrs["disabled"]?
        @list_delimiter = @attrs["delimiter"]?.try { |d| d.empty? ? nil : d }
        @buttons_list = Exml.split_list(@attrs["buttons"]?,
          @list_delimiter || "|")
        @on_button = @attrs["on_button"]?
        @label_attr = @attrs["label"]?
        @hint_attr = @attrs["hint"]?
        @on_click = @attrs["on_click"]?
        @text_attr = @attrs["text"]?
        @live = @attrs["live"]? == "true"
        @base_dir = @attrs["base_dir"]?
        @bind_key = @attrs["bind"]?
        @on_change = @attrs["on_change"]?
        @slider_min = @attrs["min"]?.try(&.to_f?) || 0.0
        @slider_max = @attrs["max"]?.try(&.to_f?) || 1.0
        @focus_id = @attrs["focus_id"]?
        @editor_id = @attrs["editor_id"]?
        @rows_count = @attrs["rows"]?.try(&.to_i?) || 8
        @framed = @attrs["frame"]? != "false"
        @options_key = Exml.slot_ref?(@attrs["options"]?)
        @combo_options = @options_key ? Array(String).new
          : Exml.split_list(@attrs["options"]?, @list_delimiter || "|")
        @repeat_for = @attrs["for"]?
        @repeat_in = @attrs["in"]?
        @repeat_key = @attrs["key"]?
        @repeat_index_alias = @attrs["index"]?
        @box_row = @attrs["direction"]? == "row"
        @box_wrap = @attrs["wrap"]? != "false"
        # `<label wrap="false">` — CSS `white-space: nowrap`: the text
        # never breaks (a badge/chip keeps its single line). nil → the
        # label's default (wrap on its own line against the width).
        @label_wrap = case (w = @attrs["wrap"]?)
                      when "false", "nowrap" then false
                      when "true", "wrap"    then true
                      else                         nil
                      end
        @label_align = case (a = @attrs["align"]?)
                       when "center" then :center
                       when "right"  then :right
                       when "left"   then :left
                       else               nil
                       end
        @box_fill = Exml.parse_box_color(@attrs["fill"]?)
        # border stays a plain color — gradients are a fill concern
        @box_stroke = @attrs["border"]?.try { |b| Exml.parse_box_stroke(b) }
        @box_rounding = @attrs["rounding"]?.try(&.to_f?) || 6.0
        @box_padding = @attrs["padding"]?.try(&.to_f?)
        @box_class = @attrs["class"]?
        @box_flex = @attrs["flex"]? == "true"
        @box_justify = @attrs["justify"]?
        @box_grid = @attrs["grid"]?.try(&.to_i?) || 0
        @box_align = @attrs["align"]?
        @box_gap = @attrs["gap"]?.try(&.to_f?)
        @box_width = @attrs["width"]?
        @box_height = @attrs["height"]?
        @flex_grow = @attrs["grow"]?.try(&.to_f?) || 0.0
        @flex_shrink = @attrs["shrink"]?.try(&.to_f?) || 1.0
        @flex_basis = @attrs["basis"]?
        @flex_order = @attrs["order"]?.try(&.to_i?) || 0
        @flex_align_self = @attrs["align"]?
        @numeric = @attrs["numeric"]? == "true"
        @trim = @attrs["trim"]? == "true"
        @input_password = @attrs["password"]?
        @input_required = @attrs["required"]? == "true"
        @input_pattern = @attrs["pattern"]?.try do |p|
          begin
            Regex.new(p)
          rescue e : Regex::Error
            raise ArgumentError.new(
              %(<input pattern="#{p}"> is not a valid regex: #{e.message}))
          end
        end
        @button_type = @attrs["type"]?
        @hotkey_attr = @attrs["hotkey"]?
        @on_key_event = @attrs["on_keyup"]? || @attrs["on_keydown"]?
        @file_choosing_text = @attrs["text_choosing"]?
        @file_done_text = @attrs["text_done"]?
        @file_filters = Exml.split_list(@attrs["filters"]?, "|")
        @file_label_class = @attrs["label_class"]?
        @file_default_name = @attrs["default_name"]?
        @file_directory = @attrs["directory"]?
        @file_multiple = @attrs.has_key?("multiple")
        @frame_style = @attrs["style"]?
        @frame_height = @attrs["height"]?.try(&.to_f?)
        @button_type = @attrs["type"]?
        @win_x = @attrs["x"]?.try(&.to_f?) || 24.0
        @win_y = @attrs["y"]?.try(&.to_f?) || 24.0
        @win_width = @attrs["width"]?.try(&.to_f?) || 380.0
      end

      def container? : Bool
        CONTAINERS.includes?(@kind)
      end

      # Children re-pathed under `prefix`, memoized: repeat rows and
      # component use sites re-render every frame, and repathing per
      # frame allocated a fresh subtree per row per frame. Distinct
      # prefixes are bounded (row keys, use sites); a re-parse builds
      # fresh Nodes, so a hot-reloaded tree never sees stale caches.
      def children_under(prefix : String) : Array(Node)
        cache = (@children_under ||= {} of String => Array(Node)).not_nil!
        cache[prefix] ||= children.map { |c| Exml.repath(c, prefix) }
      end
    end

    # ── parser ─────────────────────────────────────────────────────────

    # `fill=`/`border=` color for `<box>`: #rgb / #rrggbb / #rrggbbaa,
    # or a full gradient spelling (`linear-gradient(…)`/`radial-
    # gradient(…)`, the same grammar as the ECSS `background-gradient`
    # key) — parsed once at Node build time (nil for absent or
    # malformed — the linter flags the malformed ones at validate time).
    def self.parse_box_color(s : String?) : Color32 | Gradient?
      return nil unless s
      if (g = Gradient.parse?(s))
        g
      elsif s.starts_with?('#')
        parse_hex_color(s)
      else
        nil
      end
    end

    private def self.parse_hex_color(s : String) : Color32?
      hex = s[1..]
      hex = hex.chars.map { |c| "#{c}#{c}" }.join if hex.size == 3
      return nil unless hex.size == 6 || hex.size == 8
      vals = hex.chars.map { |c| c.to_i?(16) || (return nil) }
      pair = ->(i : Int32) { vals[i] * 16 + vals[i + 1] }
      a = hex.size == 8 ? pair.call(6).to_u8 : 255u8
      Color32.new(pair.call(0).to_u8, pair.call(2).to_u8,
        pair.call(4).to_u8, a)
    end

    # `border=` is a plain color key (nil for malformed/absent).
    def self.parse_box_stroke(s : String) : Color32?
      return nil unless s.starts_with?('#')
      parse_hex_color(s)
    end

    # List-valued attributes (`options=`, `buttons=`) split on their
    # default separator `|` unless the element carries `delimiter="…"`
    # (any string, a comma or space included); blank items drop out
    # either way.
    def self.split_list(s : String?, delim : String) : Array(String)
      return [] of String unless s
      s.split(delim).map(&.strip).reject(&.empty?)
    end

    # The {name} placeholder regex — the SAME literal #interpolate
    # and the subtree-key fold walk; name extraction must never
    # diverge from resolution (the linter scans with it too).
    INTERP_NAME = /\{([a-zA-Z_][\w.]*)\}/

    # An options= value of the single-slot form "{name}" — the
    # desugared `:options="name"` — BINDS a list slot (rt.lists)
    # instead of splitting a literal; nil for plain literal lists.
    def self.slot_ref?(s : String?) : String?
      return nil unless s
      return nil unless s.starts_with?('{') && s.ends_with?('}')
      inner = s[1..-2]
      inner.matches?(/^[a-zA-Z_][a-zA-Z0-9_.]*$/) ? inner : nil
    end

    # ── codegen (plans/NativeHTML.md §6, Route A) ──────────────────────
    #
    # Serialize a Document as Crystal source — the literal
    # `Array(Node)` tree the parser would have built, one renderer for
    # both. Only the five constructor arguments are emitted (kind,
    # name, attrs, children, path); every flattened field re-derives
    # inside `Node#initialize`, so the generated literals can never
    # drift from the parser. `egui-gen` (scripts/egui_gen.cr) wraps
    # this as a build step.

    def self.emit_crystal(doc : Document, source : String? = nil,
                          module_name : String = "EguiGen") : String
      src = source || doc.path || "markup"
      String.build do |io|
        io << "# Generated by egui-gen from " << src
        io << " — DO NOT EDIT; regenerate instead:\n"
        io << "#   crystal run scripts/egui_gen.cr -- " << src
        io << " <this file>\n"
        io << "# The literal Node tree of the parser's output — the XML\n"
        io << "# parse disappears from runtime (one renderer, two\n"
        io << "# declaration front-ends; plans/NativeHTML.md §6).\n"
        io << "module " << module_name << "\n"
        io << "  SOURCE = " << src.inspect << "\n"
        io << "  DOCUMENT = begin\n"
        io << "    pages = " << emit_nodes(doc.pages, 2) << "\n"
        if doc.partials.empty?
          io << "    partials = {} of String => Egui::Exml::Node\n"
        else
          io << "    partials = {\n"
          doc.partials.each do |name, node|
            io << "      " << name.inspect << " => " \
              << emit_node(node, 3) << ",\n"
          end
          io << "    } of String => Egui::Exml::Node\n"
        end
        # inline <layout id> wrappers ride along like partials — the
        # generated document resolves `layout="…"` names without a
        # file. (Layout FILES still need the runtime tree: they load
        # through Assets at render time.) The inline <style> CSS rides
        # along as a string literal — Document parses it exactly like
        # the runtime parser does.
        args = ["pages", "partials"]
        unless doc.layouts.empty?
          io << "    layouts = {\n"
          doc.layouts.each do |name, node|
            io << "      " << name.inspect << " => " \
              << emit_node(node, 3) << ",\n"
          end
          io << "    } of String => Egui::Exml::Node\n"
          args << "layouts"
        end
        unless doc.style_text.empty?
          args << "style_text: " << doc.style_text.inspect
        end
        io << "    Egui::Exml::Document.new(" << args.join(", ") << ")\n"
        io << "  end\n\n"
        io << "  def self.document : Egui::Exml::Document\n"
        io << "    DOCUMENT\n"
        io << "  end\n"
        io << "end\n"
      end
    end

    def self.emit_nodes(nodes : Array(Node), indent : Int32) : String
      return "[] of Egui::Exml::Node" if nodes.empty?
      String.build do |io|
        io << "[\n"
        nodes.each { |n| io << emit_node(n, indent + 1) << ",\n" }
        io << ("  " * indent) << "] of Egui::Exml::Node"
      end
    end

    def self.emit_node(node : Node, indent : Int32) : String
      ind = "  " * indent
      String.build do |io|
        io << ind << "Egui::Exml::Node.new(\n"
        io << ind << "  Egui::Exml::Kind::" << node.kind << ",\n"
        io << ind << "  " << node.name.inspect << ",\n"
        io << ind << "  " << emit_attrs(node.attrs) << ",\n"
        if node.children.empty?
          io << ind << "  [] of Egui::Exml::Node,\n"
        else
          io << ind << "  [\n"
          node.children.each do |c|
            io << emit_node(c, indent + 2) << ",\n"
          end
          io << ind << "  ] of Egui::Exml::Node,\n"
        end
        io << ind << "  " << node.path.inspect << ")"
      end
    end

    private def self.emit_attrs(attrs : Hash(String, String)) : String
      return "{} of String => String" if attrs.empty?
      String.build do |io|
        io << "{\n"
        attrs.each do |k, v|
          io << "  " << k.inspect << " => " << v.inspect << ",\n"
        end
        io << "  } of String => String"
      end
    end

    # Parses markup into a Document. Lenient like the ECSS parser: a
    # half-typed live-edited file costs a STDERR warning and a skipped
    # piece, never a crash. Top level is `<page>`/`<modal>` elements
    # (optionally wrapped in one grouping element, e.g. `<exml>`).
    def self.parse(text : String) : Document
      root_children = parse_tags(text)

      # unwrap a single grouping element (<exml>…</exml>) — a single
      # <layout> root is NOT a grouping wrapper: it is the layout
      # itself (a layout FILE's root)
      if root_children.size == 1 && !root_children[0].kind.page? &&
         !root_children[0].kind.modal? && !root_children[0].kind.layout?
        root_children = root_children[0].children
      end

      # Partials: top-level <partial id="…"> definitions — templates,
      # never rendered where defined. Layouts: top-level <layout id="…">
      # wrappers (the Rails layout, referenced by <page layout="…> /
      # PageController#layout — see Document#layouts). Everything else
      # top-level must be a page/modal.
      partials = {} of String => Node
      pages = [] of Node
      layouts = {} of String => Node
      # The document's inline <style> blocks, concatenated in document
      # order (top-level and nested alike — HTML lets <style> sit in
      # head or body; exml has neither, so any depth works).
      style_io = String::Builder.new
      root_children.each do |top|
        if top.kind.partial?
          if (pid = top.attrs["id"]?)
            partials[pid] = top
          else
            STDERR.puts "exml: <partial> without id — ignored"
          end
        elsif top.kind.layout?
          # id names an INLINE layout (same-document reference); a
          # layout FILE's single root may omit it — the file's first
          # layout is used regardless of its key.
          layouts[top.attrs["id"]? || ""] = top
        elsif top.kind.style?
          style_io << (top.attrs["text"]? || "") << "\n\n"
        elsif top.kind.page? || top.kind.modal?
          pages << top
        else
          STDERR.puts "exml: top-level <#{top.name}> ignored" \
                      " (only page/modal/partial/layout/style allowed)"
        end
      end

      # Lift <style> nodes out of the trees BEFORE the partial splice:
      # a style inside a partial applies once document-wide, not per
      # use site (CSS semantics — styles are not scoped to markup).
      # Layout trees get the same treatment (a layout is markup too).
      pages.each { |p| strip_styles(p.children, style_io) }
      partials.each_value { |pt| strip_styles(pt.children, style_io) }
      layouts.each_value { |l| strip_styles(l.children, style_io) }

      # <use partial="…"> → splice the partial's children here, re-pathed
      # under the use site (two uses of one partial → independent widget
      # ids → independent state). Cycles are detected statically: the
      # expansion stack holds the partials currently being expanded.
      pages.each { |p| expand(p, partials, [] of String) }
      layouts.each_value { |l| expand(l, partials, [] of String) }

      # .strip: an empty <style/> block contributes nothing (the
      # "\n\n" separators never reach an empty document)
      Document.new(pages, partials, layouts, style_text: style_io.to_s.strip)
    end

    # Collect <style> node text in document order, removing the nodes
    # from the tree — parse-time only like <partial>/<use>, the renderer
    # never sees one (a leftover in a fragment renders nothing).
    private def self.strip_styles(nodes : Array(Node), io : IO) : Nil
      i = 0
      while i < nodes.size
        child = nodes[i]
        if child.kind.style?
          io << (child.attrs["text"]? || "") << "\n\n"
          nodes.delete_at(i)
          next
        end
        strip_styles(child.children, io)
        i += 1
      end
    end

    # Recursively replace <use> nodes in `node.children` with the
    # referenced partial's (already expanded) children. Warn-once per
    # problem name: a missing partial and a cycle both drop the branch.
    private def self.expand(node : Node, partials : Hash(String, Node),
                            stack : Array(String)) : Nil
      replaced = [] of Node
      node.children.each do |child|
        if child.kind.use?
          pid = child.attrs["partial"]?
          if !pid
            STDERR.puts "exml: <use> without partial= — dropped"
          elsif (partial = partials[pid]?).nil?
            STDERR.puts "exml: <use partial=\"#{pid}\"> — no such partial, dropped"
          elsif stack.includes?(pid)
            STDERR.puts "exml: partial \"#{pid}\" uses itself" \
                        " (#{(stack + [pid]).join(" → ")}) — branch dropped"
          else
            stack.push(pid)
            expand(partial, partials, stack)
            stack.pop
            partial.children.each do |spliced|
              replaced << repath(spliced, child.path)
            end
          end
        else
          expand(child, partials, stack)
          replaced << child
        end
      end
      node.children.replace(replaced)
    end

    # Deep-copy a spliced subtree under a new path prefix: fresh Nodes
    # (fresh ids — widget state must not leak between use sites), same
    # attrs/children structure. The SAME prefix goes to every node —
    # each node's original path is already unique inside the partial,
    # prefix + original path is the re-rooted identity.
    def self.repath(node : Node, prefix : String) : Node
      Node.new(node.kind, node.name, node.attrs,
        node.children.map { |c| repath(c, prefix) },
        "#{prefix}#{node.path}")
    end

    # An attribute NAME: the canonical `[a-z_][a-z0-9_]*` (HTML rules)
    # widened with the Vue directive spellings — `v-if`,
    # `v-model.number`, `v-bind:title`, `v-on:click`, `:title`, `@click`
    # (plans/vue-aliases.md). They desugar at parse (`desugar_vue_*`
    # below); the renderer, the linter and the codegen never see one.
    ATTR_NAME = /(?:v-[a-zA-Z][a-zA-Z-]*(?:[:.][a-zA-Z_][a-zA-Z0-9_.-]*)?|[@:]?[a-zA-Z_][a-zA-Z0-9_.-]*)/

    # The tag-attr regexes, hoisted: an interpolated regex literal
    # (`/#{ATTR_NAME}…`) constructs a fresh Regex — a PCRE2 JIT
    # compile — on EVERY evaluation, and per tag that dwarfed the
    # scan itself. ATTR_NAME holds only non-capturing groups, so the
    # outer parens stay m[1].
    ATTR_VALUE_RE = Regex.new("(#{ATTR_NAME.source})\\s*=\\s*\"([^\"]*)\"")
    STRIP_ATTR_RE = Regex.new("\\s*(#{ATTR_NAME.source})\\s*=\\s*\"[^\"]*\"")

    # `<name key="value" …>` → {downcased name, attrs, junk tail}.
    # Entity escapes are resolved in attribute values. The junk tail —
    # whatever the attr regexes could not consume — comes back for
    # path-aware diagnostics (quote hygiene, see the caller).
    private def self.parse_tag(inner : String)
      parts = inner.split(/\s+/, 2)
      name = parts[0]?.try(&.downcase)
      return {nil, nil, nil} unless name
      attrs = {} of String => String
      stray : String? = nil
      if rest = parts[1]?
        # Attribute names: ATTR_NAME (canonical HTML names — `c1=`/
        # `s20=` are valid; a digit-less class silently dropped them as
        # "junk" — plus the Vue directive spellings). The valueless
        # boolean attributes of the subset — `v-else`, `multiple` on
        # <openfile> — are picked out of the remainder below.
        rest.scan(ATTR_VALUE_RE) do |m|
          attrs[m[1].downcase] = unescape(m[2])
        end
        stray = rest.gsub(STRIP_ATTR_RE, "").strip
        if stray =~ /\bv-else\b/
          attrs["v-else"] = "true"
          stray = stray.gsub(/\bv-else\b/, "").strip
        end
        if stray =~ /\bmultiple\b/
          attrs["multiple"] = "true"
          stray = stray.gsub(/\bmultiple\b/, "").strip
        end
        # Bare `disabled` on a page/modal — HTML's boolean attribute
        # spelling (`<page id="x" disabled>`), the valueless twin of
        # disabled="true".
        if %w(page modal).includes?(name) && stray =~ /\bdisabled\b/
          attrs["disabled"] = "true"
          stray = stray.gsub(/\bdisabled\b/, "").strip
        end
        unless stray.empty?
          STDERR.puts "exml: junk in <#{name}> tag: #{stray}"
        end
      end
      {name, attrs, stray}
    end

    # ── Vue directive aliases (plans/vue-aliases.md) ──────────────────
    #
    # The Vue WRITING of directives, desugared to canonical form while
    # parsing: after desugar the tree IS canonical, so `validate`,
    # codegen and hot reload never notice an alias. The formula is
    # "Vue's form, our values" — a directive's value is a bare
    # slot/action/field name, never a JS expression; an expression
    # value warns (collected in `warnings`) instead of failing
    # silently. Canonical spellings stay valid forever — the aliases
    # are purely additive.

    # Parse-time desugar diagnostics (also printed to STDERR); cleared
    # at every parse. Tooling reads this, specs assert on it.
    class_property warnings = [] of String

    private def self.vue_warn(msg : String) : Nil
      warnings << msg
      STDERR.puts "exml: #{msg}"
    end

    private def self.expr_warn(path : String, key : String,
                               value : String) : Nil
      vue_warn(%(#{path}: #{key}="#{value}" — expressions are not) \
               %( supported; publish a slot and use its name))
    end

    # A bare slot/action reference — `name`, `doc.field`, optionally
    # wrapped in `{}` (the canonical if= spelling). Anything else
    # (spaces, operators, calls) is a JS expression — out of subset.
    private def self.bare_ref?(value : String) : Bool
      v = value.starts_with?('{') && value.ends_with?('}') ? value[1..-2] : value
      !v.empty? && v.matches?(/^[a-zA-Z_][a-zA-Z0-9_.]*$/)
    end

    # Quick gate: only Vue-prefixed keys (and `ref`, the one bare-name
    # alias) need the desugar scan — canonical documents skip it
    # entirely.
    private def self.vue_attrs?(attrs : Hash(String, String)) : Bool
      attrs.keys.any? { |k|
        k.starts_with?("v-") || k.starts_with?(':') ||
          k.starts_with?('@') || k == "ref"
      }
    end

    # Per-tag attribute desugar, right after the path is known
    # (diagnostics carry it). `v-for`/`v-else` survive for the tree
    # pass (`desugar_vue_tree`).
    private def self.desugar_vue_attrs(attrs : Hash(String, String),
                                       path : String) : Nil
      renames = [] of Tuple(String, String, String) # old, new, value
      drops = [] of String

      attrs.each do |key, value|
        case key
        when "v-if", "v-show"
          # v-show ≡ if=: rendering is skipped but widget memory lives
          # on by Id-path — Vue's display:none semantics, state kept
          expr_warn(path, key, value) unless bare_ref?(value)
          renames << {key, "if", value}
        when "v-model"
          expr_warn(path, key, value) unless bare_ref?(value)
          renames << {key, "bind", value}
        when "ref"
          # Vue's template-ref IS the ref registry (`renderer.ref`) —
          # the same thing `id=` feeds; a real id= wins
          if attrs.has_key?("id")
            vue_warn(%(#{path}: ref="#{value}" — id= is already set;) \
                     %( ref dropped))
            drops << key
          else
            renames << {key, "id", value}
          end
        when "v-text"
          expr_warn(path, key, value) unless bare_ref?(value)
          renames << {key, "text",
                      value.includes?('{') ? value : "{#{value}}"}
        when .starts_with?("v-model.")
          expr_warn(path, key, value) unless bare_ref?(value)
          # v-model modifiers (plans/vue-aliases2.md): `.number` binds
          # the FLOAT slot, `.trim` strips the write-back — the rest
          # (`.lazy` above all: on_change is already event-shaped)
          # warn + drop
          renames << {key, "bind", value}
          key[8..].split('.').each do |mod|
            case mod
            when "number" then renames << {key, "numeric", "true"}
            when "trim"   then renames << {key, "trim", "true"}
            when "lazy"
              vue_warn(%(#{path}: #{key} — .lazy is not in the subset) \
                       %( (on_change already fires on commit); dropped))
            else
              vue_warn(%(#{path}: #{key} — v-model modifiers are not) \
                       %( in the subset; dropped))
            end
          end
        when "v-bind"
          # Bare `v-bind="settings"` (no `:`-argument): the dict
          # slot's fields spread as use-site props (plans/
          # vue-aliases2.md §7) — canonical `props=`, resolved at
          # seed time against the ENCLOSING store
          expr_warn(path, key, value) unless bare_ref?(value)
          renames << {key, "props", value}
        when "v-for", "v-else"
          # consumed by the tree pass below
        else
          if key.starts_with?(':') || key.starts_with?("v-bind:")
            prop = key.starts_with?(':') ? key[1..] : key[7..]
            if prop.empty?
              drops << key
            elsif prop == "key" && attrs.has_key?("v-for")
              # v-for's :key names the row FIELD to key on — the
              # `<var>.` prefix is the row variable, dropped
              if (dot = value.index('.'))
                renames << {key, "key", value[(dot + 1)..]}
              else
                vue_warn(%(#{path}: :key="#{value}" — expected) \
                         %( "<var>.<field>", the field being the row key))
                drops << key
              end
            elsif value.to_f? || %w(true false).includes?(value)
              vue_warn(%(#{path}: #{key}="#{value}" — a literal; write) \
                       %( #{prop}="#{value}" directly))
              renames << {key, prop, value}
            elsif bare_ref?(value)
              renames << {key, prop, "{#{value}}"}
            else
              expr_warn(path, key, value)
              drops << key
            end
          elsif key.starts_with?('@') || key.starts_with?("v-on:")
            event = key.starts_with?('@') ? key[1..] : key[5..]
            parts = event.split('.')
            base = parts[0]
            mods = parts[1..]
            expr_warn(path, key, value) unless bare_ref?(value)
            if mods.empty?
              renames << {key, "on_#{base}", value} unless base.empty?
            elsif {"keyup", "keydown"}.includes?(base) &&
                  (hk = Hotkey.parse?(mods.join('+')))
              # Key events' dotted suffix is the KEY (a `Hotkey`
              # spelling — `@keyup.enter`, `@keyup.ctrl.enter`): the
              # key fires the action WINDOW-globally, no focus needed
              renames << {key, "hotkey", mods.join('+')}
              renames << {key, "on_#{base}", value}
            else
              vue_warn(%(#{path}: #{key} — event modifiers are not in) \
                       %( the subset; using the bare "#{base}" event))
              renames << {key, "on_#{base}", value} unless base.empty?
            end
          elsif key.starts_with?("v-")
            vue_warn(%(#{path}: #{key} is not in the Vue subset) \
                     %( (SPEC.md §7) — dropped))
            drops << key
          end
        end
      end

      drops.each { |k| attrs.delete(k) }
      renames.each do |old, neu, v|
        attrs.delete(old)
        attrs[neu] = v
      end
    end

    # The second alias half — a parse-time tree rewrite (the precedent
    # is `expand`/`repath`): `v-else` mirrors the previous sibling's
    # `if=`/`unless=`, and `v-for` replaces the node with a synthesized
    # `<repeat>` wrapper taking the node's path. Canonical documents
    # pass through untouched. Rewrites REBUILD nodes (flattened fields
    # are set in `Node#initialize` — mutating attrs afterwards would
    # leave them stale). Runs before partial expansion: v-for on `<use>`
    # is not in the subset (warn + the bare element survives).
    private def self.desugar_vue_tree(nodes : Array(Node)) : Nil
      nodes.each { |n| desugar_vue_tree(n.children) }

      nodes.each_with_index do |node, i|
        next unless node.attrs.has_key?("v-else")
        attrs = node.attrs.dup
        attrs.delete("v-else")
        prev = i > 0 ? nodes[i - 1] : nil
        if (cond = prev.try &.if_cond)
          attrs["unless"] = cond
        elsif (cond = prev.try &.unless_cond)
          attrs["if"] = cond
        else
          vue_warn(%(#{node.path}: v-else without a preceding if=/) \
                   %(unless= sibling — dropped))
        end
        nodes[i] = Node.new(node.kind, node.name, attrs,
          node.children, node.path)
      end

      nodes.each_with_index do |node, i|
        next unless node.attrs.has_key?("v-for")
        nodes[i] = wrap_v_for(node)
      end

      # Last pass: `<template>` — a parse-time GROUP wrapper (Vue's):
      # no node of its own, children splice into the parent in place.
      # A group `if=`/`unless=` (v-if/v-else on the template) is
      # copied onto every child — each gate is independent, `visible?`
      # already checks both. Children KEEP their parsed paths (the
      # template's path segment namespaces them), so splicing never
      # collides with a same-named sibling and no path shifts.
      spliced = [] of Node
      nodes.each do |node|
        if node.kind.template?
          node.children.each { |c| spliced << copy_group_gate(node, c) }
        else
          spliced << node
        end
      end
      nodes.replace(spliced)
    end

    # Copy a `<template>` group's if=/unless= gate onto one child. A
    # child's OWN gate of the same kind wins (the AND of two slots is
    # an expression — not expressible; warned, the plan's "no
    # half-properties" rule).
    private def self.copy_group_gate(group : Node, child : Node) : Node
      return child if group.if_cond.nil? && group.unless_cond.nil?
      attrs = child.attrs.dup
      if (cond = group.if_cond)
        if attrs.has_key?("if")
          vue_warn(%(#{child.path}: if= on a child of a gated) \
                   %( <template> — a combined condition is not in the) \
                   %( subset; the child's own if= wins))
        else
          attrs["if"] = cond
        end
      end
      if (cond = group.unless_cond)
        if attrs.has_key?("unless")
          vue_warn(%(#{child.path}: unless= on a child of a gated) \
                   %( <template> — a combined condition is not in the) \
                   %( subset; the child's own unless= wins))
        else
          attrs["unless"] = cond
        end
      end
      Node.new(child.kind, child.name, attrs, child.children, child.path)
    end

    # `item in items` / `(item, i) in items` — bare names only.
    V_FOR_RE = /\A(?:\(\s*([a-zA-Z_]\w*)\s*,\s*([a-zA-Z_]\w*)\s*\)|([a-zA-Z_]\w*))\s+in\s+([a-zA-Z_]\w*)\z/

    # `<row v-for="doc in docs" :key="doc.name">…</row>` →
    # `<repeat for="doc" in="docs" key="name"><row>…</row></repeat>`.
    # The wrapper takes the original node's path (widget ids of a
    # document BORN in v-for syntax are stable; rewriting an existing
    # canonical document shifts paths one level — a documented caveat,
    # not a migration). The `(item, i)` spelling exposes the row index
    # as `{i}` next to `{_i}` (the `index=` wrapper attr).
    #
    # `<template v-for>` — the Vue list pattern: the GROUP repeats,
    # so EVERY template child rides the wrapper (each keeping its own
    # parsed path, already namespaced under the template). Other
    # template attrs are group-level only and drop with the wrapper.
    private def self.wrap_v_for(node : Node) : Node
      spec = node.attrs["v-for"].not_nil!
      unless m = spec.match(V_FOR_RE)
        vue_warn(%(#{node.path}: v-for="#{spec}" — expected `item in) \
                 %( list` or `(item, i) in list`))
        return rebuild_without(node, "v-for")
      end
      if node.kind.use? || node.kind.partial?
        vue_warn(%(#{node.path}: v-for on <#{node.name}> is not) \
                 %( supported — wrap a <repeat> manually))
        return rebuild_without(node, "v-for")
      end

      wrap_attrs = {"for" => (m[1]? || m[3]? || "item"),
                    "in" => (m[4]? || "")} of String => String
      if (key = node.attrs["key"]?)
        wrap_attrs["key"] = key
      end
      if (index_alias = m[2]?)
        wrap_attrs["index"] = index_alias
      end

      if node.kind.template?
        children = node.children.map { |c| copy_group_gate(node, c) }
        Node.new(Kind::Repeat, "repeat", wrap_attrs, children, node.path)
      else
        child_attrs = node.attrs.dup
        child_attrs.delete("v-for")
        child_attrs.delete("key")
        child = Node.new(node.kind, node.name, child_attrs, node.children,
          "#{node.path}/#{node.name}[0]")
        Node.new(Kind::Repeat, "repeat", wrap_attrs, [child], node.path)
      end
    end

    private def self.rebuild_without(node : Node, attr : String) : Node
      attrs = node.attrs.dup
      attrs.delete(attr)
      Node.new(node.kind, node.name, attrs, node.children, node.path)
    end

    private def self.unescape(s : String) : String
      s.gsub("&lt;", "<").gsub("&gt;", ">").gsub("&quot;", "\"")
        .gsub("&apos;", "'").gsub("&amp;", "&")
    end

    # The tag loop shared by `parse` and `parse_fragment`: returns the
    # top-level nodes. Virtual root tuple: {tag, attrs, children-sink,
    # path-prefix}; never popped empty. The prefix accumulates from the
    # root so every node's path is GLOBALLY unique — two buttons in two
    # rows must never share an egui Id (DuplicateWidgetIdError).
    #
    # The scan is BYTE-based on purpose: String's char-indexed API
    # (char_at/index/[]) hides an O(position) walk per call on
    # multibyte strings — with any non-ASCII text (Russian labels)
    # this loop went quadratic and a 27 KB document parsed in
    # ~200 ms release / ~1.4 s dev. UTF-8 can never collide with the
    # delimiters: multibyte sequences are bytes >= 0x80, '<'/'>'/'"'
    # are ASCII.
    def self.parse_tags(text : String) : Array(Node)
      warnings.clear
      # strip comments and processing instructions up front
      text = text.gsub(/<!--.*?-->/m, "").gsub(/<\?.*?\?>/m, "")

      bytes = text.to_unsafe
      bytesize = text.bytesize

      root_children = [] of Node
      stack = [{ "", {} of String => String, root_children, "" }] of
        {String, Hash(String, String), Array(Node), String}

      pos = 0
      while pos < bytesize
        lt = index_byte(bytes, bytesize, 0x3C_u8, pos) || break
        gt = index_tag_end(bytes, bytesize, lt)
        unless gt
          STDERR.puts "exml: unterminated tag at byte #{lt} — rest skipped"
          break
        end
        attach_text_segment(stack, text, pos, lt)
        inner = text.byte_slice(lt + 1, gt - lt - 1)
        pos = gt + 1
        next if inner.empty?

        if inner.starts_with?('/')
          name = inner[1..].strip.downcase
          if stack.size == 1
            STDERR.puts "exml: closing </#{name}> without an open element"
          else
            STDERR.puts "exml: </#{name}> closes <#{stack.last[0]}> — tolerated" \
              if stack.last[0] != name
            open = stack.pop
            attach(stack, open)
          end
        else
          self_close = inner.ends_with?('/')
          inner = inner.rchop if self_close
          name, attrs, junk = parse_tag(inner)
          next unless name
          # The child's path: parent prefix + this element's position
          # (children attach at close, so the sink's size IS this
          # child's index) + an explicit id tag when present (`ref=`
          # too — it renames to id= in the desugar right below).
          parent = stack.last
          id_tag = attrs.not_nil!["id"]? || attrs.not_nil!["ref"]?
          path = "#{parent[3]}/#{name}[#{parent[2].size}]" \
                 "#{id_tag ? ":#{id_tag}" : ""}"
          # Quote hygiene (velour-components.md, этап 0): quotes in the
          # unconsumed tail mean an unbalanced quote cut an attribute
          # value short — a parse-time error, not a silent prefix.
          if (j = junk) && j.includes?('"')
            vue_warn(%(#{path}: junk "#{j}" in <#{name}> — an unbalanced ) \
                     %(quote in an attribute value?))
          end
          desugar_vue_attrs(attrs.not_nil!, path) if vue_attrs?(attrs.not_nil!)
          # <style> is a RAW-TEXT element (the HTML convention): its
          # content is CSS scanned to the matching </style> — never
          # tag-parsed, never entity-unescaped (a selector's `>`, a
          # comment's `//` are just text). The content rides the node
          # as the "text" attr; Exml.parse lifts it into
          # Document#style_text and the node leaves the tree.
          if name == "style"
            if self_close
              attach(stack, {name, attrs.not_nil!, [] of Node, path})
              next
            end
            if (close_lt = index_style_close(bytes, bytesize, pos))
              close_gt = index_byte(bytes, bytesize, 0x3E_u8, close_lt)
              attrs.not_nil!["text"] = text.byte_slice(pos, close_lt - pos)
              pos = close_gt ? {close_gt + 1, bytesize}.min : bytesize
            else
              STDERR.puts "exml: unterminated <style> at #{path} — " \
                          "content runs to EOF"
              attrs.not_nil!["text"] = text.byte_slice(pos, bytesize - pos)
              pos = bytesize
            end
            attach(stack, {name, attrs.not_nil!, [] of Node, path})
            next
          end
          if self_close
            attach(stack, {name, attrs.not_nil!, [] of Node, path})
          else
            stack << {name, attrs.not_nil!, [] of Node, path}
          end
        end
      end

      attach_text_segment(stack, text, pos, bytesize)
      unless stack.size == 1
        STDERR.puts "exml: unclosed <#{stack.last[0]}> at EOF — dropped"
      end
      desugar_vue_tree(root_children)
      root_children
    end

    # Bare text between tags becomes a `#text` node (Kind::Label, the
    # text in the "text" attr) attached to the innermost open element —
    # HTML fragments (`<p>hello <strong>bold</strong></p>`) carry their
    # prose this way, and a custom handler reads it as inline content.
    # Whitespace-only segments are dropped: markup files keep their
    # pretty-printing without junk label nodes.
    private def self.attach_text_segment(stack, text : String,
                                         from : Int32, to : Int32) : Nil
      seg = text.byte_slice(from, to - from)
      return if seg.each_byte.all? { |b| b.in?(0x20_u8, 0x09_u8, 0x0A_u8, 0x0D_u8) }
      parent = stack.last
      parent[2] << Node.new(Kind::Label, "#text",
        {"text" => unescape(seg)}, [] of Node,
        "#{parent[3]}/#text[#{parent[2].size}]")
    end

    # First occurrence of `needle` at or after `from` (nil = absent) —
    # a plain byte scan so the tag loop stays linear in file size.
    private def self.index_byte(bytes : UInt8*, bytesize : Int32,
                                needle : UInt8, from : Int32) : Int32?
      i = from
      while i < bytesize
        return i if bytes[i] == needle
        i += 1
      end
      nil
    end

    # The '>' closing a tag, skipping quoted attribute values — an
    # attribute may legally hold '>' (`v-if="count > 0"`, text="a > b")
    # and the naive first-'>' scan split the tag there, cascading junk
    # warnings and a broken tree. nil = unterminated. Byte-based like
    # the rest of the scan (see parse_tags).
    private def self.index_tag_end(bytes : UInt8*, bytesize : Int32,
                                   lt : Int32) : Int32?
      in_quote = false
      i = lt + 1
      while i < bytesize
        c = bytes[i]
        if in_quote
          in_quote = false if c == 0x22_u8 # '"'
        elsif c == 0x22_u8
          in_quote = true
        elsif c == 0x3E_u8 # '>'
          return i
        end
        i += 1
      end
      nil
    end

    # The '</style' closing a raw-text <style> element — the HTML
    # raw-text scan, case-insensitive on the name; nil when the element
    # runs to EOF. Byte-based like the rest of the scan.
    STYLE_NAME_BYTES = {0x73_u8, 0x74_u8, 0x79_u8, 0x6C_u8, 0x65_u8} # "style"

    private def self.index_style_close(bytes : UInt8*, bytesize : Int32,
                                       from : Int32) : Int32?
      i = from
      while i + 7 <= bytesize
        if bytes[i] == 0x3C_u8 && bytes[i + 1] == 0x2F_u8 # "</"
          match = true
          STYLE_NAME_BYTES.each_with_index do |b, k|
            match = false if (bytes[i + 2 + k] | 0x20_u8) != b
          end
          return i if match
        end
        i += 1
      end
      nil
    end

    # A fragment: top-level WIDGETS, no page/modal wrapper — what a
    # Component's `template` is. No partial expansion (partials belong
    # to a Document; a component template is self-contained).
    def self.parse_fragment(text : String) : Array(Node)
      nodes = parse_tags(text)
      # <style> is document-level (Document#style_text): a style inside
      # a component template has no document to ride on — warn and
      # drop instead of silently rendering nothing.
      if nodes.any? { |n| fragment_has_style?(n) }
        STDERR.puts "exml: <style> in a fragment is ignored — document " \
                    "styles belong in the Document"
        nodes.map { |n| strip_fragment_style(n) }
      else
        nodes
      end
    end

    private def self.fragment_has_style?(node : Node) : Bool
      return true if node.kind.style?
      node.children.any? { |c| fragment_has_style?(c) }
    end

    private def self.strip_fragment_style(node : Node) : Node
      # the caller re-maps top-level nodes; a nested <style> is
      # replaced by an empty column so nothing renders
      return Node.new(Kind::Column, "column", {} of String => String,
        [] of Node, node.path) if node.kind.style?
      Node.new(node.kind, node.name, node.attrs,
        node.children.map { |c| strip_fragment_style(c) }, node.path)
    end

    # Turn a popped open-tag tuple into a Node attached to the parent.
    # Unknown names become Kind::Custom WITHOUT a warning — the app may
    # well have a handler registered (Renderer#on); the warn-once moves
    # to render time, where a handler is actually missing.
    private def self.attach(stack, open)
      name, attrs, children, path = open
      if name.starts_with?("state-") && !STATE_WORDS.includes?(name[6..])
        raise %(exml: <#{name}> at #{path} — unknown state branch) \
              %( (known: #{STATE_WORDS.join(", ")}) — fix the typo)
      end
      kind = KIND_BY_NAME[name]? || Kind::Custom
      stack.last[2] << Node.new(kind, name, attrs, children, path)
    end

    # ── scoped classes (velour-components.md, этап 5) ──────────────────
    #
    # Prefix every literal class token of a Component template with
    # the element name (`card` → `counter__card`) — Vue-scoped
    # semantics: template classes cannot collide with, or be matched
    # by, the app's same-named global rules. Tokens with {…} come from
    # the store (app-side names) and stay unprefixed.
    def self.scope_classes(nodes : Array(Node), prefix : String) : Array(Node)
      nodes.map { |n| scope_classes_node(n, prefix) }
    end

    private def self.scope_classes_node(node : Node,
                                        prefix : String) : Node
      attrs = node.attrs
      if cls = attrs["class"]?
        # literal tokens get the prefix; {…} store-driven tokens are
        # app-side names and stay as-is
        attrs = attrs.dup
        attrs["class"] = cls.split.map do |t|
          t.includes?('{') ? t : "#{prefix}__#{t}"
        end.join(" ")
      end
      Node.new(node.kind, node.name, attrs,
        node.children.map { |c| scope_classes_node(c, prefix) }, node.path)
    end

    # ── document ───────────────────────────────────────────────────────

    # The parsed top-level pages plus the file it all came from.
    # `#reload_if_changed` stats that file (mtime) and re-parses on an
    # external edit — hot reload, the ECSS session pattern.
    class Document
      getter pages : Array(Node)
      getter partials : Hash(String, Node)
      # Top-level <layout id="…"> wrappers (the Rails layout: markup that
      # AROUND a page's content, <yield/> marking the content hole).
      # Keyed by id; a layout FILE's single root may be id-less ("" key)
      # — the file's first layout is what a name resolves to there.
      getter layouts : Hash(String, Node)
      getter path : String?
      # Bumps on every hot-reload (#reload_if_changed) — the subtree-key
      # memoization folds it, so re-parsed markup can never be served
      # from a stale memo (paths repeat across reloads).
      getter version : UInt64 = 0u64
      # The document's inline CSS — every <style> block concatenated in
      # document order, raw text. The renderer applies it to the
      # stylesheet on the first frame and re-applies on hot reload
      # (Renderer#apply_doc_styles).
      getter style_text : String
      # style_text parsed ONCE at load — the same lenient grammar the
      # .ecss files speak (Egui::Ecss::Doc: class/state rules, @media,
      # @keyframes, #id element overrides). nil when the document has
      # no styles.
      getter style_doc : Ecss::Doc?
      @mtime : Time? = nil

      def initialize(@pages, @partials = {} of String => Node,
                     @layouts = {} of String => Node,
                     @path : String? = nil, style_text : String = "")
        @style_text = style_text
        @style_doc = style_text.empty? ? nil : Ecss::Doc.parse(style_text)
        @mtime = stat_mtime
      end

      def self.parse(text : String) : Document
        Exml.parse(text)
      end

      def self.load(path : String) : Document
        # disk first (live edits), then the compile-time embedded copy
        # (Egui::Assets.embed — release builds without a file tree)
        text = Assets.read?(path)
        unless text
          STDERR.puts "exml: cannot read #{path}: not on disk, not embedded (see Egui::Assets.embed)"
          return Document.new([] of Node, path: path)
        end
        doc = Exml.parse(text)
        doc.path = path
        doc
      rescue e : IO::Error | File::Error
        STDERR.puts "exml: cannot read #{path}: #{e.message}"
        Document.new([] of Node, path: path)
      end

      # The hybrid front-end (plans/NativeHTML.md §6): one renderer,
      # three declaration sources —
      #   1. the live file at `path` when it exists (dev: hot-reload
      #      through #reload_if_changed);
      #   2. the generated literals (`generated` — the module egui-gen
      #      emits; release: no XML parse at first frame);
      #   3. neither (standalone): #load reports the missing file and
      #      yields the empty document.
      def self.hybrid(path : String,
                      generated : (-> Document)? = nil) : Document
        return load(path) if File.file?(path)
        if (gen = generated.try(&.call))
          return gen
        end
        load(path)
      end

      # True when the file was re-parsed (its mtime moved). Missing
      # files just report false — the pages stay as parsed. A layout
      # file has no pages, so the emptiness guard counts layouts too.
      def reload_if_changed : Bool
        return false unless path = @path
        mtime = stat_mtime
        return false unless mtime && mtime != @mtime
        fresh = Document.load(path)
        return false if fresh.pages.empty? && fresh.layouts.empty?
        @pages = fresh.pages
        @partials = fresh.partials
        @layouts = fresh.layouts
        @style_text = fresh.style_text
        @style_doc = fresh.style_doc
        @mtime = mtime
        @version &+= 1u64
        true
      end

      # The layout node a NAME resolves to in this document: an inline
      # <layout id="…"> match first, else the first layout (a layout
      # FILE holds one wrapper, its id is decoration).
      def layout(name : String) : Node?
        @layouts[name]? || @layouts.first?.try(&.[1])
      end

      def page(id : String) : Node?
        @pages.find { |p| p.attrs["id"]? == id }
      end

      protected def path=(path : String)
        @path = path
        @mtime = stat_mtime
      end

      private def stat_mtime : Time?
        return nil unless p = @path
        File.info(p).modification_time
      rescue File::Error | IO::Error
        nil
      end
    end

    # ── components ─────────────────────────────────────────────────────
    #
    # A component: template markup + the Crystal logic behind it, one
    # class per component — the Vue SFC shape with the script half in
    # COMPILED Crystal instead of interpreted JS (no VM needed: the
    # class is built by the normal compiler pass).
    #
    #   class Counter < Egui::Exml::Component
    #     exml "assets/components/counter.exml"  # or override #template
    #
    #     def setup(rt)        # once: seed slots, register actions
    #       rt.floats["count"] = 0
    #       rt.actions["inc"] = ->bump
    #     end
    #
    #     def bump : Nil       # the @click="count++" half, in Crystal
    #       rt.not_nil!.floats["count"] += 1
    #     end
    #   end
    #
    #   renderer.component(Counter.new) → `<counter/>` in any markup.
    #
    # The `exml "path"` macro embeds the template at compile time (the
    # binary runs standalone) but prefers the live file at runtime —
    # template edits hot-reload like any Document. `#update(ctx, rt)`
    # runs every frame before the template renders (computed/live
    # values).
    #
    # LOCAL STATE: every use site gets its own ScopedRuntime — reads
    # fall back to the app's global store (model slots stay reachable),
    # writes and action registrations land locally. A component's slots
    # never collide with the app's or another component's, and two
    # `<counter/>` sites keep independent state. `#rt` (and the rt the
    # hooks receive) IS the site's scope.
    #
    # DECLARATIONS (velour-components.md, этап 1): `prop` declares a
    # use-site attribute with a DEFAULT (`prop title, default: "…"`) —
    # seeded when the site omits the attribute; a declaration without a
    # default is REQUIRED and the linter errors on a use site that
    # doesn't pass it. `state` declares a LOCAL slot of the site scope
    # (`state open, default: "0"`) — seeded once at install, written by
    # the component's own actions; the scope already namespaces it per
    # use site, so the code never prefixes store keys by hand. Both
    # declarations double as WRITER knowledge for the store lint.
    #
    # The declarations live in the module-level registry
    # (`component_prop_defs`, keyed by the subclass type): class-body
    # code runs at program init, so every `prop`/`state` call
    # registers itself before `main` — no lazy chaining needed.
    class Component
      # A prop/state declaration: the default (nil = required prop).
      record PropDef, default : String?

      # The declarations of THIS class (empty when none). `self` here
      # IS the class (a class method) — the registry is keyed by it.
      def self.props : Hash(String, PropDef)
        Exml.component_prop_defs[self]? || {} of String => PropDef
      end

      def self.states : Hash(String, PropDef)
        Exml.component_state_defs[self]? || {} of String => PropDef
      end

      # Prop declaration: use-site attr with a default. The default is
      # stringified (the store is string-based, like every interpolated
      # attr value).
      #
      #   prop title, default: "Без имени"   # optional, defaulted
      #   prop title                         # required — lint errors
      macro prop(name, default = nil)
        {% if default %}
          ::Egui::Exml.declare_prop({{@type.id}}, {{name.id.stringify}},
            {{default}})
        {% else %}
          ::Egui::Exml.declare_prop({{@type.id}}, {{name.id.stringify}}, nil)
        {% end %}
      end

      # Local-state declaration: a slot of the SITE scope, seeded once
      # at install (defaults included), written by the component's own
      # actions. Non-nil by construction — the nil-silence class of
      # bugs cannot start here.
      macro state(name, default = nil)
        {% if default %}
          ::Egui::Exml.declare_state({{@type.id}}, {{name.id.stringify}},
            {{default}})
        {% else %}
          ::Egui::Exml.declare_state({{@type.id}}, {{name.id.stringify}}, nil)
        {% end %}
      end

      # Every Component subclass registers under its element name —
      # the linter checks use sites against the declared props
      # (required ones included) without needing a renderer instance.
      macro inherited
        ::Egui::Exml.component_types[{{@type.name.split("::").last.underscore}}] = {{@type.id}}
      end

      # ── the bind= contract (velour-components.md, этап 2) ──────────
      #
      # `bindable :value, :bool` declares a two-way prop: the use
      # site's `bind="parent_slot"` feeds the parent slot INTO the
      # scope (readable/writable as `{value}` — the modelValue
      # convention), and a write from the component's own actions
      # flows BACK to the parent slot at the end of the frame, firing
      # `on_change=` — the update:modelValue half, engine-owned. No
      # per-widget handler boilerplate; `on_change=` stays for side
      # effects. The first declared bindable maps to `bind=`; further
      # ones ride `bind_<name>=`. The FLAVOR names the parent store
      # (strings by default; the slot may not exist on the first
      # frame, so there is nothing to detect from).
      macro bindable(name, flavor = :strings)
        ::Egui::Exml.declare_bindable({{@type.id}}, {{name.id.stringify}},
          {{flavor}})
      end

      # (name, flavor) in declaration order.
      def self.bindables : Array(Tuple(String, Symbol))
        Exml.component_bindables[self]? || [] of Tuple(String, Symbol)
      end

      # Per-site bind bookkeeping: the parent version last seeded and
      # the value last synced. A moved parent version means an
      # EXTERNAL write and re-seeds the scope (the parent wins the
      # frame, Vue's props-down); otherwise the scope's value
      # persists (the component's local write is not clobbered by
      # the value it pushed back last frame). The synced value gates
      # the write-back: a scope value differing from IT (not from the
      # parent slot) is what fires on_change — the install frame
      # (freshly seeded, nothing written) never writes back.
      @bind_state = {} of String => {UInt64, String}

      getter rt : Runtime? = nil
      @nodes : Array(Node)? = nil
      @mtime : Time? = nil
      @scopes = {} of String => ScopedRuntime
      # Use-site paths → the template children re-pathed under them
      # (memoized — the walk re-renders sites every frame and repathing
      # per frame allocated a fresh subtree per site per frame).
      @repathed = {} of String => Array(Node)

      # Template source; the `exml` macro overrides both this and
      # `#template_path` (kept for the hot-reload stat).
      getter template_path : String? = nil

      def template : String
        ""
      end

      macro exml(path)
        def template_path : String?
          {{path}}
        end

        # Live file first (hot reload), the compile-time copy as the
        # fallback for a standalone binary.
        def template : String
          File.read({{path}})
        rescue File::Error | IO::Error
          {{read_file(path)}}
        end
      end

      # Element name in markup: the demodulized, underscored class name
      # (Counter → "counter", FpsMeter → "fps_meter"). Override for a
      # custom one.
      def element_name : String
        self.class.name.split("::").last.underscore
      end

      # Once per use site: seed the local store, register the
      # component's actions (into the site's scope).
      def setup(rt : Runtime) : Nil
      end

      # Every frame, before the template renders: publish computed and
      # live values into the store.
      def update(ctx : Context, rt : Runtime) : Nil
      end

      # Internal: per-site scope (install-once + per-frame update) +
      # the template walk, nodes re-pathed under the USE site (two
      # `<counter/>` sites keep independent widget ids AND independent
      # store scopes).
      def render_with(node : Node, ui : Ui, ctx : Context, rt : Runtime,
                      renderer : Renderer) : Nil
        scope = @scopes[node.path]? || begin
          fresh = ScopedRuntime.new(rt)
          seed_props(node, fresh, rt) # readable by setup on install
          seed_state(fresh)
          @scopes[node.path] = fresh
          @rt = fresh
          setup(fresh)
          fresh
        end
        # Props are LIVE (Vue semantics): re-seeded from the use site
        # every frame, a dynamic one (`label="{status}"`) following
        # the enclosing store. Prop keys belong to the use site — a
        # write from setup/update is overwritten next frame.
        seed_props(node, scope, rt)
        bind_seed(node, scope, rt)
        update(ctx, scope)
        (@repathed[node.path] ||= splice_slots(nodes, node))
          .each { |child| renderer.render(child, ui, ctx, scope) }
        bind_writeback(node, scope, rt)
      end

      # ── named slots (velour-components.md, этап 5) ─────────────────
      #
      # Template `<slot name="x"/>` markers take the use-site children
      # carrying `slot="x"`; children without the attr fill `<slot/>`
      # (the default slot). PARSE-TIME splicing with markers (the
      # better_components.md §7 second design): after the splice the
      # tree is plain nodes — the renderer never learns about slots.
      # Spliced children re-path under the USE site (two sites keep
      # independent widget ids and store scopes); use-site children
      # whose slot name has no marker in the template are dropped with
      # a warn-once.
      @warned_slot_misuse = Set(String).new

      private def splice_slots(templates : Array(Node), site : Node) : Array(Node)
        rooted = templates.map { |t| Exml.repath(t, site.path) }
        groups = {} of String => Array(Node)
        site.children.each do |c|
          (groups[c.attrs["slot"]? || "default"] ||= [] of Node) << c
        end
        used = Set(String).new
        out = rooted.map { |t| splice_node(t, site, groups, used) }
        groups.each_key do |name|
          next if used.includes?(name)
          key = "#{self.class}:#{name}"
          unless @warned_slot_misuse.includes?(key)
            @warned_slot_misuse << key
            STDERR.puts %(exml: <#{element_name}> — use-site slot ) \
                         %("#{name}" has no <slot> marker in the template; dropped)
          end
        end
        out
      end

      private def splice_node(node : Node, site : Node,
                              groups : Hash(String, Array(Node)),
                              used : Set(String)) : Node
        if node.name == "slot"
          name = node.attrs["name"]? || "default"
          used << name
          children = (groups[name]? || [] of Node)
            .map { |c| Exml.repath(c, site.path) }
          # the marker itself becomes an in-place column of the spliced
          # children (empty marker → renders nothing, Vue semantics)
          Node.new(Kind::Column, "slot", {} of String => String, children,
            "#{node.path}/slot:#{name}")
        else
          Node.new(node.kind, node.name, node.attrs,
            node.children.map { |c| splice_node(c, site, groups, used) },
            node.path)
        end
      end

      # ── the bind= contract (этап 2) ────────────────────────────────
      #
      # Read half: the parent slot seeds the scope's bound prop when
      # the parent's version moved since last seed (an external write —
      # props down) or the scope lacks the value (install frame). The
      # scope's own value otherwise persists — it was the component
      # that pushed it back last frame.
      private def bind_seed(node : Node, scope : ScopedRuntime,
                            rt : Runtime) : Nil
        self.class.bindables.each_with_index do |(name, flavor), i|
          key_attr = i.zero? ? "bind" : "bind_#{name}"
          key = node.attrs[key_attr]?
          next unless key && !key.empty?
          pver = rt.slot_version(key)
          state_key = "#{node.path}/#{name}"
          if (st = @bind_state[state_key]?) && st[0] == pver &&
             bind_has?(scope, flavor, name)
            next
          end
          seeded = bind_get(rt, flavor, key) ||
                   (flavor == :strings ? "" : (flavor == :bools ? "false" : "0"))
          bind_put(scope, flavor, name, seeded)
          @bind_state[state_key] = {pver, seeded}
        end
      end

      # Write half: a scope value that differs from the value last
      # SYNCED (seeded or pushed back) — i.e. the component's actions
      # wrote during this frame's walk — flows back to the parent slot
      # and fires the use-site's on_change=.
      private def bind_writeback(node : Node, scope : ScopedRuntime,
                                 rt : Runtime) : Nil
        self.class.bindables.each_with_index do |(name, flavor), i|
          key_attr = i.zero? ? "bind" : "bind_#{name}"
          key = node.attrs[key_attr]?
          next unless key && !key.empty?
          state_key = "#{node.path}/#{name}"
          st = @bind_state[state_key]?
          next unless st
          scope_v = bind_get(scope, flavor, name)
          next unless (v = scope_v) && v != st[1]
          bind_put(rt, flavor, key, v)
          @bind_state[state_key] = {rt.slot_version(key), v}
          if (act = node.attrs["on_change"]?) && !act.empty?
            rt.fire(rt.interpolate(act))
          end
        end
      end

      private def bind_get(store : Runtime, flavor : Symbol,
                           key : String) : String?
        case flavor
        when :floats then store.floats[key]?.try { |f| "%.2f" % f }
        when :bools  then store.bools[key]?.try(&.to_s)
        else              store.strings[key]?
        end
      end

      private def bind_has?(store : Runtime, flavor : Symbol,
                           key : String) : Bool
        case flavor
        when :floats then store.floats.has_key?(key)
        when :bools  then store.bools.has_key?(key)
        else              store.strings.has_key?(key)
        end
      end

      # Put through the STRING form: "%.2f" formatting matches what
      # interpolation shows; a float write-back parses it back. Bool
      # write-backs parse "true"/"false".
      private def bind_put(store : Runtime, flavor : Symbol, key : String,
                           value : String?) : Nil
        return unless value
        case flavor
        when :floats
          if (f = value.to_f?)
            store.floats[key] = f
          end
        when :bools
          store.bools[key] = value == "true"
        else
          store.strings[key] = value
        end
      end

      # The use-site attributes seed the scope — Vue's
      # `<Counter :start="5"/>`. Values interpolate against the
      # ENCLOSING store (so `label="{selected}"` is dynamic);
      # structural attrs (if/unless/id), the hotkey pair (window-
      # global), `props=` itself and `bind=` (the stage-2 contract,
      # handled by the engine) are not props. `props="settings"`
      # (`v-bind=`'s alias) seeds FIRST — the dict slot's fields
      # spread as props (values verbatim: the app formatted them,
      # like every other slot); explicit attrs below WIN over the
      # spread (Vue 3 precedence). Props are live: re-seeded every
      # frame. Declared props (`prop name, default: …`) absent from
      # the use site seed their DEFAULT — once at install, then only
      # while the scope lacks the key: a component's local write to
      # its own slot wins (the scope persists per site).
      STRUCTURAL_PROPS = %w(if unless id hotkey on_keyup on_keydown props bind)

      private def seed_props(node : Node, scope : ScopedRuntime,
                             rt : Runtime) : Nil
        if (name = node.attrs["props"]?) && (d = rt.dict?(name))
          d.each { |k, v| scope.strings[k] = v }
        end
        node.attrs.each do |k, v|
          next if k == "bind" || k.starts_with?("bind_") ||
                 STRUCTURAL_PROPS.includes?(k)
          scope.strings[k] = rt.interpolate(v)
        end
        self.class.props.each do |k, defn|
          next if node.attrs.has_key?(k)
          if (d = defn.default) && !scope.strings.has_key?(k)
            scope.strings[k] = d
          end
        end
      end

      # Declared local state (`state name, default: …`): seeded once at
      # install, BEFORE setup — the hooks see non-nil slots from their
      # first line. Defaults are stringified (the store is
      # string-based); typed slots (floats/bools) the component seeds
      # itself in setup — the declaration still carries the lint
      # writer-knowledge.
      private def seed_state(scope : ScopedRuntime) : Nil
        self.class.states.each do |k, defn|
          if !scope.strings.has_key?(k) && (d = defn.default)
            scope.strings[k] = d
          end
        end
      end

      # The parsed template, hot-reloading when `exml "path"` supplied
      # one and the live file's mtime moved.
      def nodes : Array(Node)
        if (path = template_path) &&
           (mtime = file_mtime(path)) && mtime != @mtime
          begin
            fresh = Exml.parse_fragment(File.read(path))
            unless fresh.empty?
              @nodes = prepare_template(fresh)
              @repathed.clear # site subtrees embed the OLD tree
              @mtime = mtime
            end
          rescue File::Error | IO::Error
          end
        end
        @nodes ||= prepare_template(Exml.parse_fragment(template))
      end

      # Template preparation (velour-components.md, этап 5): scoped
      # classes + slot markers survive as-is (splicing happens per use
      # site in #splice_slots). Classes inside the template are
      # NAMESPACED with the element name (`card` → `counter__card`) —
      # Vue-scoped semantics: a component's classes cannot collide
      # with, or be reached by, the app's same-named global rules;
      # app-side class NAMES arriving through props/use-site attrs are
      # never touched (only literal tokens in the template are). Opt
      # out with `scoped="false"` on the template's root element.
      private def prepare_template(fresh : Array(Node)) : Array(Node)
        root = fresh.first?
        if root && root.attrs["scoped"]? == "false"
          attrs = root.attrs.dup
          attrs.delete("scoped")
          root = Node.new(root.kind, root.name, attrs, root.children,
            root.path)
          [root] + fresh[1..]
        else
          Exml.scope_classes(fresh, element_name)
        end
      end

      private def file_mtime(path : String) : Time?
        File.info(path).modification_time
      rescue File::Error | IO::Error
        nil
      end
    end

    # ── linter ─────────────────────────────────────────────────────────
    #
    # Build-time vocabulary check: every element against its allowed
    # attribute names, required attributes and value shapes — so a
    # markup/enum drift (a typo'd attr, a widget that lost a param)
    # surfaces at build/test time (the spec suite lints assets/*.exml)
    # instead of a silently misrendering widget. `known_custom` lists
    # the custom elements the app registers handlers for — an unknown
    # one is itself an issue.

    # Structural attrs every element accepts; the hotkey pair rides
    # here too — the binding is window-global, not a per-widget prop —
    # and `props=`, the `v-bind="name"` spread (a store read, not a
    # per-widget value).
    COMMON_ATTRS = %w(if unless id hotkey on_keyup on_keydown props)

    ATTRS_BY_KIND = {
      Kind::Page      => %w(title layout disabled),
      Kind::Modal     => %w(title buttons delimiter on_button disabled),
      Kind::MenuBar   => %w(),
      Kind::Menu      => %w(label),
      Kind::MenuItem  => %w(label on_click hint),
      Kind::Central   => %w(),
      Kind::Statusbar => %w(),
      Kind::Row       => %w(),
      Kind::Column    => %w(),
      Kind::Box       => %w(direction wrap border fill padding rounding class flex justify align gap width height
                             position top right bottom left z),
      Kind::Heading   => %w(text),
      Kind::Label     => %w(text live),
      Kind::Button    => %w(text on_click type),
      Kind::Slider    => %w(bind min max on_change),
      Kind::Checkbox  => %w(bind text on_change),
      Kind::Separator => %w(),
      Kind::Progress  => %w(bind text),
      Kind::Input     => %w(bind hint focus_id on_change numeric trim required pattern password),
      Kind::Textarea  => %w(bind hint rows frame editor_id on_change),
      Kind::Combo     => %w(bind options delimiter on_change),
      Kind::Toggle    => %w(bind text on_change),
      Kind::Form      => %w(),
      Kind::State     => %w(in),
      Kind::OpenFile  => %w(bind text text_choosing text_done filters title directory
                             multiple class label_class on_change),
      Kind::SaveFile  => %w(bind text text_choosing text_done filters title directory
                             default_name class label_class on_change),
      Kind::Custom    => %w(), # handler-defined — not checked
      Kind::Partial   => %w(),
      Kind::Use       => %w(partial),
      Kind::Repeat    => %w(for in key index),
      Kind::Markdown  => %w(text base_dir),
      Kind::FlexItem  => %w(grow shrink basis order align),
      Kind::Template  => %w(), # parse-time only — spliced away
      Kind::WindowFrame => %w(style title),
      Kind::WindowFrameCustom => %w(style title height),
      Kind::WindowButton => %w(type on_click),
      Kind::Style => %w(), # parse-time only — lifted into Document#style_text
      # `<yield>` — the layout content hole; `<layout>` — the wrapper
      # root (top-level only, id names the inline layout)
      Kind::Yield  => %w(),
      Kind::Layout => %w(id),
      Kind::Window => %w(title x y width),
    } of Kind => Array(String)

    REQUIRED_BY_KIND = {
      Kind::Page => "id", Kind::Modal => "id",
      Kind::Menu => "label", Kind::MenuItem => "label",
      Kind::Heading => "text", Kind::Label => "text",
      Kind::Button => "text", Kind::Slider => "bind",
      Kind::Checkbox => "bind", Kind::Progress => "bind",
      Kind::Input => "bind", Kind::Textarea => "bind",
      Kind::Combo => "bind", Kind::Use => "partial",
      Kind::OpenFile => "bind", Kind::SaveFile => "bind",
      Kind::Repeat => "in", Kind::Markdown => "text",
      Kind::WindowButton => "type",
    } of Kind => String

    # Returns the list of issues (empty = clean). Each line carries the
    # node's document path for a click-to-jump feel in editor output.
    # The global `widget` registry counts as registered custom
    # elements — the linter mirrors what the dispatcher does
    # (instance `#on` first, then the registry).
    #
    # `written` — the app's declaration of the slot names it seeds or
    # writes (setup/update/actions; nil = the store lint is skipped).
    # With it, every slot the markup READS (`{name}` interpolation,
    # `bind=`, `if=`/`unless=`, `:options=`, repeat `in=`) is checked
    # against the writers — an unread/unwritten slot is the
    # «мёртвый тогл» bug class: the markup renders an empty default
    # and the silence looks like working logic. Unknown {name}
    # placeholders (not a slot, not a repeat variable/field, not a
    # component prop) are ERRORS; a read nobody writes is a WARNING.
    def self.validate(doc : Document,
                      known_custom : Iterable(String) = [] of String,
                      written : Iterable(String)? = nil) : Array(String)
      known = known_custom.to_a + widgets.keys
      issues = [] of String
      seen_pages = Set(String).new
      doc.pages.each do |page|
        if (pid = page.attrs["id"]?) && !seen_pages.add?(pid)
          issues << "#{page.path}: duplicate page id \"#{pid}\""
        end
        validate_node(page, known, issues)
      end
      if declared_names = written
        declared = Set(String).new(declared_names.to_a)
        declared.add("_i") # repeat rows always carry the row index
        doc.pages.each do |p|
          lint_store_reads(p, Set(String).new, declared, issues)
        end
      end
      @@last_issues = issues
      issues
    end

    # The last `validate` run's issues — the inspector's Store tab
    # shows the lines mentioning a slot (who reads/writes it, per the
    # этап-0 lint data).
    class_property last_issues = [] of String

    def self.validate_node(node : Node, known_custom : Enumerable(String),
                           issues : Array(String)) : Nil
      # A handler-claimed name is custom vocabulary — including a
      # built-in name overridden via `#on`/`widget` (the dispatcher
      # gives custom handlers priority over builtins; the linter
      # mirrors it): the handler owns the attrs, nothing builtin
      # to check.
      check_component_props(node, issues)
      return if known_custom.includes?(node.name)

      case node.kind
      when .custom?
        issues << "#{node.path}: <#{node.name}> — no handler registered" \
                  " for this app's renderer"
        return
      when .partial?, .use?, .template?
        issues << "#{node.path}: <#{node.name}> leaked into the tree" \
                  " (parse-time element)"
        return
      end

      if allowed = ATTRS_BY_KIND[node.kind]?
        node.attrs.each_key do |attr|
          next if COMMON_ATTRS.includes?(attr)
          unless allowed.includes?(attr)
            issues << "#{node.path}: <#{node.name}> has no attribute" \
                      " \"#{attr}\" — typo or drifted vocabulary?"
          end
        end
        if (req = REQUIRED_BY_KIND[node.kind]?) && !node.attrs[req]?
          issues << "#{node.path}: <#{node.name}> requires \"#{req}\""
        end
      end

      case node.kind
      when .page?, .modal?
        # disabled: literal true/false or a `{slot}` (a feature flag
        # the app publishes) — same shape as password=
        if (v = node.attrs["disabled"]?) &&
           !%w(true false).includes?(v) && !v.starts_with?('{')
          issues << "#{node.path}: disabled=#{v.inspect} must be true/false" \
                    " or a {slot} reference"
        end
      when .slider?
        %w(min max).each do |a|
          if (v = node.attrs[a]?) && v.to_f?.nil?
            issues << "#{node.path}: #{a}=#{v.inspect} is not a number"
          end
        end
      when .textarea?
        if (v = node.attrs["rows"]?) && v.to_i?.nil?
          issues << "#{node.path}: rows=#{v.inspect} is not an integer"
        end
        if (v = node.attrs["frame"]?) && !%w(true false).includes?(v)
          issues << "#{node.path}: frame=#{v.inspect} must be true/false"
        end
      when .label?
        if (v = node.attrs["live"]?) && !%w(true false).includes?(v)
          issues << "#{node.path}: live=#{v.inspect} must be true/false"
        end
      when .input?
        %w(numeric trim).each do |a|
          if (v = node.attrs[a]?) && !%w(true false).includes?(v)
            issues << "#{node.path}: #{a}=#{v.inspect} must be true/false"
          end
        end
        # password: literal true/false or a `{slot}` (one shared
        # markup where only some fields are secrets)
        if (v = node.attrs["password"]?) &&
           !%w(true false).includes?(v) && !v.starts_with?('{')
          issues << "#{node.path}: password=#{v.inspect} must be true/false" \
                    " or a {slot} reference"
        end
      when .box?
        if (v = node.attrs["direction"]?) &&
           !%w(row column row-reverse column-reverse).includes?(v)
          issues << "#{node.path}: direction=#{v.inspect} must be" \
                    " row/column/row-reverse/column-reverse"
        end
        if (v = node.attrs["wrap"]?) &&
           !%w(true false wrap nowrap wrap-reverse).includes?(v)
          issues << "#{node.path}: wrap=#{v.inspect} must be" \
                    " true/false/wrap/nowrap/wrap-reverse"
        end
        if (v = node.attrs["flex"]?) && !%w(true false).includes?(v)
          issues << "#{node.path}: flex=#{v.inspect} must be true/false"
        end
        # `justify`/`align`/`gap` are flex-only: the plain-box branch
        # renders through Ui#box, which takes no such parameters —
        # without flex="true" they are silently dropped (the classic
        # casualty: an align="center" that never centers anything).
        # Static twin of the render-time warn-once in Renderer.
        unless node.box_flex
          %w(justify align gap).each do |a|
            if (v = node.attrs[a]?)
              issues << "#{node.path}: #{a}=#{v.inspect} is flex-only —" \
                        " ignored without flex=\"true\""
            end
          end
        end
        %w(gap padding rounding).each do |a|
          if (v = node.attrs[a]?) && v.to_f?.nil?
            issues << "#{node.path}: #{a}=#{v.inspect} is not a number"
          end
        end
        %w(fill border).each do |a|
          # `{placeholder}` fill/border is store-interpolated at render
          # time (see the Box render path) — validated then, not here
          next if (v = node.attrs[a]?) && v.includes?('{')
          if (v = node.attrs[a]?) && Exml.parse_box_color(v).nil?
            issues << "#{node.path}: #{a}=#{v.inspect} is not a #rrggbb color"
          end
        end
        if (v = node.attrs["position"]?) &&
           !%w(absolute relative fixed).includes?(v)
          issues << "#{node.path}: position=#{v.inspect} must be" \
                    " absolute/relative/fixed"
        end
      when .flex_item?
        %w(grow shrink).each do |a|
          if (v = node.attrs[a]?) && v.to_f?.nil?
            issues << "#{node.path}: #{a}=#{v.inspect} is not a number"
          end
        end
        if (v = node.attrs["order"]?) && v.to_i?.nil?
          issues << "#{node.path}: order=#{v.inspect} is not an integer"
        end
      when .window_frame?
        unless node.children.empty?
          issues << "#{node.path}: <window-frame> takes no children — " \
                    "use <window-frame-custom> for explicit buttons/content"
        end
        issue_frame_style(node, issues)
      when .window_frame_custom?
        issue_frame_style(node, issues)
        if (v = node.attrs["height"]?) && v.to_f?.nil?
          issues << "#{node.path}: height=#{v.inspect} is not a number"
        end
      when .window_button?
        if (v = node.attrs["type"]?) &&
           !%w(minimize maximize close).includes?(v)
          issues << "#{node.path}: type=#{v.inspect} must be" \
                    " minimize/maximize/close"
        end
      end

      node.children.each { |c| validate_node(c, known_custom, issues) }
    end

    # `style=` on a frame element: a WindowFrame::STYLE_NAMES key (a
    # `{placeholder}` value is store-interpolated at render time and
    # skipped here, like a dynamic box fill).
    private def self.issue_frame_style(node : Node, issues : Array(String))
      if (v = node.attrs["style"]?) && !v.includes?('{') &&
         !WindowFrame::STYLE_NAMES.has_key?(v)
        issues << "#{node.path}: style=#{v.inspect} must be one of " \
                  "#{WindowFrame::STYLE_NAMES.keys.join(", ")}"
      end
    end

    # Stage 1 lint: a use site of a declared Component must pass every
    # required prop (`prop title` without a default). Defaults are
    # seeded by the engine, so only no-default declarations are
    # required.
    private def self.check_component_props(node : Node, issues : Array(String)) : Nil
      return unless (comp = component_types[node.name]?)
      comp.props.each do |pname, defn|
        next if defn.default || node.attrs.has_key?(pname)
        issues << %(#{node.path}: error: <#{node.name}> requires prop ) \
                 %("#{pname}" (declared without a default))
      end
    end

    # Lint a Component CLASS's own template: `{name}`/`if=`/`unless=`
    # reads must resolve to the component's declared props/states or
    # the app's written slots. (The use-site check above covers the
    # tag; this one covers the template markup itself.)
    def self.validate_component(comp : Component.class,
                                written : Iterable(String)? = nil) : Array(String)
      issues = [] of String
      declared = Set(String).new
      comp.props.each { |k, _| declared.add(k) }
      comp.states.each { |k, _| declared.add(k) }
      declared.add("_i")
      if names = written
        names.to_a.each { |n| declared.add(n) }
      end
      nodes = begin
        Exml.parse_fragment(comp.new.template)
      rescue
        [] of Node
      end
      nodes.each { |n| lint_store_reads(n, Set(String).new, declared, issues) }
      issues
    end

    # ── lint: store readers/writers (velour-components.md, этап 0) ────    #
    # Custom tags carry handler-defined attributes; the handler knows
    # which of them name STORE SLOTS it reads/writes (ios-row's
    # `switch="wifi"` is `rt.bools["wifi"]` behind the handler). The
    # declaration wires those attributes into the same reader/writer
    # lint as the built-in `bind=`: a slot read through a declared
    # attr with no writer is the dead-toggle shape and warns.
    class_property slot_attrs = {} of String => Array(String)

    # Declare which attributes of a custom tag are slot names the
    # handler reads/writes:
    #   Exml.slot_attr "ios-row", "switch"   # + value, nav — below
    def self.slot_attr(tag : String, *attrs : String) : Nil
      list = (@@slot_attrs[tag] ||= [] of String)
      attrs.each { |a| list << a unless list.includes?(a) }
    end

    # The reader/writer walk. A name is IN SCOPE when: the app writes
    # it (`written`), it is a repeat variable of an enclosing
    # `<repeat>` (`for=`, the `index=` alias, `_i`), or it is a FIELD
    # of one (`doc.name` under repeat for="doc"). Unknown reads are
    # errors; reads without any writer are warnings.
    private def self.lint_store_reads(node : Node, scope : Set(String),
                                      declared : Set(String),
                                      issues : Array(String)) : Nil
      in_scope = ->(n : String) do
        declared.includes?(n) || scope.includes?(n) ||
          (n.includes?('.') && scope.includes?(n.split('.', 2)[0]))
      end
      read_miss = ->(n : String, kind : String) do
        unless in_scope.call(n)
          if kind == "error"
            issues << %(#{node.path}: error: {#{n}} is not in scope and ) \
                     %(nobody writes it (not a slot, repeat var or prop))
          else
            issues << %(#{node.path}: warning: "#{n}" — nobody writes the ) \
                     %(slot; it reads as an empty default (the dead-toggle shape))
          end
        end
      end

      # every {name} in any attribute value (text nodes included —
      # they are plain text= attrs) is a read
      node.attrs.each_value do |v|
        next unless v.includes?('{')
        v.scan(INTERP_NAME) { |m| read_miss.call(m[1], "error") }
      end

      # bind= — the widget reads it as its value and writes back on
      # change; a missing writer means the binding starts from an
      # empty default
      if key = node.attrs["bind"]?
        read_miss.call(key, "warning") unless in_scope.call(key)
      end
      %w(if unless).each do |cond|
        if (v = node.attrs[cond]?) && !v.empty?
          bare = v.starts_with?('{') && v.ends_with?('}') ? v[1..-2] : v
          read_miss.call(bare, "error") if bare.matches?(/^[a-zA-Z_][\w.]*$/)
        end
      end
      # a <state-*> branch reads the state slot the render gate checks:
      # in="devices" → "devices_state", bare → "state" — a missing writer
      # is the dead-toggle shape (the branch never shows)
      if node.state_gate
        key = node.repeat_in ? "#{node.repeat_in}_state" : "state"
        read_miss.call(key, "warning") unless in_scope.call(key)
      end
      if (opt = node.attrs["options"]?) && (lref = slot_ref?(opt))
        read_miss.call(lref, "error")
      end

      # declared slot attrs of the custom vocabulary (see slot_attr)
      if (names = slot_attrs[node.name]?) && node.kind.custom?
        names.each do |attr|
          if (v = node.attrs[attr]?) && !v.empty? &&
             v.matches?(/^[{]?[a-zA-Z_][\w.]*[}]?$/)
            bare = v.starts_with?('{') ? v[1..-2] : v
            read_miss.call(bare, "warning") unless in_scope.call(bare)
          end
        end
      end

      if node.kind.repeat?
        if (over = node.attrs["in"]?) && !over.empty?
          read_miss.call(over, "error") unless in_scope.call(over)
        end
        inner = scope.dup
        inner.add(node.attrs["for"]? || "item")
        inner.add("_i")
        if (alias_name = node.attrs["index"]?) && !alias_name.empty?
          inner.add(alias_name)
        end
        node.children.each { |c| lint_store_reads(c, inner, declared, issues) }
        return
      end

      node.children.each { |c| lint_store_reads(c, scope, declared, issues) }
    end

    # ── runtime ────────────────────────────────────────────────────────

    # The store the markup binds to: named string/float/bool slots the
    # app writes (its model) and the widgets write back (bindings), plus
    # the named actions markup can fire. All logic stays in the binary —
    # actions are registered procs, never markup.
    # Версионированное хранилище слота (push-дифф §8,
    # FPS_OPTIMIZATION.md): запись с ИЗМЕНЁННЫМ значением поднимает
    # версию имени. Мемоизация ключей subtree (Renderer#
    # custom_subtree_key) сравнивает версии вместо реинтерполяции
    # всех атрибутов поддерева — стационарный кадр не платит за
    # value-дифф. Наследник Hash: все читатели ([]=, []?, each,
    # merge!) работают как раньше; == контентный, спеки не видят
    # подкласс. `always` — для rows: значение — Array, который
    # приложение может мутировать на месте (контракт «renderer only
    # reads»), глубокое сравнение стоило бы строк на каждую запись —
    # версия поднимается на каждую запись.
    # The shared slot-freeze registry (see Runtime#freeze): frozen slot
    # NAMES whose writes are soft no-ops — the navigation lock for the
    # slot idiom. One registry object is shared by the whole runtime
    # tree, so a write from any scope hits the same lock.
    class SlotFreeze
      getter names = Set(String).new
      @warned = Set(String).new

      def includes?(name : String) : Bool
        names.includes?(name)
      end

      def add(name : String) : Nil
        names << name
        @warned.delete(name) # re-freeze re-warns
      end

      def delete(name : String) : Nil
        names.delete(name)
      end

      def warn_once(name : String) : Nil
        return if @warned.includes?(name)
        @warned << name
        Log.warn %(exml: slot "#{name}" is frozen — write ignored)
      end
    end

    class SlotHash(K, V) < Hash(K, V)
      # `bump` — the owning store's global change counter (Runtime#
      # bump_store): fired whenever a slot version moves, so the
      # frame-level dirty checks read one UInt64 instead of summing
      # the whole versions hash.
      def initialize(@versions : Hash(K, UInt64), @always : Bool = false,
                     @freeze : SlotFreeze? = nil, @bump : Proc(Nil)? = nil)
        super()
      end

      # Subclasses (TrackedSlotHash) share the parent store's
      # versions/freeze/bump wiring. NOTE: the freeze ivar is
      # `@freeze` — a generated `getter freeze_registry` would read a
      # non-existent `@freeze_registry`.
      protected getter versions : Hash(K, UInt64)
      protected getter bump : Proc(Nil)?

      protected def freeze_registry : SlotFreeze?
        @freeze
      end

      # The runtime-tree-shared registry (Runtime#initialize wires its
      # own in; scopes re-point theirs at the root's).
      def freeze_registry=(registry : SlotFreeze?) : Nil
        @freeze = registry
      end

      def []=(key : K, value : V) : V
        if (registry = @freeze) && (name = key.as?(String)) &&
           registry.includes?(name)
          registry.warn_once(name)
          return value
        end
        if @always || (old = self[key]?).nil? || old != value
          @versions[key] = (@versions[key]? || 0u64) &+ 1
          @bump.try(&.call)
        end
        super(key, value)
      end

      def delete(key : K) : V?
        @versions[key] = (@versions[key]? || 0u64) &+ 1
        @bump.try(&.call)
        super(key)
      end
    end

    # The touch hook shared by every tracked container: the owning
    # store arms it on insert, the container fires it on EVERY
    # in-place mutation — app-owned data (`lists`/`dicts`, the push
    # model) can no longer change behind the store's back. Single
    # mutation path: the store is written on the UI thread only.
    module Tracked
      @touch : Proc(Nil)? = nil

      def touch_hook=(cb : Proc(Nil)?) : Nil
        @touch = cb
      end

      private def touched : Nil
        @touch.try(&.call)
      end
    end

    # An Array that reports every in-place mutation to its store. The
    # interface is the plain Array's, but a BARE Array(T) is a compile
    # error where a tracked one is expected (the property types spell
    # the tracked class) — data reaches the store only through a
    # container the store knows about.
    #
    # Only the stdlib MUTATION LEAVES touch the hook: wrappers that
    # delegate to a leaf (`<<` → push, `unshift(*v)` → unshift,
    # `delete_at(range)` → delete_at(start, count), the `[]=` range
    # forms, `pop`/`shift`/`pop?`/`shift?` → the `&` leaf) must NOT
    # touch, or every call would double-bump. The `unless` guards
    # mark the stdlib leaves that internally re-dispatch (insert(0)
    # → unshift, `[]= (start, 0, v)` → insert, truncate(_, 0) →
    # clear, pop/shift no-ops on empty).
    class TrackedArray(T) < Array(T)
      include Tracked

      def push(value : T)
        v = super
        touched
        v
      end

      def push(*values : T)
        v = super
        touched
        v
      end

      def unshift(object : T)
        v = super
        touched
        v
      end

      def insert(index : Int, object : T)
        v = super
        touched unless index == 0
        v
      end

      def []=(index : Int, value : T) : T
        v = super
        touched
        v
      end

      def []=(start : Int, count : Int, value : T) : T
        v = super
        touched unless count == 0
        v
      end

      def []=(start : Int, count : Int, values : Array(T)) : Array(T)
        v = super
        touched
        v
      end

      # pop/shift (no block) delegate to the stdlib &-leaf internally,
      # so the touch lives here. The block forms `l.pop { … }` /
      # `l.shift { … }` are NOT intercepted (the stdlib &-leaf can
      # neither be shadowed via super nor previous_def) — they mutate
      # untracked; don't use them on store lists.
      def pop : T
        v = super
        touched
        v
      end

      def pop? : T?
        v = super
        touched unless v.nil?
        v
      end

      def pop(n : Int) : Array(T)
        was = size
        v = super
        touched if size != was
        v
      end

      def shift : T
        v = super
        touched
        v
      end

      def shift? : T?
        v = super
        touched unless v.nil?
        v
      end

      def shift(n : Int) : Array(T)
        was = size
        v = super
        touched if size != was
        v
      end

      def delete(obj : T) : T?
        v = super
        touched unless v.nil?
        v
      end

      def delete_at(index : Int) : T
        v = super
        touched
        v
      end

      # Direct (no super): the stdlib range form is annotated `self`
      # but its body returns a fresh plain Array — shadowing the
      # (start, count) leaf breaks its instantiation, so the range
      # form re-dispatches to the tracked leaf itself.
      def delete_at(range : Range)
        start, count = Indexable.range_to_index_and_count(range, size) ||
                        raise IndexError.new
        delete_at(start, count)
      end

      def delete_at(start : Int, count : Int)
        v = super
        touched
        v
      end

      def clear
        v = super
        touched
        v
      end

      def concat(other : Indexable)
        v = super
        touched
        v
      end

      def concat(other : Enumerable)
        v = super
        touched
        v
      end

      def replace(other : Array)
        v = super
        touched
        v
      end

      def fill(value : T)
        v = super
        touched
        v
      end

      def reverse!
        v = super
        touched
        v
      end

      def rotate!(n : Int = 1)
        v = super
        touched
        v
      end

      def shuffle!(random : Random? = nil)
        v = super
        touched
        v
      end

      # The `_`-generic block breaks super resolution — map a plain
      # copy, write back through the tracked replace leaf.
      def map!(& : T -> _)
        plain = Array(T).new
        plain.concat(self)
        plain.map! { |e| yield e }
        replace(plain)
      end

      def sort! : Array(T)
        v = super
        touched
        v
      end

      # Block-generic forms can't call super (the `_`/forall block
      # type breaks super resolution) — sort a plain copy, write back
      # through the tracked replace leaf.
      def sort!(&block : T, T -> U) : self forall U
        plain = Array(T).new
        plain.concat(self)
        plain.sort! { |a, b| block.call(a, b) }
        replace(plain)
      end

      def sort_by!(&block : T -> _) : Array(T)
        plain = Array(T).new
        plain.concat(self)
        plain.sort_by!(&block)
        replace(plain)
      end

      def uniq!
        v = super
        touched if size > 1 # stdlib no-ops on ≤1 element
        v
      end

      def truncate(start : Int, count : Int)
        v = super
        touched unless count == 0
        v
      end
    end

    # A Hash that reports every in-place mutation to its store — the
    # Hash twin of TrackedArray. A value-diffing `[]=` (like
    # SlotHash): rewriting the same value bumps nothing, so a
    # steady-state app republishing an unchanged dict every frame
    # stays repaint-silent.
    class TrackedHash(K, V) < Hash(K, V)
      include Tracked

      def []=(key : K, value : V) : V
        old = self[key]?
        v = super
        touched if old.nil? || old != value
        v
      end

      def delete(key : K) : V?
        v = super
        touched unless v.nil?
        v
      end

      def clear : self
        v = super
        touched
        v
      end

      # No explicit touch: stdlib merge_into! routes every entry
      # through the diffing []= above — only changed keys bump.
      def merge!(other : Hash(K, V)) : self
        v = super
        v
      end
    end

    # The `lists`/`dicts` hash: a SlotHash whose values are tracked
    # containers. On every stored value the container's touch hook is
    # (re)armed to bump the slot's version — an in-place `<<` or
    # `dict[key] = …` then dirties the frame exactly like a strings/
    # floats/bools write (slot_version memos, computed deps, the
    # repaint check and band_version all read the same versions hash).
    # A frozen slot neither stores nor arms (writes stay no-ops).
    class TrackedSlotHash(V) < SlotHash(String, V)
      @hooks = {} of String => Proc(Nil)

      def []=(key : String, value : V) : V
        v = super
        arm(value, key)
        v
      end

      # One Proc per slot name (reused across re-stores — no
      # per-write allocation). Last arm wins: aliasing one container
      # under two names arms it for the last name only.
      private def arm(value : V, key : String) : Nil
        return unless value.is_a?(Tracked)
        return if (registry = freeze_registry) && registry.includes?(key)
        value.touch_hook = (@hooks[key] ||= ->{ touch_slot(key) })
      end

      private def touch_slot(key : String) : Nil
        if (registry = freeze_registry) && registry.includes?(key)
          registry.warn_once(key)
          return
        end
        versions[key] = (versions[key]? || 0u64) &+ 1
        bump.try(&.call)
      end
    end

    class Runtime
      # The store's GLOBAL change counter: bumped by the same events
      # that move a per-slot version (SlotHash writes, tracked
      # `lists`/`dicts` mutations). Strictly monotonic, so comparing
      # it across frames answers "did the store change" — and it
      # replaced the old O(n) sum over @slot_versions (computed twice
      # per frame plus per scroll container in band_version) with an
      # UInt64 read. Per-slot versions stay: the global counter knows
      # THAT something changed, not WHAT — computed deps, memoized
      # keys and bind-state keep keying on their exact slots.
      @store_version : UInt64 = 0u64

      protected def bump_store : Nil
        @store_version &+= 1
      end

      @slot_versions = {} of String => UInt64
      # The slot-freeze registry (see #freeze): created here, SHARED by
      # every scope of the tree (ScopedRuntime re-points its hashes at
      # the root's).
      @freeze = SlotFreeze.new

      # ── navigation freeze (the slot idiom's lock) ─────────────────
      #
      # Freezing a slot NAME makes every write to it — strings, floats
      # or bools, from any handler, scope or bind write-back — a soft
      # no-op (one warning per freeze). The exml navigation idiom keeps
      # the current page/tab in slots (`strings["page"]`, the Nav
      # idiom; `floats["page"]`, bottom-nav's bind; `strings["tab"]`,
      # the ios tab bar), so freezing those names pins the screen: no
      # handler can navigate away, not even one that "auto-completes".
      # The canonical switch is the ROUTER's lock — render_routes
      # syncs the standard slots to it (CLI --lock); other slots are
      # frozen by hand.
      def freeze(slot : String) : Nil
        @freeze.add(slot)
      end

      # Release a frozen slot (#freeze) — writes land again.
      def unfreeze(slot : String) : Nil
        @freeze.delete(slot)
      end

      def frozen?(slot : String) : Bool
        @freeze.includes?(slot)
      end

      protected def freeze_registry : SlotFreeze
        @freeze
      end

      # Версия слота-имени: 0 = никогда не писался. Компонентный
      # скоуп смешивает свою и родительскую (мультипликативно — обе
      # стороны видны). Читается мемоизацией ключей каждый кадр.
      def slot_version(name : String) : UInt64
        @slot_versions[name]? || 0u64
      end

      # Суммарный счётчик ИЗМЕНИВШИХСЯ записей (velour-components.md,
      # этап 3): dirty-check рендерера — запись во время обхода кадра
      # означает, что разметка читала устаревшие значения, и следующий
      # кадр планируется сам (приложение не помнит о цикле
      # перерисовки, ручные request_repaint не нужны). Считаются
      # только value-диффящие записи (strings/floats/bools, tracked
      # dicts — запись того же значения версии не поднимает) и все
      # мутации tracked-контейнеров lists: повторяющаяся идентичная
      # публикация каждый кадр не превращается в вечный цикл
      # перерисовки. O(1) — глобальный счётчик, не сумма по слотам.
      def total_writes : UInt64
        @store_version
      end

      property strings : SlotHash(String, String)
      property floats : SlotHash(String, Float64)
      property bools : SlotHash(String, Bool)
      property actions = {} of String => -> Nil
      # List slots — the `<repeat over="…">` data: rows of string
      # fields the app publishes (one nesting level; format numbers
      # on the app side, like every other slot). Combo `<combo
      # :options="…">` uses the same push model with a tracked
      # TrackedArray(String): the app owns the array's lifetime and
      # mutates it in place — every mutation fires the armed touch
      # hook, so the store KNOWS it changed (a bare Array(T) is a
      # compile error here; `rt.list("name")` get-or-creates) — a
      # steady-state frame allocates nothing.
      property rows : SlotHash(String, Array(Hash(String, String)))
      property lists : TrackedSlotHash(TrackedArray(String))
      # Dict slots — named field sets the app publishes; `v-bind=
      # "settings"` spreads a dict's fields as component use-site
      # props (config-like props). A tracked TrackedHash the app
      # OWNS (may mutate in place — every mutation fires the armed
      # touch hook, so the store KNOWS it changed; a bare Hash is a
      # compile error here), the renderer only reads — same push
      # model as `lists`; `rt.dict("name")` get-or-creates.
      property dicts : TrackedSlotHash(TrackedHash(String, String))

      def initialize
        bump = ->{ bump_store }
        @strings = SlotHash(String, String).new(@slot_versions,
          freeze: @freeze, bump: bump)
        @floats = SlotHash(String, Float64).new(@slot_versions,
          freeze: @freeze, bump: bump)
        @bools = SlotHash(String, Bool).new(@slot_versions,
          freeze: @freeze, bump: bump)
        @rows = SlotHash(String, Array(Hash(String, String))).new(
          @slot_versions, always: true, freeze: @freeze, bump: bump)
        @lists = TrackedSlotHash(TrackedArray(String)).new(
          @slot_versions, freeze: @freeze, bump: bump)
        @dicts = TrackedSlotHash(TrackedHash(String, String)).new(
          @slot_versions, freeze: @freeze, bump: bump)
      end

      # Get-or-create sugar for the tracked push-model slots:
      # `rt.list("genres") << "Rock"` works without seeding the slot
      # first (creation bumps the slot's version like any first
      # write, so slot_version memos see the slot appear).
      def list(name : String) : TrackedArray(String)
        lists[name]? || begin
          a = TrackedArray(String).new
          lists[name] = a
          a
        end
      end

      def dict(name : String) : TrackedHash(String, String)
        dicts[name]? || begin
          d = TrackedHash(String, String).new
          dicts[name] = d
          d
        end
      end

      # The rows of a list slot; nil = no such slot (a warn-once at
      # render time, not here — lenient).
      def rows?(key : String) : Array(Hash(String, String))?
        rows[key]?
      end

      # The options of a bound combo (`:options=`); nil = no such
      # slot — the same lenient warn-once at render time.
      def list?(key : String) : Array(String)?
        lists[key]?
      end

      # The fields of a dict slot (`v-bind="name"`); nil = no such
      # slot — lenient like `rows?`/`list?` (a warn-once at seed
      # time).
      def dict?(key : String) : Hash(String, String)?
        dicts[key]?
      end
      # decimals, bools as true/false; nil = no such slot. The
      # interpolation hook: ScopedRuntime overrides this for the
      # local-then-parent fallback.
      def lookup(key : String) : String?
        if comp = @computeds[key]?
          return computed_value(comp, key)
        end
        if v = strings[key]?
          v
        elsif f = floats[key]?
          "%.2f" % f
        # NOTE: `elsif b = bools[key]?` would drop a published `false`
        # (falsy in Crystal) and report the slot as missing — the value
        # must be present-checked explicitly, not truthiness-checked.
        elsif (b = bools[key]?) != nil
          b.to_s
        end
      end

      # ── computed-слоты (velour-components.md, этап 4) ────────────────
      #
      # Производное значение объявляет ПРИЛОЖЕНИЕ, считает движок —
      # грамматики выражений в разметке по-прежнему нет (тернарник
      # живёт в Crystal):
      #
      #   rt.computed "wifi_label" do |s|
      #     s["wifi_on"] == "1" ? s["wifi_name"] : "Not connected"
      #   end
      #
      # Зависимости не объявляются вручную: read-set первого
      # вычисления (s["name"] — трекер) и есть dep-список; запись в
      # любую зависимую ячейку (её версия выросла) пересчитывает
      # слот лениво — при следующем чтении. Промежуточных пушей
      # (strings["wifi_value"] = … в каждом хендлере) больше нет.
      class ComputedSlot
        getter block : ReadTracker -> String
        property deps : Array(String)
        property dep_vers : Array(UInt64)
        property value : String

        def initialize(@block)
          @deps = [] of String
          @dep_vers = [] of UInt64
          @value = ""
        end
      end

      # The read-set tracker handed to a computed block: `s["name"]`
      # resolves through the store AND records the name (in first-read
      # order, unique).
      class ReadTracker
        def initialize(@rt : Runtime, @deps : Array(String))
        end

        def [](key : String) : String?
          @deps << key unless @deps.includes?(key)
          @rt.lookup(key)
        end
      end

      @computeds = {} of String => ComputedSlot
      # Recursion guard: a computed reading itself resolves to the
      # stale value instead of looping.
      @computing = Set(String).new

      def computed(name : String, &block : ReadTracker -> String) : Nil
        @computeds[name] = ComputedSlot.new(block)
      end

      # Declared computed names — the lint's writer knowledge (the
      # app passes them in `written:`).
      def computed_names : Array(String)
        @computeds.keys
      end

      private def computed_value(comp : ComputedSlot, key : String) : String
        unless comp.deps.empty? || @computing.includes?(key)
          i = 0
          moved = false
          while i < comp.deps.size
            if slot_version(comp.deps[i]) != comp.dep_vers[i]
              moved = true
              break
            end
            i += 1
          end
          return comp.value unless moved
        end
        if @computing.includes?(key)
          return comp.value # recursion — stale value, no loop
        end
        deps = [] of String
        @computing << key
        comp.value = comp.block.call(ReadTracker.new(self, deps))
        comp.deps = deps
        comp.dep_vers = deps.map { |d| slot_version(d) }
        @computing.delete(key)
        comp.value
      end

      # "{name}" substitution from the store (dotted keys allowed —
      # the `<repeat>` scopes flatten row fields into "item.field").
      # Unknown names survive as-is (a spot of `{oops}` in the UI says
      # more than a crash) AND warn once to stderr — a silent typo is
      # a missing slot nobody sees (see #warn_slot_miss).
      #
      # Results are CACHED per raw text: the slot values a text reads
      # are compared on every call, so a frame in which nothing moved
      # returns the previous String with zero allocation — dynamic
      # labels were the walk's main allocator. A changed value just
      # rebuilds and re-caches (compare-on-read, nothing to evict).
      @interp_cache = {} of String => Tuple(Array(String), Array(String), String)

      # Row scopes (repeat) live ONE frame — a cache there never hits
      # and only adds its bookkeeping allocations; they interpolate
      # uncached. Overridden by ScopedRuntime.
      def cache_interpolations? : Bool
        true
      end

      # One stderr line per unresolved {placeholder} name: an unknown
      # slot renders as-is (the lenient contract), but SILENTLY it is
      # a typo nobody sees. Root-owned set — scopes forward their
      # misses (a repeat scope dies with its frame and would re-warn
      # every frame otherwise).
      @warned_slots = Set(String).new

      protected def warn_slot_miss(key : String) : Nil
        unless @warned_slots.includes?(key)
          @warned_slots << key
          STDERR.puts "exml: {#{key}} — no such slot; the placeholder " \
                      "is rendered as-is (publish it via strings/" \
                      "floats/bools)"
        end
      end

      private def lookup_warned(key : String) : String?
        lookup(key) || begin
          warn_slot_miss(key)
          nil
        end
      end

      def interpolate(text : String) : String
        return text unless text.includes?('{')
        return interpolate_uncached(text) unless cache_interpolations?
        if cached = @interp_cache[text]?
          names, values, result = cached
          changed = false
          names.each_with_index do |name, i|
            v = lookup_warned(name) || "{#{name}}"
            if v != values[i]
              values[i] = v
              changed = true
            end
          end
          return result unless changed
          # placeholders are visited left-to-right by the same regex —
          # the values array is positional in that order
          i = 0
          result = text.gsub(/\{([a-zA-Z_][\w.]*)\}/) do
            v = values[i]
            i += 1
            v
          end
          @interp_cache[text] = {names, values, result}
          result
        else
          names = [] of String
          values = [] of String
          result = interpolate_collect(text, names, values)
          @interp_cache[text] = {names, values, result}
          result
        end
      end

      # Plain "{name}" substitution, no cache bookkeeping — the
      # row-scope path (a repeat scope dies with its frame).
      private def interpolate_uncached(text : String) : String
        text.gsub(/\{([a-zA-Z_][\w.]*)\}/) do
          lookup_warned($1) || "{#{$1}}"
        end
      end

      # gsub collecting the placeholder names and resolved values on
      # the way (the cache's positional bookkeeping).
      private def interpolate_collect(text : String, names : Array(String),
                                      values : Array(String)) : String
        text.gsub(/\{([a-zA-Z_][\w.]*)\}/) do
          names << $1
          v = lookup_warned($1) || "{#{$1}}"
          values << v
          v
        end
      end

      def bool(key : String) : Bool
        bools[key]? || false
      end

      def string(key : String) : String
        strings[key]? || ""
      end

      def float(key : String, default : Float64 = 0.0) : Float64
        floats[key]? || default
      end

      def fire(name : String) : Nil
        if act = actions[name]?
          act.call
        else
          STDERR.puts "exml: no action registered for \"#{name}\""
        end
      end
    end

    # A component's local store: reads fall back to the parent (the
    # app's global Runtime — model slots stay reachable), writes and
    # action registrations land LOCALLY — so a component's slots and
    # actions never collide with the app's or another component's,
    # and two use sites of one component keep independent state (the
    # scope lives per use-site path, see Component#render_with).
    class ScopedRuntime < Runtime
      def initialize(@parent : Runtime)
        super()
        # The freeze registry is the ROOT's: one lock must cover every
        # scope — a repeat row or a component writing a frozen slot is
        # a no-op too (reads still fall through to the parent).
        @freeze = @parent.freeze_registry
        @strings.freeze_registry = @freeze
        @floats.freeze_registry = @freeze
        @bools.freeze_registry = @freeze
        @rows.freeze_registry = @freeze
        @lists.freeze_registry = @freeze
        @dicts.freeze_registry = @freeze
      end

      # The `<repeat>` row this scope renders (nil outside a repeat):
      # firing an action writes the row INDEX to the root store as
      # "_i" first — the `_modal_button` pattern generalized, so a
      # list action knows which row fired (app reads rt.string("_i")).
      property repeat_index : Int32? = nil

      # A row scope lives one frame — an interpolation cache there
      # never hits, it only allocates the bookkeeping. Rows render
      # uncached; long-lived scopes (components) keep the cache.
      def cache_interpolations? : Bool
        repeat_index.nil?
      end

      # Slot versions mix both stores: a name may resolve locally or
      # fall through to the parent, so a bump on EITHER side must
      # re-key (multiplicative mix — both directions visible).
      def slot_version(name : String) : UInt64
        super(name) &* 1_000_003u64 &+ @parent.slot_version(name)
      end

      # The write counter is hierarchical too: the scope's own writes
      # and the parent's (echoed bind writes included) both dirty the
      # frame.
      def total_writes : UInt64
        super &+ @parent.total_writes
      end

      def lookup(key : String) : String?
        super || @parent.lookup(key)
      end

      # The root store owns the warn-once set: a scope (a repeat row
      # lives one frame) must not re-warn a miss every frame.
      protected def warn_slot_miss(key : String) : Nil
        @parent.warn_slot_miss(key)
      end

      def rows?(key : String) : Array(Hash(String, String))?
        super || @parent.rows?(key)
      end

      def list?(key : String) : Array(String)?
        super || @parent.list?(key)
      end

      def dict?(key : String) : Hash(String, String)?
        super || @parent.dict?(key)
      end

      def bool(key : String) : Bool
        v = bools[key]?
        return v unless v.nil?
        @parent.bool(key)
      end

      def string(key : String) : String
        strings[key]? || @parent.string(key)
      end

      def float(key : String, default : Float64 = 0.0) : Float64
        v = floats[key]?
        return v if v
        @parent.float(key, default)
      end

      def fire(name : String) : Nil
        if (i = @repeat_index)
          root.strings["_i"] = i.to_s
        end
        if act = actions[name]?
          act.call
        else
          @parent.fire(name)
        end
      end

      # The outermost Runtime (the app's global store) — where
      # per-row context like "_i" lands.
      def root : Runtime
        p = @parent
        p.is_a?(ScopedRuntime) ? p.root : p
      end
    end

    # A SlotHash whose writes ECHO into a parent store (the mirror's
    # own SlotHash#[]= bumps the parent's versions — subtree keys and
    # the repaint-dirty check see the write). `rename` maps the local
    # prop name to the parent slot key ("value" → the bind= key);
    # seeding happens BEFORE the mirror is attached, so engine-side
    # seeding never echoes.
    class ForwardSlotHash(K, V) < SlotHash(K, V)
      @mirror : Hash(K, V)? = nil
      @rename : Hash(K, K)? = nil

      def mirror=(m : Hash(K, V)?) : Nil
        @mirror = m
      end

      def rename=(r : Hash(K, K)?) : Nil
        @rename = r
      end

      def []=(key : K, value : V) : V
        @mirror.try do |m|
          m[@rename.try(&.[key]?) || key] = value
        end
        super
      end
    end

    # The bound scope of a CUSTOM TAG with `bind=` (the handler half of
    # the stage-2 contract, for handlers that are not Component
    # classes): the parent slot arrives seeded as "value" (readable via
    # rt.bool("value") / .float / .string), every handler write echoes
    # into the parent store (so `strings["page"] = …` — the nav= idiom
    # — keeps working), and the renderer fires the use-site's
    # `on_change=` when the parent slot's version moved during the
    # handler (see Renderer#render_custom). Fresh per frame, like a
    # repeat-row scope: nothing lives here between frames, everything
    # durable lands in the parent.
    # A `bind=` use site's runtime view (see #render_custom): reads
    # fall through the mirrors to the parent, writes with the "value"
    # → slot-key rename land in the parent. Cached per use-site PATH
    # (m2-gc): a fresh BoundRuntime — plus its three ForwardSlotHashes
    # and three rename maps — per bind node PER FRAME was ~130
    # allocations per steady window on the phone (the alloc log's
    # BoundRuntime rows). The parent runtime, mirrors and freeze
    # registries are stable across frames (the root runtime is
    # process-lived); only the "value" seeds can change — #rebind
    # refreshes them per use. Bounded like the other memos.
    class BoundRuntime < ScopedRuntime
      def initialize(parent : Runtime)
        super(parent)
        strings_f = ForwardSlotHash(String, String).new(@slot_versions)
        floats_f = ForwardSlotHash(String, Float64).new(@slot_versions)
        bools_f = ForwardSlotHash(String, Bool).new(@slot_versions)
        @strings = strings_f
        @floats = floats_f
        @bools = bools_f
        strings_f.mirror = parent.strings
        floats_f.mirror = parent.floats
        bools_f.mirror = parent.bools
        # Same shared freeze registry as the scope's own hashes: the
        # handler half of a bind= must not write around the lock either
        # (the mirrored parent write is guarded by the same registry).
        strings_f.freeze_registry = @freeze
        floats_f.freeze_registry = @freeze
        bools_f.freeze_registry = @freeze
      end

      # (Re)point the value rename at `key` and re-seed the value slots
      # from the parent — the per-use half of the old constructor.
      def rebind(key : String) : Nil
        rename = {"value" => key} of String => String
        strings = @strings.as(ForwardSlotHash(String, String))
        floats = @floats.as(ForwardSlotHash(String, Float64))
        bools = @bools.as(ForwardSlotHash(String, Bool))
        strings.rename = rename
        floats.rename = rename
        bools.rename = rename
        strings["value"] = parent_strings(key)
        floats["value"] = parent_floats(key)
        bools["value"] = parent_bools(key)
      end

      private def parent_strings(key : String) : String
        @parent.strings[key]? || ""
      end

      private def parent_floats(key : String) : Float64
        @parent.floats[key]? || 0.0
      end

      private def parent_bools(key : String) : Bool
        @parent.bools[key]? || false
      end
    end

    # ── renderer ───────────────────────────────────────────────────────

    # The per-frame markup TREE of the routed page(s) + the flat state
    # rows, the data half of the states inspector (state_inspector.cr).
    # The renderer fills it in #render_routes for every page/modal
    # VISIBLE this frame — a static subtree walk, so branches under
    # inactive state-gates are included too (the panel can flip the
    # parent and see them appear). The panel reads it one frame late
    # (it pumps before the app) — the same last-frame contract the
    # pages inspector has with the router.
    #
    # The tree mirrors the exml node tree: every element is a row
    # ("card · class=card-list"); a <state-*> branch is a row with its
    # word + key — the panel renders those as CLICKABLE leaves that
    # write the slot the render gate reads (the debug path equals the
    # production path). `key` stays RAW (memoized per document version);
    # the panel interpolates it against the live runtime.
    class StateDebug
      class TreeNode
        getter text : String          # row label: "card · class=card-list"
        # The markup element's PATH — its widget id when the element
        # carries no explicit id= (the exml renderers use
        # `id: attrs["id"]? || node.path`): the states panel's row pick
        # marks THAT id as inspecting (Context#set_inspecting) so the
        # widget lights up on screen.
        getter path : String
        # The explicit id= attr, when present (interpolated at pick
        # time — it may be a {slot}).
        getter id_attr : String?
        getter key : String?          # the branch's in= ("devices" / nil)
        getter word : String?         # STATE_WORDS for <state-*> rows
        getter children : Array(TreeNode)

        def initialize(@text, @path, @id_attr = nil, @key = nil,
                       @word = nil)
          @children = Array(TreeNode).new
        end
      end

      class Row
        getter label : String           # display: "devices" / "(page)"
        getter slot : String            # what the gate reads/writes
        getter words : Array(String)    # STATE_WORDS the markup declares

        def initialize(@label, @slot)
          @words = Array(String).new
        end

        def add(word : String) : Nil
          @words << word unless @words.includes?(word)
        end
      end

      property trees = [] of TreeNode
      property rows = {} of String => Row
      # The element REGIONS of the frame being rendered (path → the
      # element's flow band, filled by Renderer#render_body): most
      # markup elements render as Ui REGIONS with no widget id of
      # their own (columns, custom containers like card/appbody), so
      # the inspecting overlay (Context#paint_inspecting_overlays)
      # reads here for them — Memory#widget_rects only covers
      # widgets that interact under an explicit id.
      property element_rects = {} of String => Rect
      # The root runtime of the last fill — the panel writes through it.
      property rt : Runtime?
      # Debug PINS (slot → word): values the user pinned from the
      # states panel. #render_routes_body reapplies them AFTER the
      # app's per-frame publish and BEFORE the walk — a controller
      # that republishes its state slot every frame (the real app's
      # publish_store) would otherwise mask the pinned value. The
      # panel releases a pin when the user picks the same word again.
      property pins = {} of String => String

      def record(label : String, slot : String, word : String) : Nil
        (rows[slot] ||= Row.new(label, slot)).add(word)
      end

      def clear : Nil
        trees.clear
        rows.clear
        element_rects.clear
      end
    end

    # Walks the tree every frame, dispatching to the regular egui.cr
    # widgets. One Renderer instance should live across frames: it
    # remembers the last editor child-Ui id to drive focus-follows-tab.
    class Renderer
      @last_editor_id : String? = nil

      # Custom element handlers: name → render proc. Registered per
      # application with `#on` — the extension point that keeps the
      # built-in vocabulary closed but the total one open. The handler
      # receives everything: the node (attrs/children/path — resample
      # from the store through rt.interpolate itself), the ui/ctx to
      # render anything, and this renderer (`render_each` walks the
      # element's children — custom containers).
      alias CustomHandler = Node, Ui, Context, Runtime, Renderer ->

      @custom = {} of String => CustomHandler
      # File context for file-referencing tags (`<img src=…>`): the
      # last document rendered through #render_routes — a relative
      # src resolves against its dirname (HTML document semantics).
      getter doc_path : String? = nil
      @warned_custom = Set(String).new
      # flex-only attrs (align/justify/gap) on a plain <box> — one warn
      # per node+attr, the render-time twin of the linter rule
      @warned_box_flex_only = Set(String).new
      # data-* values that cannot ride a selector (not identifier-
      # shaped) — one warn per node+attr
      @warned_data_attrs = Set(Tuple(String, String)).new
      # extra <svg> children of a <button> (only the first is the
      # icon — Button paints one leading glyph)
      @warned_button_extra_svg = Set(String).new
      @warned_button_icon = Set(String).new
      @warned_state_values = Set(String).new
      # Tag names registered through `#component` — their handlers
      # manage their own bind= contract (Component#bind_seed), so the
      # generic BoundRuntime wrap in #render_custom skips them.
      @component_tags = Set(String).new
      # Retained-subtree bookkeeping (see #subtree_generation): the
      # per-path appearance generation, the paths rendered LAST frame
      # and the ones rendered so far THIS frame (rotated in
      # #render_routes — the per-frame entry point)
      @subtree_gens = {} of String => Int32
      @subtree_last = Set(String).new
      @subtree_cur = Set(String).new
      # The states inspector's data: the memoized markup TREE of every
      # page (keyed by the page's path — the walk is static, inactive
      # branches included), invalidated with the other memos on a
      # document version bump.
      @state_tree_memo : Hash(String, StateDebug::TreeNode) = {} of String => StateDebug::TreeNode
      # Hotkeys markup bound LAST frame (`hotkey=` from `@keyup.enter`
      # and friends): lapsed at every #render_routes — only the keys
      # of nodes visible THIS frame re-bind during the walk, so a
      # hidden node frees its key (Vue unmounts the listener).
      @markup_hotkeys = Set(Hotkey).new
      # Template refs: this frame's named widgets (`id="go"` in
      # markup) → their Response (rect, clicked?, hovered?, …) — the
      # app reads them after rendering via #ref. Cleared at every
      # #render_routes; a widget not rendered this frame leaves no
      # stale entry.
      @refs = {} of String => Response

      # The Response of the widget that carried `id="name"` in the
      # last rendered frame (nil = no such widget / not rendered).
      def ref(name : String) : Response?
        @refs[name]?
      end

      # Register a handler for a custom element name:
      #
      #   renderer.on("fps_meter") do |node, ui, ctx, rt, r|
      #     ctx.request_repaint
      #     ui.label("FPS: #{"%.1f" % ctx.fps}")
      #   end
      #
      # ...and `<fps_meter/>` in markup renders it. A name that IS a
      # builtin works too — the handler overrides the builtin (custom
      # dispatch runs before the built-in one), so any plain word can
      # be claimed. `if`/`unless` and visibility work like any
      # built-in element.
      def on(name : String, &handler : CustomHandler) : Nil
        @custom[name] = handler
      end

      # Register a Component: its class-derived element name becomes a
      # custom element whose handler seeds the store (`setup`), publishes
      # live values (`update`) and walks the component's template.
      #   renderer.component(Counter.new)
      def component(comp : Component) : Nil
        @component_tags << comp.element_name
        on(comp.element_name) do |node, ui, ctx, rt, r|
          comp.render_with(node, ui, ctx, rt, r)
        end
      end
      # Register every page/modal of the document with the router and
      # render the current route's tree (the router itself decides what
      # is on screen). `if`/`unless` on a page gate its registration —
      # a modal declared only while a confirmation is pending. `disabled`
      # turns a page OFF instead: it is not registered at all, so the
      # dead-page lint never flags it (unreachable by design, not by a
      # missing transition — see Egui::Redirects).
      def render_routes(ctx : Context, doc : Document, rt : Runtime) : Nil
        render_routes(ctx, {doc}, rt)
      end

      # The multi-document spelling: every page of every document
      # registers in ONE routed frame (the app/pages convention — one
      # exml file per page group, e.g. app/pages/{main,settings}.exml).
      # Page ids must be unique across the set (the router is keyed by
      # them) — then widget ids are too: a page's node path carries its
      # id, so pages from different files never collide.
      def render_routes(ctx : Context, docs : Enumerable(Document),
                        rt : Runtime) : Nil
        Egui::Bench.span("exml.render_routes") do
          render_routes_body(ctx, docs.to_a, rt)
        end
      end

      private def render_routes_body(ctx : Context, docs : Array(Document),
                                     rt : Runtime) : Nil
        @refs.clear # refs describe the frame being rendered
        @doc_path = docs.first?.try(&.path) # base file context for <img src=…>
        # The router's navigation lock covers the slot idiom too: while
        # locked, the standard navigation slots are frozen — every
        # write (ios-row nav=, sub-page back=, bottom-nav bind=, app
        # actions) is a soft no-op, so the current screen stays on.
        # "page"/"tab" are the idiom's names (Nav's default slot, the
        # ios/mobile markup); a custom slot name is frozen by hand
        # (Runtime#freeze) — and the Nav orchestrator guards the switch
        # itself against the router lock.
        if (router = ctx.router?) && router.locked?
          rt.freeze("page")
          rt.freeze("tab")
        else
          rt.unfreeze("page")
          rt.unfreeze("tab")
        end
        # Авто-repaint (velour-components.md, этап 3): записи в стор,
        # сделанные во время обхода (хендлеры, bind write-back),
        # означают, что разметка читала устаревшие значения — кадр
        # планируется сам, без ручного request_repaint в приложении.
        # Считаются только изменившиеся записи, так что стационарный
        # кадр (тот же wifi_value публикуется каждый кадр) цикла не
        # создаёт.
        writes_before = rt.total_writes
        # rotate the presence sets: generations bump for nodes that
        # were absent last frame but are back now
        @subtree_last, @subtree_cur = @subtree_cur, @subtree_last
        @subtree_cur.clear
        # The states inspector's registry describes THIS frame's visible
        # pages (filled below in the page loop): cleared first, so a
        # page routed away leaves no rows behind.
        ctx.state_debug.clear
        ctx.state_debug.rt = rt
        # A hot-reloaded document invalidated every folded key and
        # every static name list — same paths may map to new markup.
        # The guard FOLDS the versions of the whole set: any document's
        # bump invalidates (conservative — the memos are keyed by node
        # paths, unique per page id across the set).
        fold = docs.sum(&.version)
        if fold != @doc_version
          @doc_version = fold
          @key_memo.clear
          @key_names.clear
          @state_tree_memo.clear
          @row_cacheable.clear
          @row_deps.clear
          @page_blocks.clear
        end
        # The markup-edge scan runs on the FIRST frame too (a fresh
        # document's version is 0 — same as @doc_version's start, so
        # the memo guard above never fires for it): nil = never
        # scanned. Hot reload rescans (a removed href's edge stays
        # declared — conservative, see #scan_markup_edges).
        if fold != @markup_version
          @markup_version = fold
          docs.each { |d| scan_markup_edges(d) }
        end
        # The documents' inline <style> rules: applied once per
        # document version (nil = never), re-applied after a hot
        # reload or a theme swap (a fresh StyleSheet). The previous
        # rules un-apply first, so a rule DELETED from the file falls
        # back to the theme/app value beneath it.
        docs.each { |d| ensure_doc_styles(ctx, d) }
        # Last frame's markup hotkeys lapse; visible nodes re-bind
        # theirs during the walk (bind_hotkey below)
        @markup_hotkeys.each { |hk| ctx.hotkeys.unbind(hk) }
        @markup_hotkeys.clear
        # The states panel's debug pins (state_inspector.cr): reapplied
        # AFTER the app's per-frame publish, BEFORE the walk — a
        # controller republishing its state slot every frame (the real
        # app's publish_store) would otherwise mask a value the user
        # pinned from the panel.
        unless (pins = ctx.state_debug.pins).empty?
          pins.each { |slot, word| rt.strings[slot] = word }
        end
        ctx.routes do |r|
          docs.each do |doc|
            doc.pages.each do |page|
              next unless visible?(page, rt)
              next if page_disabled?(page, rt)
              id = rt.interpolate(page.ref_name || "")
              if page.kind.modal?
                on_act = page.on_button
                on_button = ->(label : String) {
                  rt.strings["_modal_button"] = label
                  rt.fire(on_act.not_nil!) if on_act
                }
                # Мемо-блок страницы (m2-gc): env замыкания r.page
                # захватывает стабильные (page/ctx/rt/self) ссылки —
                # создавался заново каждую страницу каждый кадр. Копия
                # page в локал обязательна: переменная цикла живёт в
                # слоте блока each и мутирует между итерациями.
                p = page
                mblock = (@page_blocks[p]? || begin
                  b = ->(ui : Egui::Ui) {
                    record_state_debug(p, ctx, rt)
                    render_children(p, ui, ctx, rt)
                  }
                  @page_blocks[p] = b
                  b
                end)
                r.modal(id, title: interp(page.title_attr, rt),
                  buttons: page.buttons_list,
                  on_button: on_act ? on_button : nil, &mblock)
              else
                d = doc # closure-local: the loop var mutates
                p = page
                pblock = (@page_blocks[p]? || begin
                  # The page's OWN document is the file context while
                  # it renders (<img src> resolves against it) and the
                  # base its layout resolves from.
                  b = ->(ui : Egui::Ui) {
                    @doc_path = d.path
                    record_state_debug(p, ctx, rt)
                    render_page_body(p, d, ui, ctx, rt)
                  }
                  @page_blocks[p] = b
                  b
                end)
                r.page(id, title: interp(page.title_attr, rt),
                  header: page.page_header?, scroll: page.page_scroll?,
                  &pblock)
              end
            end
          end
        end
        ctx.request_repaint if rt.total_writes != writes_before
      end

      # The exml half of the redirects table: every LITERAL `href=`
      # in the document declares a transition edge (see
      # Egui::Redirects). Called once per document version from
      # #render_routes_body — before Context#end_frame runs the
      # dead-page lint, so the markup edges are in place for it.
      # Declare-only: a hot reload that REMOVES an href leaves the
      # old edge behind (conservative — can only under-report dead
      # pages, never invent them).
      private def scan_markup_edges(doc : Document) : Nil
        doc.pages.each { |page| scan_markup_edges_of(page) }
        # Inline layouts navigate too (their href= edges join the
        # table); layout FILES are scanned at load (#load_layout_doc).
        doc.layouts.each_value { |l| scan_markup_edges_of(l) }
      end

      # Apply a document's <style> rules when needed: the first frame,
      # a hot reload (doc.version moved) or a theme swap (a fresh
      # StyleSheet — the old sheet is discarded, every journal is
      # void). The previous rules un-apply first, so a rule DELETED
      # from the file falls back to the theme/app value beneath it.
      # Per DOCUMENT: the main document (from #render_routes_body) and
      # layout FILES in use (from #render_page_body) each keep their
      # own journal — a layout's styles are document-wide like any
      # other document's.
      private def ensure_doc_styles(ctx : Context, doc : Document) : Nil
        if ctx.stylesheet.object_id != @doc_style_sheet
          # A theme swap replaced the sheet — the journals' targets are
          # gone (nothing to restore on the old sheet); start over.
          @doc_style_sheet = ctx.stylesheet.object_id
          @doc_styles.each_value(&.reset)
        end
        st = (@doc_styles[doc] ||= DocStyleState.new)
        return if st.version == doc.version
        unapply_doc_styles(ctx, st)
        st.version = doc.version
        return unless style_doc = doc.style_doc

        style_doc.classes.each do |path, cls|
          apply_doc_style_class(ctx, st, path, nil, cls.vars)
          cls.states.each do |state, vars|
            apply_doc_style_class(ctx, st, path, state, vars)
          end
        end
        style_doc.media.each do |cond, classes|
          classes.each do |path, cls|
            apply_doc_style_class(ctx, st, path, nil, cls.vars, cond.to_s)
            cls.states.each do |state, vars|
              apply_doc_style_class(ctx, st, path, state, vars, cond.to_s)
            end
          end
        end
        style_doc.elements.each_value do |entry|
          entry.vars.each do |key, value|
            ctx.set_id_style(entry.id, key, value, nil)
            st.elements << {entry.id, nil, key}
          end
          entry.states.each do |state, vars|
            vars.each do |key, value|
              ctx.set_id_style(entry.id, key, value, state)
              st.elements << {entry.id, state, key}
            end
          end
        end
        style_doc.keyframes.each do |name, track|
          unless st.keyframes.any? { |n, _| n == name }
            st.keyframes << {name, ctx.stylesheet.keyframe_track?(name)}
          end
          ctx.stylesheet.keyframes(name, track)
        end
      end

      private def apply_doc_style_class(ctx : Context, st : DocStyleState,
                                        path : String,
                                        state : String?, vars : StyleVars,
                                        media : String? = nil) : Nil
        return if vars.empty?
        selector = state ? "#{path}:#{state}" : path
        vars.each do |key, value|
          # Media rules never capture a prev: the media layer did not
          # exist before the document (same as Ecss::Session).
          prev = media ? nil : ctx.stylesheet.resolve(path, state)[key]?
          st.applied << {path, state, key, media, prev}
          ctx.stylesheet.rule(selector, StyleVars{key => value}, media)
        end
      end

      # Put the journaled keys back: the pre-document value when there
      # was one (a theme/app rule), a plain unset otherwise.
      private def unapply_doc_styles(ctx : Context, st : DocStyleState) : Nil
        st.applied.each do |path, state, key, media, prev|
          selector = state ? "#{path}:#{state}" : path
          if prev
            ctx.stylesheet.rule(selector, StyleVars{key => prev})
          else
            ctx.stylesheet.unset(selector, key, media)
          end
        end
        st.elements.each do |id, state, key|
          ctx.clear_id_style(id, key, state)
        end
        st.keyframes.each do |name, prev|
          if prev
            ctx.stylesheet.keyframes(name, prev)
          else
            ctx.stylesheet.remove_keyframes(name)
          end
        end
        st.applied.clear
        st.elements.clear
        st.keyframes.clear
      end

      private def scan_markup_edges_of(node : Node) : Nil
        if (href = node.attrs["href"]?) && !href.includes?('{') &&
           (route = Route.parse(href))
          Egui::Redirects.declare_markup(route.page_id)
        end
        node.children.each { |c| scan_markup_edges_of(c) }
      end

      # Feed the states inspector (state_inspector.cr): the full markup
      # TREE of this page (memoized per document version — labels are
      # static raw attrs) plus the flat state rows, merged into
      # ctx.state_debug — a STATIC walk, so branches under inactive
      # state-gates are recorded too: the panel can flip a parent state
      # and the hidden children appear in it next frame. `in="devices"`
      # interpolates NOW (it may be a {slot}); a bare <state-…> records
      # the page-level "state" slot.
      private def record_state_debug(page : Node, ctx : Context,
                                     rt : Runtime) : Nil
        tree = (@state_tree_memo[page.path] ||= build_state_tree(page))
        dbg = ctx.state_debug
        dbg.trees << tree
        collect_state_rows(tree, dbg, rt)
      end

      # One row per element: the tag plus the most identifying attr; a
      # <state-*> branch carries its word + key. ASCII-only labels —
      # the runtime font subset carries no typographic separators
      # (the middle dot renders as tofu).
      private def build_state_tree(node : Node) : StateDebug::TreeNode
        if (word = node.state_gate)
          key = node.repeat_in
          tn = StateDebug::TreeNode.new("state-#{word}: #{key || "(page)"}",
            node.path, nil, key, word)
        else
          hint = node.attrs["id"]? || node.attrs["title"]? ||
                 node.attrs["text"]? || node.attrs["bind"]? ||
                 node.attrs["class"]? || node.attrs["in"]?
          label = hint ? "#{node.name}: #{truncate_label(hint)}" : node.name
          tn = StateDebug::TreeNode.new(label, node.path,
            node.attrs["id"]?)
        end
        node.children.each { |c| tn.children << build_state_tree(c) }
        tn
      end

      private def truncate_label(s : String, max = 28) : String
        return s if s.size <= max
        "#{s[0, max - 3]}..."
      end

      private def collect_state_rows(tn : StateDebug::TreeNode,
                                     dbg : StateDebug, rt : Runtime) : Nil
        if (word = tn.word)
          if (raw_key = tn.key)
            key = rt.interpolate(raw_key)
            dbg.record(key, "#{key}_state", word) unless key.empty?
          else
            dbg.record("(page)", "state", word)
          end
        end
        tn.children.each { |c| collect_state_rows(c, dbg, rt) }
      end

      # Page body: layout sections (menubar/central/statusbar) go to
      # their ctx panels, everything else renders inline.
      private def render_children(page : Node, ui : Ui, ctx : Context,
                                  rt : Runtime) : Nil
        page.children.each do |child|
          case child.kind
          when .menu_bar?
            ctx.menu_bar { |bar| render_menu_bar(child, bar, ctx, rt) }
          when .central?
            ctx.central_panel(child.panel_id) do |panel|
              # Scrollable by default: a page's markup lists content
              # top-down and must stay reachable when the window runs
              # short — the ScrollArea reserves its strip up front and
              # shows the bar only when the content actually overflows
              # (inner scroll sinks — textareas — still take the wheel
              # first; see ScrollArea).
              panel.scroll_area do |scroll|
                # Scroll-container tags (`<vscroll>`/`<hscroll>`) manage
                # their own ScrollArea and run the band flow themselves
                # (exml_scroll.cr → render_flow) — banding them HERE
                # would run render_flow twice on the same node with two
                # different inner Ui (один ключ состояния, два
                # контекста: таблица второго уровня собиралась на
                # чужом измерении). Оpaque render: их widget всё
                # сделает сам.
                if child.name == "vscroll" || child.name == "hscroll"
                  render(child, scroll, ctx, rt)
                else
                  render_flow(child, scroll, ctx, rt)
                end
              end
            end
          when .statusbar?
            ctx.bottom_panel(child.panel_id) do |panel|
              render_children_of(child, panel, ctx, rt)
            end
          else
            render(child, ui, ctx, rt)
          end
        end
      end

      private def render_children_of(node : Node, ui : Ui, ctx : Context,
                                     rt : Runtime) : Nil
        return if flow_children_band2(node.path, node.children, ui, ctx, rt,
          false, ui)
        node.children.each { |c| render(c, ui, ctx, rt) }
      end

      # Public child walk for CUSTOM containers: a handler that claimed
      # a `<my_panel>` element lays out its own chrome, then walks the
      # element's children through the regular dispatch.
      def render_each(node : Node, ui : Ui, ctx : Context, rt : Runtime) : Nil
        return if flow_children_band2(node.path, node.children, ui, ctx, rt,
          false, ui)
        node.children.each { |c| render(c, ui, ctx, rt) }
      end

      # ── layouts (the Rails layout — see Document#layouts) ─────────────
      #
      # A page whose controller (#layout) or `layout=` attribute names a
      # wrapper renders the LAYOUT's children instead of its own, with
      # every <yield/> in that walk splicing the page's own children in
      # place — the shared-chrome idiom (one menubar markup, many pages).

      # The page node whose children <yield/> renders while a layout
      # walk is in progress (nil = no layout wraps the frame).
      @yield_page : Node? = nil
      # Layout files by {page document, name}: the main doc resolves
      # inline <layout id> first (checked fresh per frame), then files
      # next to it — loaded once, hot-reloaded like the main document.
      # A nil value memoizes a known-miss (re-probed for new files).
      @layout_docs = {} of {Document, String} => Document?
      # Names already warned about (missing layout — warn-once).
      @warned_layouts = Set(String).new

      # Render one routed page WITH its layout: the wrapper's children
      # walk in place of the page's, <yield/> splices the page in. A
      # page without a layout (nil name, or resolution failed —
      # warn-once, soft) renders exactly as before.
      private def render_page_body(page : Node, doc : Document, ui : Ui,
                                   ctx : Context, rt : Runtime) : Nil
        name = page_layout_name(page, ctx, rt)
        if name && !name.empty? && (ldoc = layout_doc_for(name, doc))
          # A layout FILE reloads itself (the app drives only the main
          # document); an inline layout rides the main doc's reload.
          ldoc.reload_if_changed unless ldoc.same?(doc)
          lnode = ldoc.layout(name)
          if lnode.nil? # a hot reload dropped the wrapper — render bare
            render_children(page, ui, ctx, rt)
            return
          end
          unless ldoc.same?(doc)
            # A layout FILE's <style> rules apply document-wide like the
            # main document's — the same journal machinery, per doc.
            ensure_doc_styles(ctx, ldoc)
          end
          @yield_page = page
          begin
            render_children(lnode, ui, ctx, rt)
          ensure
            @yield_page = nil
          end
        else
          render_children(page, ui, ctx, rt)
        end
      end

      # The layout name for a page this frame: the bound
      # PageController's #layout wins (programmatic declaration, the
      # Rails rule), else the page's `layout=` attribute — both may be
      # dynamic ({slots} interpolate like every attr). A controller
      # with no opinion (nil) falls through to the markup.
      private def page_layout_name(page : Node, ctx : Context,
                                   rt : Runtime) : String?
        if (ctrl = ctx.router?
             .try(&.page_controller(rt.interpolate(page.ref_name || "")))) &&
           (name = ctrl.layout)
          return name
        end
        page.layout_attr.try { |raw| rt.interpolate(raw) }
      end

      # The document a layout NAME resolves to: an inline <layout id>
      # in the page's own document first, else a layout FILE — Rails
      # folder semantics from the PROJECT ROOT (the nearest ancestor
      # with an octo.yml): "menubar" → app/layouts/menubar.exml (the
      # convention), then assets/layouts/menubar.exml (the legacy
      # home), then <name>.exml beside the root or the document's dir
      # (the name may be a path INTO the layouts folder:
      # "common/my" → app/layouts/common/my.exml; a .exml suffix or
      # an absolute path is a file path as-is). Loaded once and
      # memoized per {document, name}; hot-reloaded each frame while
      # in use. Nil (warn-once) when nothing matches.
      private def layout_doc_for(name : String, doc : Document) : Document?
        return doc if doc.layouts.has_key?(name)
        key = {doc, name}
        if (hit = @layout_docs[key]?)
          return hit
        end
        found = load_layout_doc(name, doc)
        @layout_docs[key] = found
        if found.nil? && @warned_layouts.add?(name)
          Log.warn "exml: layout \"#{name}\" not found for" \
                   " \"#{doc.path || "?"}\" — app/layouts/<name>.exml," \
                   " assets/layouts/<name>.exml or <name>.exml at the" \
                   " project root, or an inline" \
                   " <layout id=\"#{name}\">; page renders bare"
        end
        found
      end

      # Probe the layout-file candidates for `name` and load the first
      # that exists (Assets.read? — disk or the embedded copy). Rails
      # semantics: the NAME may be a path INTO the layouts folder —
      # "common/my" → app/layouts/common/my.exml. The bases: the
      # PROJECT ROOT (the nearest ancestor with an octo.yml — the app/
      # convention first, then the legacy assets/ home, then the loose
      # <name>.exml) and the document's own dir (document-local
      # <dir>/layouts, HTML document semantics like <img src>). A
      # ".exml" suffix (or an absolute path) is a FILE path as-is.
      # Nil when nothing matches; a loaded file without a top-level
      # <layout> also fails (warn-once — the grammar mistake is
      # invisible otherwise).
      private def load_layout_doc(name : String, doc : Document) : Document?
        return nil unless dir = doc.path.try { |p| File.dirname(p) }
        root = layout_root(doc)
        if name.starts_with?('/')
          candidates = [name]
        elsif name.ends_with?(".exml")
          candidates = ["#{dir}/#{name}", "#{root}/#{name}"]
        else
          candidates = [
            "#{root}/app/layouts/#{name}.exml",   # the convention
            "#{root}/assets/layouts/#{name}.exml", # the assets/ home
            "#{dir}/layouts/#{name}.exml",         # document-local
            "#{root}/#{name}.exml",
            "#{dir}/#{name}.exml",
          ]
        end
        candidates.uniq!
        candidates.each do |cpath|
          next unless Assets.read?(cpath)
          ldoc = Document.load(cpath)
          if ldoc.layouts.empty?
            if cpath == candidates.last &&
               @warned_layouts.add?("nofirst:#{cpath}")
              Log.warn "exml: layout file #{cpath} has no top-level" \
                       " <layout> — the wrapper element is required"
            end
            next
          end
          # The layout's literal href= edges join the redirects table
          # (a shared menubar is a shared navigation surface).
          ldoc.layouts.each_value { |l| scan_markup_edges_of(l) }
          return ldoc
        end
        nil
      end

      # The PROJECT ROOT of a document: the nearest ancestor directory
      # (its own included) carrying an octo.yml — the octo project
      # marker. Falls back to the document's dir when there is none
      # (plain framework apps, spec tmp files — then only the
      # document-local candidates apply). Memoized per document: the
      # walk stats a handful of dirs once, not per frame.
      @layout_roots = {} of Document => String

      private def layout_root(doc : Document) : String
        if (hit = @layout_roots[doc]?)
          return hit
        end
        root = dir = File.dirname(doc.path.not_nil!)
        8.times do
          if File.file?(File.join(dir, "octo.yml"))
            root = dir
            break
          end
          parent = File.dirname(dir)
          break if parent == dir
          dir = parent
        end
        @layout_roots[doc] = root
        root
      end

      # ── dynamic `<box>` attributes ──────────────────────────────────
      # A `{placeholder}` value re-resolves from the store every frame
      # (dynamic fills — per-row cover gradients — and computed
      # extents/offsets); a static value keeps the parse-time field.

      # CSS main-axis auto margins (`margin-top: auto` in a column
      # flex, `margin-left: auto` in a row): carried by the child's
      # ecss class as the string "auto" — Flex distributes the line's
      # free space onto them (a sticky footer pins to the bottom).
      # One flex item of a `<box flex>` container: a `<flex-item>`
      # carries its own grow/shrink/basis/order/align; every other
      # child is a plain item whose ecss class may hold main-axis
      # `margin: auto` (Flex distributes the line's free space onto
      # it — a sticky footer's `margin-top: auto` pins it to the
      # container's bottom). Shared by the children loop and the
      # state-gate splice above.
      private def flex_child_item(f, node : Node, item : Node,
                                  ctx : Context, rt : Runtime) : Nil
        min_main = flex_item_min_main(item, node.box_row, ctx, rt)
        if item.kind.flex_item?
          f.child(grow: item.flex_grow, shrink: item.flex_shrink,
            basis: item.flex_basis || :auto, order: item.flex_order,
            align_self: Flex.parse_cross_align(item.flex_align_self),
            min_main: min_main) do |cell|
            item.children.each { |cc| render(cc, cell, ctx, rt) }
          end
        else
          msa, mea = main_margin_autos(item, node.box_row, ctx)
          f.child(margin_main_start_auto: msa,
            margin_main_end_auto: mea,
            min_main: min_main) do |cell|
            render(item, cell, ctx, rt)
          end
        end
      end

      # CSS §9.9 step 4: the item's EXPLICIT `min-width` (row flex) /
      # `min-height` (column flex) — the floor the resolved flexible
      # length never sinks below, read off the item's own ecss class
      # chain. A plain number only (points): relative lengths (%/vw)
      # have no containing block to resolve against at declaration
      # time, so they stay unset here (the widget still floors its own
      # natural size with them via Widget#styled_size).
      private def flex_item_min_main(item : Node, row : Bool,
                                     ctx : Context, rt : Runtime) : Float64?
        cls = item.attrs["class"]?
        return nil unless cls && !cls.includes?('{')
        vars = ctx.stylesheet.resolve_chain(["*", cls])
        key = row ? "min_width" : "min_height"
        if (v = vars.f64?(key)) && v > 0.0
          v
        end
      end

      private def main_margin_autos(node : Node, row : Bool,
                                    ctx : Context) : Tuple(Bool, Bool)
        return {false, false} unless node.kind.box?
        cls = node.attrs["class"]?
        return {false, false} unless cls
        vars = ctx.stylesheet.resolve_chain(["*", cls])
        {
          vars.str?(row ? "margin.left" : "margin.top") == "auto",
          vars.str?(row ? "margin.right" : "margin.bottom") == "auto",
        }
      end

      private def box_attr_fill(node : Node, rt : Runtime) : Color32 | Gradient?
        raw = node.attrs["fill"]?
        if raw && raw.includes?('{')
          Exml.parse_box_color(rt.interpolate(raw)) || node.box_fill
        else
          node.box_fill
        end
      end

      # `data-*` attrs → `[name=value]` selector tokens (ECSS v2
      # attribute selectors, ECSS_v2.md §2.1): the styling channel for
      # markup-driven state — a rule like `.track[data-state=playing]`
      # repaints the element when the store slot flips, no code. The
      # HTML convention: data-* is the styling-hook namespace; every
      # other attr stays semantic (min=, bind=, text=…). Values may
      # hold `{slots}` (interpolated per frame); identifier-shaped
      # only — the internal path form is dot/space-delimited —
      # anything else warns once and drops.
      private def data_attr_tokens(node : Node, rt : Runtime) : Array(String)?
        tokens = nil
        node.attrs.each do |k, v|
          next unless k.starts_with?("data-")
          value = v.includes?('{') ? rt.interpolate(v) : v
          unless attr_value?(value)
            unless @warned_data_attrs.includes?({node.path, k})
              @warned_data_attrs << {node.path, k}
              STDERR.puts "exml: data-attr #{k}=#{value.inspect} at " \
                          "#{node.path} is not a selector value " \
                          "(letters/digits/-/_ only) — ignored"
            end
            next
          end
          (tokens ||= [] of String) << "[#{k}=#{value}]"
        end
        tokens.try(&.sort!)
      end

      private def attr_value?(value : String) : Bool
        !value.empty? && value.each_char.all? do |c|
          c.ascii_letter? || c.number? || c == '-' || c == '_'
        end
      end

      # class= + data-* → the v2 class-vocabulary string the cascade
      # expands (class tokens + `[attr=value]` tokens; nil when the
      # element has neither). PUBLIC: custom `widget` handlers build
      # their element_class through the same bridge as the built-in
      # tags — the app's generic button tag feeds its data-variant/
      # data-size tokens into the cascade without knowing the rule
      # spellings.
      #
      # `class="{slot}"` is store-interpolatable like fill/width/height:
      # a dynamic class string (selected-tab accents, per-row colors)
      # re-resolves every frame through #interpolate's cache.
      def class_with_attrs(node : Node, rt : Runtime) : String?
        raw = node.box_class
        cls = if raw && raw.includes?('{')
                rt.interpolate(raw)
              else
                raw
              end
        attrs = data_attr_tokens(node, rt)
        return cls if attrs.nil? || attrs.empty?
        joined = attrs.join(' ')
        (cls && !cls.empty?) ? "#{cls} #{joined}" : joined
      end

      private def box_attr_len(node : Node, rt : Runtime, key : String,
                               fallback : String?) : String?
        raw = node.attrs[key]?
        raw && raw.includes?('{') ? rt.interpolate(raw) : fallback
      end

      BOX_POSITIONS = {"absolute" => :absolute, "relative" => :relative,
                       "fixed" => :fixed, "sticky" => :sticky} of String => Symbol

      # `position`/`top`/`right`/`bottom`/`left`/`z` — the CSS placement
      # vocabulary `Ui#box`/`Ui#flex` already speak (see #box_positioning).
      # Each offset is a px number, a StyleLength string ("50%") or a
      # `{placeholder}` — the values pass through as strings.
      private def box_positioning_attrs(node : Node, rt : Runtime)
        position = node.attrs["position"]?.try do |v|
          BOX_POSITIONS[rt.interpolate(v)]?
        end
        top = right = bottom = left : String? = nil
        if position || node.attrs["top"]? || node.attrs["right"]? ||
           node.attrs["bottom"]? || node.attrs["left"]?
          top = node.attrs["top"]?.try { |v| rt.interpolate(v) }
          right = node.attrs["right"]?.try { |v| rt.interpolate(v) }
          bottom = node.attrs["bottom"]?.try { |v| rt.interpolate(v) }
          left = node.attrs["left"]?.try { |v| rt.interpolate(v) }
        end
        z = node.attrs["z"]?.try { |v| rt.interpolate(v).to_i? }
        {position: position, top: top, right: right, bottom: bottom,
         left: left, z: z}
      end

      private def render_menu_bar(node : Node, bar : Ui, ctx : Context,
                                  rt : Runtime) : Nil
        node.children.each do |menu|
          next unless menu.kind.menu?
          bar.menu_button(rt.interpolate(menu.label_attr || "?")) do |m|
            menu.children.each do |item|
              next unless item.kind.menu_item?
              next unless visible?(item, rt)
              m.menu_item(rt.interpolate(item.label_attr || "?"),
                hotkey: item.hint_attr.try { |h| rt.interpolate(h) }) do
                fire_named(item.on_click, rt)
                # `href=` on a menu row — the same markup-declared
                # transition as a button's (see Egui::Redirects).
                if (href = item.attrs["href"]?) && (router = ctx.router?)
                  router.route_to(rt.interpolate(href))
                end
              end
            end
          end
        end
      end

      # The per-widget dispatch — the hot path (microseconds per page).
      # Off-band culling lives in the band tables now (render_flow /
      # NO_MUTATIONS, этапы 4–5): FlowTable picks the visible band and
      # the id-prefix bases skip the rest in O(1) — the per-path
      # `@culled` replay hash (below-clip subtree extents recorded by
      # the full walk) is retired, its work is taken by the buffer.
      # `Ui#cull_subtree` stays for virtual rows / composited scroll.
      def render(node : Node, ui : Ui, ctx : Context, rt : Runtime) : Nil
        render_body(node, ui, ctx, rt)
      end

      # ── band rendering (NO_MUTATIONS, этап 4) ───────────────────────
      #
      # Результат обхода потока <central> — ДАННЫЕ: FlowTable
      # (flow_table.cr). Холодный путь (первый кадр, смена версии
      # контента/ширины, периодическая ревалидация): полный обход с
      # capture'ом каждого top-level ребёнка central'а в рабочий буфер.
      # Band-кадр: lower_bound находит полосу, рендерятся только
      # пересекающие её дети ПЛЮС sticky-дети (position:sticky
      # всплывает обратно во вьюпорт — в потоке полосы их нет,
      # пропуск стёр бы прилипший бокс со второго кадра); child_counter
      # сеется префиксной id-базой (пропущенные блоки не сдвигают id
      # видимых — Memory-состояние переживает прокрутку), полный
      # экстент синтезируется из таблицы (ScrollArea измеряет content
      # size из inner.min_rect).
      #
      # Версия контента — {store-writes, stylesheet version, doc
      # version}: ЛЮБАЯ запись в стор инвалидирует таблицу целиком
      # (динамическая страница живёт на холодном пути — та же цена,
      # что и раньше; статическая получает полосу). Страховка от
      # нетрекаемых изменений layout (async <img> грузится и меняет
      # высоту без записи в стор — урок cull-записей 403fa2a):
      # периодическая ревалидация — раз в REVALIDATE_FRAMES кадров
      # холодный ход переснимает поток и сверяет дрифт (расхождение →
      # явная пересборка, счётчик exml.band.miss).
      #
      # Откат: EGUI_EXML_BAND=0. EXML_REVALIDATE переопределяет период
      # ревалидации (тесты сети).
      REVALIDATE_FRAMES = (ENV["EXML_REVALIDATE"]? || "90").to_i

      @@exml_band : Bool = ENV["EGUI_EXML_BAND"]? ? ENV["EGUI_EXML_BAND"] != "0" : true

      def self.exml_band=(v : Bool) : Bool
        @@exml_band = v
      end

      def self.exml_band? : Bool
        @@exml_band
      end

      # Состояние band-потока — PER FLOW ROOT (по пути узла-контейнера):
      # render_flow зовётся вложенно (central → vscroll → …), общий
      # слот затирался соседним уровнем (вложенный walk_flow дочищал
      # capture родителя — смешанная таблица), поэтому каждый
      # скролл-контейнер ведёт свою таблицу/версию/возраст.
      private class BandFlow
        property table : FlowTable? = nil
        # Сплющенное дерево детей flow-корня (node_table.cr): строится
        # рядом с таблицей на холодном кадре, sticky-вердикты и
        # структурные запросы (дети монолита) читаются из него.
        property nodes : NodeTable? = nil
        property version : UInt64 = 0
        property width : Float64 = -1.0
        property age : Int32 = 0
        property sticky : Array(Int32) = [] of Int32
        property capture : Array(FlowEntry) = Array(FlowEntry).new(256)
      end

      @band_flows : Hash(String, BandFlow) = {} of String => BandFlow

      # Листовой sticky-вердикт: exml `position=` attr или цепочка ecss
      # классов с `position: sticky`. Поддеревьевый вердикт считается
      # пост-ордером при сплющивании (NodeTable#sticky?) — рекурсии и
      # hash-мемо на hot-пути больше нет.
      private def node_sticky?(node : Node, ctx : Context) : Bool
        return true if node.kind.box? &&
                       node.attrs["position"]? == "sticky"
        return false unless node.kind.box?
        cls = node.box_class
        return false unless cls && !cls.empty?
        ctx.stylesheet.resolve_chain(["*", cls]).str?("position") == "sticky"
      end

      # ── раскрытие монолита (band leaves) ────────────────────────────
      # Обёртка `<vscroll><box class="body">…` (appicon_gallery и родня):
      # весь контент — в ОДНОМ ребёнке потока, L0-таблица из одной
      # записи выбирает его целиком и band ничего не экономит. Тогда
      # строится ВТОРАЯ таблица — дети монолита, — а ход монолита по
      # детям на band-кадре идёт через фильтр: в полосе — рендер,
      # вне полосы — cull-реплей с id-базой. Wrapper рендерится своим
      # обычным обработчиком (фон/padding/стили родные); sticky-дети
      # L1 всегда в отрисовке. Кэпшур L1 — на холодных и
      # ревалидационных кадрах (те же version/width, что у L0);
      # фильтр включается только при свежей L1.
      @band2_table : FlowTable? = nil
      @band2_path : String = ""
      @band2_version : UInt64 = 0
      @band2_width : Float64 = -1.0
      @band2_sticky : Array(Int32) = [] of Int32
      @band2_capture : Array(FlowEntry) = Array(FlowEntry).new(64)
      @band2_armed : Bool = false
      @band2_capture_on : Bool = false

      # Кандидат на раскрытие: ребёнок потока, несущий весь контент
      # (один-два детей, один из них выше полутора вьюпортов, и у него
      # есть что индексировать). Возвращает индекс в kids.
      private def band2_candidate(table : FlowTable, kids : Array(Node),
                                  ui : Ui, nodes : NodeTable?) : Int32?
        vh = ui.clip.max.y - ui.clip.min.y
        return nil unless vh > 0.0 && table.size <= 2
        found = nil
        table.entries.each_with_index do |e, i|
          next unless e.h.to_f64 >= vh * 1.5
          return nil if found # два монолита — не расширяем
          if (nt = nodes) && e.node < nt.size
            # Структура — из NodeTable: без касания heap-дерева.
            return nil unless nt.has_children?(e.node.to_i32!) &&
                              nt.child_count(e.node.to_i32!) > 1
          else
            kid = kids[e.node]?
            return nil unless kid && kid.children.size > 1
          end
          found = e.node.to_i32
        end
        found
      end

      private def band2_prepare(table : FlowTable, kids : Array(Node),
                                ui : Ui, nodes : NodeTable?,
                                version : UInt64, width : Float64) : Nil
        @band2_armed = false
        @band2_capture_on = false
        ci = band2_candidate(table, kids, ui, nodes) || return
        path = kids[ci].path
        t = @band2_table
        fresh = t && t.confirmed && @band2_path == path &&
                @band2_version == version && @band2_width == width &&
                t.size == kids[ci].children.size
        @band2_path = path
        if fresh
          @band2_armed = true
        else
          @band2_capture_on = true
        end
      end

      private def band2_settle(kids : Array(Node), nodes : NodeTable?,
                               ctx : Context, version : UInt64,
                               width : Float64) : Nil
        return unless @band2_capture_on
        @band2_capture_on = false
        @band2_armed = false
        return if @band2_capture.empty?
        t = @band2_table
        fresh = t && @band2_version == version && @band2_width == width &&
                t.size == @band2_capture.size
        drifted = fresh && (tbl = t) &&
                  FlowTable.drifted?(tbl.entries, @band2_capture)
        if drifted || !fresh
          built2 = FlowTable.build(@band2_capture, width)
          @band2_table = built2
          @band2_version = version
          @band2_width = width
          @band2_sticky.clear
          ci = kids.index { |k| k.path == @band2_path }
          if (ci2 = ci) && (nt = nodes) && ci2 < nt.size &&
             nt.has_children?(ci2)
            # sticky-дети монолита — из NodeTable (диапазон детей +
            # пост-ордерный бит поддерева), без рекурсии по heap-дереву.
            base = nt.children_range(ci2).begin
            nt.children_range(ci2).each do |j|
              @band2_sticky << (j - base) if nt.sticky?(j)
            end
          end
          Egui::Bench.count("exml.band2.miss") if drifted
          Egui::Bench.count("exml.band2.miss") unless t
          Egui::Bench.count("exml.band2.gap") if built2.integrity_violations > 0
        elsif (tbl2 = t) && !tbl2.confirmed
          tbl2.confirmed = true
        end
        @band2_capture.clear
      end

      # Ход детей контейнера под фильтром/кэптурой L1. true — вызов
      # ЗАМЕНИЛ обычный цикл (вызывающий обработчик дальше детей не
      # идёт). `markers` — структурные :first-child/:last-child
      # метки по исходному индексу (как в полном обходе).
      private def flow_children_band2(path : String, kids : Array(Node),
                                      ui : Ui, ctx : Context, rt : Runtime,
                                      markers : Bool, marker_ui : Ui) : Bool
        return false unless @band2_armed || @band2_capture_on
        return false unless @band2_path == path
        if @band2_armed && (tbl = @band2_table) && !@band2_capture_on
          off = ui.scroll_port.try(&.offset.y) || 0.0
          off_x = ui.scroll_port.try(&.offset.x) || 0.0
          from, till = tbl.band_range(ui.clip.min.y + off, ui.clip.max.y + off)
          kids.each_with_index do |c, i|
            e = tbl.entries.unsafe_fetch(i)
            # Восстановить входящее flow-состояние ребёнка: коррекция
            # #apply_flow_gap на allocate_space зависит от хвостового
            # margin ПРЕДЫДУЩЕГО брата — на band-кадре это пропущенный
            # вне полосы сосед, его margin в состоянии не лежит —
            # поэтому он снят в таблице (pack_state) и ставится здесь.
            ui.flow_prev_v = e.prev_margin
            ui.flow_started = (i > 0)
            if markers
              marker_ui.pending_first_child = (i == 0)
              marker_ui.pending_last_child = (i == kids.size - 1)
            end
            if (i >= from && i < till) || @band2_sticky.includes?(i)
              ui.cursor = Pos2.new(e.x - off_x, e.y - off)
              ui.child_counter = tbl.id_base(i)
              render(c, ui, ctx, rt)
              Egui::Bench.count("exml.band2.block")
            else
              # Скип: курсор — на конец потока ребёнка, id-span вперёд;
              # min_rect — по НАРИСОВАННОЙ границе (фантомная длина
              # потока зажигала бы скроллбар — урок painted_height).
              ui.cursor = Pos2.new(e.x - off_x, e.y + e.h - off)
              ui.child_counter += e.id_span
              bottom = (e.y + e.bottom_delta - off).to_f64
              top_w = (e.y - off).to_f64
              ui.min_rect = ui.min_rect.union(Rect.from_min_size(
                Pos2.new(e.x - off_x, top_w),
                Vec2.new(ui.max_rect.width, {bottom - top_w, 0.0}.max)))
              Egui::Bench.count("exml.band2.skip")
            end
          end
          if markers
            marker_ui.pending_first_child = false
            marker_ui.pending_last_child = false
          end
          return true
        end
        # Кэпшур L1: холодный/ревалидационный кадр, дети идут целиком.
        off = ui.scroll_port.try(&.offset.y) || 0.0
        off_x = ui.scroll_port.try(&.offset.x) || 0.0
        kids.each_with_index do |c, i|
          if markers
            marker_ui.pending_first_child = (i == 0)
            marker_ui.pending_last_child = (i == kids.size - 1)
          end
          y0 = ui.cursor.y
          x0 = ui.cursor.x
          c0 = ui.child_counter
          prev_margin = ui.flow_prev_v
          render(c, ui, ctx, rt)
          @band2_capture << FlowEntry.new(
            (y0 + off).to_f32!, (ui.cursor.y - y0).to_f32!,
            (ui.child_counter - c0).to_u32!, i.to_u32!,
            (x0 + off_x).to_f32!,
            (c.name.hash & 0xFF).to_u8!, 0_u8, 0_u16,
            FlowEntry.pack_state(ui.min_rect.max.y - y0, prev_margin))
        end
        if markers
          marker_ui.pending_first_child = false
          marker_ui.pending_last_child = false
        end
        true
      end

      # Версия контента: записи в стор, версия стилей (хот-релоад/
      # тема) и версия документа. hash кортежа — без аллокаций.
      private def band_version(ctx : Context, rt : Runtime) : UInt64
        {rt.total_writes, ctx.stylesheet.version, @doc_version}.hash.to_u64!
      end

      # Диспетчер потока скролл-контента: band-кадр или холодный ход.
      # Публичный: зовётся и из центрального скролла (render_children),
      # и из widget-тегов скролл-контейнеров (`vscroll` в
      # exml_scroll.cr) — таблица строится на контенте КАЖДОГО
      # вертикального скролла, а не только центрального.
      def render_flow(parent : Node, ui : Ui, ctx : Context,
                      rt : Runtime) : Nil
        kids = parent.children
        return render_children_of(parent, ui, ctx, rt) if kids.empty?
        width = ui.available_width
        version = band_version(ctx, rt)
        sp = ui.scroll_port
        off = sp.try(&.offset.y) || 0.0
        off_x = sp.try(&.offset.x) || 0.0
        st = @band_flows[parent.path] ||= BandFlow.new
        table = st.table
        hot = @@exml_band && table && table.confirmed &&
              st.version == version && st.width == width &&
              table.size == kids.size
        if hot && (t = table) && st.age < REVALIDATE_FRAMES
          st.age += 1
          band2_prepare(t, kids, ui, st.nodes, version, width)
          render_band(t, st, kids, ui, ctx, rt, off, off_x)
          band2_settle(kids, st.nodes, ctx, version, width)
        else
          # Холодный ход (первый кадр / версия / ревалидация): если L0
          # уже указывает на монолита, кэпшур L1 вооружается ДО хода —
          # дети идут целиком, settle после.
          if hot && (t = table)
            st.age = 0
            band2_prepare(t, kids, ui, st.nodes, version, width)
          end
          walk_flow(parent, kids, ui, ctx, rt, version, width, off, off_x, st)
          band2_settle(kids, st.nodes, ctx, version, width) if hot
        end
      end

      private def render_band(t : FlowTable, st : BandFlow, kids : Array(Node),
                              ui : Ui, ctx : Context, rt : Runtime,
                              off : Float64, off_x : Float64) : Nil
        Egui::Bench.span("exml.band") do
          from, till = t.band_range(ui.clip.min.y + off, ui.clip.max.y + off)
          (from...till).each { |i| render_band_child(t, kids, ui, ctx, rt, i, off, off_x) }
          # sticky-дети всегда в отрисовке: их бокс всплывает обратно
          # во вьюпорт (Ui#sticky_shift), в потоке полосы их нет.
          st.sticky.each do |i|
            render_band_child(t, kids, ui, ctx, rt, i, off, off_x) if i < from || i >= till
          end
          Egui::Bench.count("exml.band.frames") if till > from
        end
        # Полный экстент из таблицы по НАРИСОВАННОЙ границе (см.
        # FlowTable#painted_height — синтез по длине потока давал
        # фантомные 6px и зажигал скроллбар там, где полный обход его
        # не рисовал). Курсор уходит на длину потока.
        top_w = t.top - off
        ui.min_rect = ui.min_rect.union(Rect.from_min_size(
          Pos2.new(t.entries[0].x - off_x, top_w),
          Vec2.new(ui.max_rect.width, t.painted_height)))
        ui.cursor = Pos2.new(ui.cursor.x, top_w + t.total_height)
      end

      private def render_band_child(t : FlowTable, kids : Array(Node),
                                    ui : Ui, ctx : Context, rt : Runtime,
                                    i : Int32, off : Float64, off_x : Float64) : Nil
        e = t.entries[i]
        ui.cursor = Pos2.new(e.x - off_x, e.y - off)
        ui.child_counter = t.id_base(i)
        render(kids[e.node], ui, ctx, rt)
        Egui::Bench.count("exml.band.block")
      end

      private def walk_flow(parent : Node, kids : Array(Node), ui : Ui,
                            ctx : Context, rt : Runtime, version : UInt64,
                            width : Float64, off : Float64, off_x : Float64,
                            st : BandFlow) : Nil
        st.capture.clear
        Egui::Bench.span("exml.walk") do
          kids.each_with_index do |child, i|
            y0 = ui.cursor.y
            x0 = ui.cursor.x
            c0 = ui.child_counter
            render(child, ui, ctx, rt)
            st.capture << FlowEntry.new(
              (y0 + off).to_f32!, (ui.cursor.y - y0).to_f32!,
              (ui.child_counter - c0).to_u32!, i.to_u32!,
              (x0 + off_x).to_f32!,
              (child.name.hash & 0xFF).to_u8!, 0_u8, 0_u16,
              FlowEntry.pack_state(ui.min_rect.max.y - y0, ui.flow_prev_v))
          end
        end
        t = st.table
        same = t && st.version == version && st.width == width &&
               t.size == kids.size
        # Дрифт при НЕизменившейся версии — нетрекаемое изменение
        # layout (async-картинка и т.п.): явная пересборка, счётчик
        # ловит частоту (норма — 0 на стационаре). Неподтверждённая
        # таблица (первый кадр меряет поток коряво — см.
        # FlowTable#confirmed) на повторном снятии либо подтверждается,
        # либо пересобирается — и только после подтверждения ведёт
        # band-рендер.
        drifted = same && (tbl = t) &&
                  FlowTable.drifted?(tbl.entries, st.capture)
        if drifted || !same
          Egui::Bench.count("exml.band.miss") if drifted
          Egui::Bench.count("exml.band.miss") unless t
          built = FlowTable.build(st.capture, width)
          st.table = built
          st.version = version
          st.width = width
          # NodeTable строится рядом с таблицей: одна версия контента —
          # одно чтение дерева (см. node_table.cr). sticky-дети — биты
          # из таблицы вместо рекурсии с hash-мемо.
          nt = NodeTable.build(kids) { |n| node_sticky?(n, ctx) }
          st.nodes = nt
          st.sticky.clear
          kids.each_with_index do |c, i|
            st.sticky << i if nt.sticky?(i)
          end
          Egui::Bench.count("exml.band.gap") if built.integrity_violations > 0
        elsif (tbl = t) && !tbl.confirmed
          tbl.confirmed = true
        end
        st.age = 0
        # Shadow-поиск полосы (контроль эквивалентности на холодном
        # пути): выборка сверяется с реальными рендерами детей в
        # bench-отчёте (span'ы/widgets).
        Egui::Bench.span("exml.band.search") do
          st.table.try do |t2|
            in_band = false
            t2.band(ui.clip.min.y + off, ui.clip.max.y + off) do
              Egui::Bench.count("exml.band.block")
              in_band = true
            end
            Egui::Bench.count("exml.band.frames") if in_band
          end
        end
      end

      # row/column С классом или box-хромом — настоящий бокс? HTML
      # паритет: в браузере class никогда не игнорируется, а элемент
      # с классом — стилизованный div. Голые row/column остаются
      # прозрачными pass-through (группировка вёрстки, нулевой оверхед).
      private def row_column_is_box?(node : Node) : Bool
        return true if node.attrs["class"]?
        {"fill", "border", "rounding", "padding"}.any? { |a| node.attrs[a]? }
      end

      # Рендер CSS-бокса: путь <box> и «стилизованных» row/column
      # (см. row_column_is_box?). elem_direction — семантика ЭЛЕМЕНТА
      # (row/column), когда явного direction-атрибута нет: <row
      # class="..."> горизонтален, <column class="..."> вертикален.
      private def render_box_element(node : Node, ui : Ui, ctx : Context,
                                     rt : Runtime,
                                     elem_direction : Symbol? = nil) : Nil
        margin = node.box_padding.try { |p| Vec2.new(p, p) }
        dir_attr = node.attrs["direction"]?
        if node.box_flex
          # Flexbox container (Ui#flex): `direction`/`wrap`/`justify`/
          # `align`/`gap` are the CSS spellings, `width`/`height` the
          # definite extents a column flex needs. `<flex-item>`
          # children carry per-child grow/shrink/basis/order/align;
          # every other child is a plain flex item.
          wrap_sym = case (w = node.attrs["wrap"]?)
                     when "wrap", "true"            then :wrap
                     when "wrap-reverse"             then :wrap_reverse
                     else                                 :nowrap
                     end
          # `fill`/`width`/`height`/position offsets are store-
          # interpolatable: a `{placeholder}` value re-resolves every
          # frame (dynamic gradients from the data — e.g. per-row
          # covers), a static one keeps the parse-time cache.
          box_fill = box_attr_fill(node, rt)
          box_w = box_attr_len(node, rt, "width", node.box_width)
          box_h = box_attr_len(node, rt, "height", node.box_height)
          pos = box_positioning_attrs(node, rt)
          ui.flex(
            direction: Flex.parse_direction(
              dir_attr || elem_direction.try(&.to_s)),
            wrap: wrap_sym,
            justify: Flex.parse_justify(node.box_justify),
            align: Flex.parse_cross_align(node.box_align),
            gap: node.box_gap.try { |g| Vec2.new(g, g) },
            columns: node.box_grid,
            fill: box_fill, stroke: node.box_stroke,
            # rounding only when EXPLICIT: an unpainted flex wrapper
            # with a rounding must not rounded-clip its subtree (an
            # SDF mask per flex container per frame — the ring
            # overflows on flex-heavy trees)
            rounding: node.attrs["rounding"]? ? node.box_rounding : 0.0,
            margin: margin,
            style_class: class_with_attrs(node, rt),
            width: box_w, height: box_h,
            position: pos[:position], top: pos[:top],
            right: pos[:right], bottom: pos[:bottom],
            left: pos[:left], z: pos[:z]) do |f|
            node.children.each do |c|
              if c.kind.flex_item?
                flex_child_item(f, node, c, ctx, rt)
              elsif c.state_gate && visible?(c, rt)
                # A state gate is layout-TRANSPARENT inside a flex
                # container: its children are the flex items, not
                # the wrapper (a browser never inserts a node
                # between a flex container and its items — the
                # converter's page-level `<state-*>` wrapper must
                # not break `margin.top: auto` pinning a sticky
                # footer to the column's bottom). The gate still
                # gates: an inactive branch (the plain `else` below)
                # renders nothing inside its cell, like before.
                c.children.each { |g| flex_child_item(f, node, g, ctx, rt) }
              else
                flex_child_item(f, node, c, ctx, rt)
              end
            end
          end
        else
          # Flex-only vocabulary on a plain box: Ui#box has no
          # align/justify/gap — they are silently dropped here. The
          # linter flags the same markup statically; this warn-once
          # covers apps that never lint their markup.
          unless node.box_flex
            %w(justify align gap).each do |a|
              key = "#{node.path}:#{a}"
              if node.attrs[a]? && !@warned_box_flex_only.includes?(key)
                @warned_box_flex_only << key
                STDERR.puts "exml: <box> #{a}=\"#{node.attrs[a]}\" ignored" \
                            " (flex-only — add flex=\"true\") at #{node.path}"
              end
            end
          end
          pos = box_positioning_attrs(node, rt)
          # <row> без direction — горизонтален, <column> — вертикален
          # (elem_direction); явный direction-атрибут сильнее.
          row = dir_attr == "row" ||
                (dir_attr.nil? && elem_direction == :row)
          ui.box(row ? :row : :column,
            wrap: node.box_wrap, fill: box_attr_fill(node, rt),
            stroke: node.box_stroke, rounding: node.box_rounding,
            margin: margin, style_class: class_with_attrs(node, rt),
            position: pos[:position], top: pos[:top],
            right: pos[:right], bottom: pos[:bottom],
            left: pos[:left], z: pos[:z],
            width: box_attr_len(node, rt, "width", node.box_width),
            height: box_attr_len(node, rt, "height", node.box_height)) do |b|
            # CSS structural pseudo-classes: mark the boundary
            # children before they render (Ui#box folds the
            # :first-child/:last-child state layer in).
            total = node.children.size
            unless flow_children_band2(node.path, node.children, b, ctx, rt,
                true, b)
              node.children.each_with_index do |c, i|
                b.pending_first_child = (i == 0)
                b.pending_last_child = (i == total - 1)
                render(c, b, ctx, rt)
                b.pending_first_child = false
                b.pending_last_child = false
              end
            end
          end
        end
      end

      # render_body's public face: the ELEMENT-REGION bracket around
      # the dispatch below. The band the element's rendering advanced
      # the flow cursor (or grew min_rect) over is the element's
      # on-screen extent — recorded for the states panel's inspecting
      # overlay: containers (column/card/appbody/…) carry no widget
      # id, Memory#widget_rects can't see them. Only the real pass
      # records (a measure pass lays out provisionally); an element
      # that rendered nothing visible keeps no rect — no ghost box.
      def render_body(node : Node, ui : Ui, ctx : Context,
                      rt : Runtime) : Nil
        return unless visible?(node, rt)
        return unless style_visible?(node, ctx, rt)
        bind_hotkey(node, ui, ctx, rt)
        y0 = ui.cursor.y
        x0 = ui.max_rect.min.x
        x1 = ui.max_rect.max.x
        begin
          render_body_dispatch(node, ui, ctx, rt)
        ensure
          unless ui.measuring?
            y1 = {ui.cursor.y, ui.min_rect.bottom}.max
            if y1 > y0 + 0.1
              ctx.state_debug.element_rects[node.path] =
                Rect.new(Pos2.new(x0, y0), Pos2.new(x1, y1))
            end
          end
        end
      end

      def render_body_dispatch(node : Node, ui : Ui, ctx : Context,
                               rt : Runtime) : Nil

        # Custom vocabulary has PRIORITY over builtins: a handler
        # registered for a name runs even when that name is a
        # built-in element (`on("label")` claims `<label>`). No
        # hyphen/naming convention is required to add an element.
        if (handler = custom_handler?(node))
          render_custom(node, ui, ctx, rt, handler)
          return
        end

        case node.kind
        in .menu_bar?
          # layout sections only render through render_children
          render_children(node, ui, ctx, rt)
        in .page?, .modal?, .central?, .statusbar?
          render_children(node, ui, ctx, rt)
        in .menu?
          # a bare menu outside a menubar renders as a plain column
          render_children_of(node, ui, ctx, rt)
        in .partial?, .use?, .template?, .style?, .layout?
          # parse-time only: spliced/lifted/collected away above; a
          # leftover (a partial defined mid-tree, a nested <layout>)
          # renders nothing — the linter flags it
        in .yield?
          # The layout's content hole: while a layout walk wraps the
          # page, the page's children render HERE (Rails' <%= yield %>).
          # Clearing the slot for the duration keeps a stray <yield>
          # in the page's own content from recursing into itself.
          if (yp = @yield_page)
            @yield_page = nil
            begin
              render_children(yp, ui, ctx, rt)
            ensure
              @yield_page = yp
            end
          else
            if @warned_layouts.add?("yield")
              Log.warn "exml: <yield> outside a layout — renders" \
                       " nothing (the content hole only exists while a" \
                       " layout wraps the page; see <layout>)"
            end
          end
        in .repeat?
          render_repeat(node, ui, ctx, rt)
        in .row?
          # HTML-паритет: row/column С классом (или box-хромом) —
          # настоящий CSS-бокс, как div: фон/паддинги/скругление из
          # class-цепочки ecss работают. Без хрома — исторический
          # прозрачный pass-through (группировка вёрстки).
          if row_column_is_box?(node)
            render_box_element(node, ui, ctx, rt, :row)
          else
            ui.horizontal { |h| node.children.each { |c| render(c, h, ctx, rt) } }
          end
        in .column?
          if row_column_is_box?(node)
            render_box_element(node, ui, ctx, rt, :column)
          else
            node.children.each { |c| render(c, ui, ctx, rt) }
          end
        in .state?
          # a passed state branch is a transparent pass-through: the
          # children flow into the parent Ui exactly like a column's.
          # The gate itself already ran — visible?, before the dispatch.
          node.children.each { |c| render(c, ui, ctx, rt) }
        in .form?
          # `<form>` — the validation scope (form.cr): paints nothing,
          # lays out nothing (children flow like a column's); inputs
          # register against the pushed form id, and a
          # `type="submit"` button inside gates on them below.
          form_id = Id.from(node.path)
          ctx.push_form(form_id)
          begin
            node.children.each { |c| render(c, ui, ctx, rt) }
          ensure
            ctx.pop_form
          end
        in .box?
          render_box_element(node, ui, ctx, rt)
        in .flex_item?
          # Outside a flex box the wrapper is transparent — children
          # render into the plain flow (the linter flags the usage).
          node.children.each { |c| render(c, ui, ctx, rt) }
        in .heading?
          # The tag's semantic name is a style PART: rules spell the
          # ecss twin of the HTML h1 selector ("body.heading" in
          # appicon_gallery.ecss) while the base "label" chain stays.
          # class= lands on element_class, same as <label> (a heading
          # with class used to drop it silently).
          lbl = Egui::Label.new(
            Egui::RichText.new(text_of(node, rt)).heading(ui.style.font_size))
          lbl.part("heading")
          lbl.element_class = class_with_attrs(node, rt)
          ref_set(node, ui.add(lbl))
        in .label?
          ctx.request_repaint if node.live
          # HTML `<s>`/`<del>`/`<u>`: the `strike`/`underline` attrs
          # ("true"/"false" or a `{slot}` template — resolved per
          # frame, unlike the parse-time Node flags) raise the run
          # decoration flags (Label#strikethrough/underline). The CSS
          # spelling is the ecss `text_decoration` var.
          # data-* attrs also force the Label-instance path (a styled
          # attr-driven label needs the element_class channel, like a
          # classed one).
          cls = class_with_attrs(node, rt)
          if (deco = node.attrs["strike"]? || node.attrs["strikethrough"]? ||
                          node.attrs["underline"]?) || cls
            lbl = Egui::Label.new(text_of(node, rt),
              wrap: node.label_wrap, align: node.label_align)
            lbl.strikethrough if truthy_attr?(node, rt, "strike") ||
                                   truthy_attr?(node, rt, "strikethrough")
            lbl.underline if truthy_attr?(node, rt, "underline")
            # HTML class= (+ data-* tokens) на метке
            lbl.element_class = cls
            ref_set(node, ui.add(lbl))
          else
            ref_set(node, ui.label(text_of(node, rt),
              wrap: node.label_wrap,
              align: node.label_align))
          end
        in .button?
          # The icon channel: `<button><svg …/></button>` (the HTML
          # converter's `<a class="btn"><svg/> Text</a>`) — the FIRST
          # svg child is the leading icon (`Button#icon`), sized by its
          # width attr. `ui.button` would do for the text-only case,
          # but the icon needs the Button instance. An ICON-ONLY button
          # (svg child, no text attr — HTML `<button><svg/></button>`)
          # gets an empty label: the "?" default is the missing-text
          # tripwire for text buttons, noise next to an icon.
          # icon_kids — an icon-carrying button (svg child OR icon
          # attr): an empty label default, not the "?" missing-text
          # tripwire (an ICON-ONLY button is a legitimate shape).
          icon_kids = node.children.any? { |c| c.name == "svg" } ||
                      !node.attrs["icon"]?.to_s.empty?
          button = Egui::Button.new(
            text_of(node, rt, icon_kids ? "" : "?"), id: node.path)
          # HTML class= (+ data-* tokens) на кнопке
          button.element_class = class_with_attrs(node, rt)
          wire_button_icon(node, button)
          wire_button_icon_attr(node, button, rt)
          if ref_set(node, ui.add(button)).clicked?
            # `type="submit"` inside a `<form>`: the click only fires
            # through a VALID form — a blocked attempt marks the form
            # attempted instead (fields reveal their `:invalid` state;
            # HTML submit semantics, minus the navigation). Outside a
            # form, or without the type, the button behaves as always.
            if node.button_type == "submit" &&
               (form_id = ctx.current_form_id)
              if ctx.form_inputs_invalid?(form_id)
                ctx.mark_form_attempted(form_id)
              else
                fire_named(node.on_click, rt)
              end
            else
              fire_named(node.on_click, rt)
            end
            # `href="main/settings"` — the markup-declared transition
            # (the exml half of the redirects table, see
            # Egui::Redirects): a click moves the router after the
            # named action. Router-less apps (no ctx.routes) ignore
            # it. An interpolated href navigates too — it just cannot
            # be declared statically, so it cross-check-warns once.
            if (href = node.attrs["href"]?) && (router = ctx.router?)
              router.route_to(rt.interpolate(href))
            end
          end
        in .separator?
          ui.separator
        in .progress?
          frac = rt.float(node.bind_key || "")
          ref_set(node, ui.progress_bar(frac.clamp(0.0, 1.0),
            text: node.text_attr.try { |t| rt.interpolate(t) }))
        in .slider?
          key = node.bind_key || ""
          on_act = node.on_change
          ref_set(node, ui.slider(rt.float(key, node.slider_min),
            (node.slider_min..node.slider_max)) do |v|
            rt.floats[key] = v
            rt.fire(on_act.not_nil!) if on_act
          end)
        in .checkbox?
          key = node.bind_key || ""
          on_act = node.on_change
          ref_set(node, ui.checkbox(rt.bool(key),
            rt.interpolate(node.text_attr || ""), id: node.path) do |v|
            rt.bools[key] = v
            rt.fire(on_act.not_nil!) if on_act
          end)
        in .toggle?
          key = node.bind_key || ""
          on_act = node.on_change
          ref_set(node, ui.toggle_button(rt.bool(key),
            id: node.path) do |v|
            rt.bools[key] = v
            rt.fire(on_act.not_nil!) if on_act
          end)
        in .open_file?, .save_file?
          render_file_picker(node, ui, ctx, rt, save: node.kind.save_file?)
        in .input?
          key = node.bind_key || ""
          on_act = node.on_change
          # v-model.number (numeric="true"): the float slot — display
          # round-trips through Float#to_s, a half-typed "3." is not
          # clobbered (TextEdit owns its buffer); unparseable text
          # just doesn't write. trim strips the write-back.
          shown = node.numeric ? rt.float(key).to_s : rt.string(key)
          # password: literal true/false or a `{slot}` (one shared
          # markup where only some fields are secrets)
          secret = node.input_password.try { |p| rt.interpolate(p) == "true" } || false
          ref_set(node, ui.text_edit_singleline(shown,
            hint: node.hint_attr, focus_id: node.focus_id,
            password: secret,
            required: node.input_required,
            pattern: node.input_pattern) do |t|
            t = t.strip if node.trim
            if node.numeric
              if (f = t.to_f?)
                rt.floats[key] = f
                rt.fire(on_act.not_nil!) if on_act
              end
            else
              rt.strings[key] = t
              rt.fire(on_act.not_nil!) if on_act
            end
          end)
        in .textarea?
          render_textarea(node, ui, ctx, rt)
        in .combo?
          key = node.bind_key || ""
          on_act = node.on_change
          # `:options="list"` (desugared to options="{list}") reads a
          # LIST slot the app publishes (rt.lists) — the dynamic
          # counterpart of the parse-time literal split. Missing slot:
          # warn-once and an empty list (the placeholder row).
          opts = node.combo_options
          if lkey = node.options_key
            if list = rt.list?(lkey)
              opts = list
            else
              unless @warned_custom.includes?("list:#{lkey}")
                @warned_custom << "list:#{lkey}"
                STDERR.puts "exml: options=\"{#{lkey}}\" — no such list" \
                            " slot; publish it as rt.lists[\"#{lkey}\"]"
              end
            end
          end
          ui.combo_box(node.path, rt.string(key), opts) do |opt|
            rt.strings[key] = opt
            rt.fire(on_act.not_nil!) if on_act
          end
        in .markdown?
          ref_set(node, ui.markdown(text_of(node, rt),
            base_dir: node.base_dir))
        in .window_frame?
          # The stock client-side chrome: one line, the style's default
          # caption (title + buttons). Draws its own top panel — the
          # node must come FIRST among the page's children so the
          # app's panels lay out below the caption.
          Egui::WindowFrame.show(ctx, interp(node.title_attr, rt) || "",
            frame_style_of(node, rt))
        in .window_frame_custom?
          render_window_frame_custom(node, ui, ctx, rt)
        in .window?
          # A movable floating window (ctx.window) — the desktop page
          # idiom as markup: children render inside, the title bar and
          # the resize grip come with it. The title interpolates (a
          # {slot} for live renames); x/y/width are parse-time.
          ctx.window(interp(node.title_attr, rt) || "",
            Egui::Pos2.new(node.win_x, node.win_y),
            width: node.win_width) do |wui|
            node.children.each { |c| render(c, wui, ctx, rt) }
          end
        in .window_button?
          # Only meaningful inside <window-frame-custom> (drawn by the
          # frame walk); reaching here means it sits elsewhere.
          unless @warned_custom.includes?("window_button")
            @warned_custom << "window_button"
            STDERR.puts "exml: <window-button> outside" \
                        " <window-frame-custom> — ignored"
          end
        in .custom?
          # No handler for this name (a registered one never reaches
          # the case — custom dispatch runs before it). The stderr
          # line is ANSI-red: an unhandled tag is a markup error, and
          # a plain line drowns in the regular frame chatter.
          unless @warned_custom.includes?(node.name)
            @warned_custom << node.name
            STDERR.puts "\e[31mexml: no handler for <#{node.name}> — " \
                        "register one with Renderer#on; element" \
                        " skipped\e[0m"
          end
        in .menu_item?
          # a bare item outside a menu renders as a button
          if ui.button(rt.interpolate(node.label_attr || "?"), id: node.path).clicked?
            fire_named(node.on_click, rt)
          end
        end
      end

      # The custom-element handler for this node: instance `#on`
      # first, then the global `widget` registry. Runs BEFORE the
      # built-in dispatch (#render_body), so a registered name wins
      # over its builtin — the linter mirrors this order.
      private def custom_handler?(node : Node) : CustomHandler?
        @custom[node.name]? || Exml.widgets[node.name]?
      end

      # Custom dispatch shared by every handler-claimed node: the
      # retained-subtree replay (a pure custom element replays its
      # whole span from the paint cache — layout, children and paint
      # skipped on a hit), else the plain handler call.
      #
      # The bind= contract (этап 2) for handler-based tags: a `bind=`
      # use site runs the handler against a BoundRuntime — the parent
      # slot seeded as "value", writes echoed into the parent — and
      # the use-site's `on_change=` fires when the parent slot's
      # version moved during the handler. Component-registered tags
      # run their own contract (Component#bind_seed/#bind_writeback)
      # and skip the wrap.
      private def render_custom(node : Node, ui : Ui, ctx : Context,
                                rt : Runtime,
                                handler : CustomHandler) : Nil
        if !@component_tags.includes?(node.name) &&
           (raw_key = node.attrs["bind"]?) && !(key = rt.interpolate(raw_key)).empty?
          before = rt.slot_version(key)
          bound = (@bound_memo[node.path]? ||
                   begin
                     b = BoundRuntime.new(rt)
                     @bound_memo.clear if @bound_memo.size >= 512
                     @bound_memo[node.path] = b
                     b
                   end)
          bound.rebind(key)
          if (skey = custom_subtree_key(node, ui, ctx, rt))
            if node.attrs["appear"]?
              ctx.memory.use_id(Egui::Id.from("#{node.path}/appear"))
            end
            ui.cached_subtree(skey) { handler.call(node, ui, ctx, bound, self) }
          else
            handler.call(node, ui, ctx, bound, self)
          end
          if (act = node.attrs["on_change"]?) && !act.empty? &&
             rt.slot_version(key) != before
            rt.fire(rt.interpolate(act))
          end
          return
        end
        if (skey = custom_subtree_key(node, ui, ctx, rt))
          # An appear run must survive end-frame pruning even on a
          # replay frame (the handler that drives it did not run):
          # a pruned run would make drive() start a fresh one and
          # re-play the entrance animation forever.
          if node.attrs["appear"]?
            ctx.memory.use_id(Egui::Id.from("#{node.path}/appear"))
          end
          ui.cached_subtree(skey) { handler.call(node, ui, ctx, rt, self) }
        else
          handler.call(node, ui, ctx, rt, self)
        end
      end

      # ── retained subtrees for custom elements ─────────────────────
      #
      # FPS_OPTIMIZATION.md §2 applied to custom tags: a handler whose
      # output is a PURE function of (attrs, store, style, region)
      # replays from the paint cache instead of re-running every frame
      # (Ui#cached_subtree does the capture/replay). Opt-in per tag —
      # `widget :panel, cache: true` — because purity is the tag
      # library's promise, not the renderer's to verify: a stateful
      # handler (time-driven visuals, edit state, popups) would freeze
      # on replay. The `cache:` mark doubles as the purity mark for
      # ANCESTOR walks: a cached panel may only contain other marked
      # tags and inert builtins (row/column), never a repeat (row set
      # is dynamic) or a conditional (if=/unless= — structure changes
      # with the store).
      #
      # The key folds everything a pure handler's output depends on:
      # the node's path (site identity — repeat rows re-path per row),
      # every attr of every node in the subtree (dynamic {…} attrs
      # re-interpolated each frame — row content changes miss), the
      # class-resolved style bags (object identity — a rule/look change
      # mints fresh bags, see paint_cache.cr) and the hover/active
      # verdict of the "/hover" interact id (the common on_click
      # convention of tag libraries; absent ids read nil forever).
      # The appear-run PRESENCE fold keeps a re-appearance (back nav)
      # a miss — the handler must run to restart the entrance
      # animation — while a settled run lingering in Memory keeps
      # steady frames hitting.
      #
      # ── memoized fold (push-дифф §8, ч.1) ─────────────────────────
      # The attr fold re-interpolates every dynamic template of the
      # subtree each frame just to learn nothing changed — the walk's
      # remaining value-diff tax. Instead, the store VERSIONS each
      # slot name (Runtime::SlotHash) and the memo records which names
      # the subtree's templates read plus their versions at fold time;
      # when none moved (and the style/document epochs hold), the last
      # fold is returned as-is — the interpolated values are provably
      # identical, so the hash is too. The dependency NAME list is
      # extracted statically from the raw templates (same regex as
      # #interpolate). Row scopes (repeat) never memoize: their store
      # is rebuilt per frame, versions restart. EGUI_PULLDIFF=1 turns
      # the memo off (fold every frame — the pre-push-diff behavior).
      private class KeyMemo
        getter fold : UInt64
        getter cls : String
        getter resolve_id : UInt64
        getter resolve_hover_id : UInt64
        getter names : Array(String)
        getter vers : Array(UInt64)
        getter vals : Array(String)
        getter style_ver : UInt64
        getter doc_ver : UInt64

        def initialize(@fold, @cls, @resolve_id, @resolve_hover_id,
                       @names, @vers, @vals, @style_ver, @doc_ver)
        end
      end

      @key_memo = {} of String => KeyMemo
      @key_names = {} of String => Array(String)
      @bound_memo = {} of String => Exml::BoundRuntime
      @doc_version = 0u64
      # The document version whose href= edges were last scanned
      # (nil = never — see #render_routes_body).
      @markup_version : UInt64? = nil
      # Per-DOCUMENT <style> state (see #ensure_doc_styles): the version
      # last applied and the un-apply journal — one entry per document
      # now that layout FILES carry styles too.
      @doc_styles = {} of Document => DocStyleState
      # The StyleSheet the journals were applied to (a theme swap
      # brings a fresh sheet — every journal is void, all styles
      # re-apply from scratch). See #ensure_doc_styles.
      @doc_style_sheet : UInt64 = 0u64

      # The per-document <style> bookkeeping (the Ecss::Session
      # pattern): every class key with its pre-document value, every
      # element override, every keyframes track — restored when a hot
      # reload drops the rule. `version` is nil until first applied.
      private class DocStyleState
        property version : UInt64? = nil
        property applied = [] of {String, String?, String, String?, StyleValue?}
        property elements = [] of {Id, String?, String}
        property keyframes = [] of {String, KeyframeTrack?}

        # A theme swap voids the journal: the old sheet is discarded,
        # there is nothing to restore — start over (re-apply).
        def reset : Nil
          @version = nil
          @applied.clear
          @elements.clear
          @keyframes.clear
        end
      end

      private def custom_subtree_key(node : Node, ui : Ui, ctx : Context,
                                     rt : Runtime) : UInt64?
        return nil unless Exml.cacheable_tags.includes?(node.name)
        # Only containers: the win is skipping a whole SUBTREE. A
        # childless tag's handler costs about what a replay does —
        # wrapping it would be pure overhead (it still dispatches when
        # its parent panel is not cacheable, e.g. holds a <vis>).
        if node.children.empty?
          Egui::Bench.count("exml.key.leaf")
          return nil
        end
        if node.attrs["scroll"]? # a ScrollArea holds state
          Egui::Bench.count("exml.key.scroll")
          return nil
        end
        # Outside the ambient clip the capture rules would refuse to
        # store anyway (a subtree entry must be fully clip-contained),
        # so a below-the-fold scroll row would MISS forever — paying
        # the key fold and capture bookkeeping on top of the full
        # render. Skip before any of that work: a node starting below
        # the clip, or (with a static height attr) ending above it.
        clip = ui.clip
        if ui.cursor.y >= clip.max.y
          Egui::Bench.count("exml.key.below")
          return nil
        end
        if (hs = node.attrs["h"]?) && (hh = hs.to_f?)
          # известная статическая высота: попытка только у полностью
          # видимого узла (частично видимый ряд никогда не сохранится)
          if ui.cursor.y + hh > clip.max.y || ui.cursor.y + hh <= clip.min.y
            Egui::Bench.count("exml.key.straddle")
            return nil
          end
        end
        unless subtree_pure?(node)
          Egui::Bench.count("exml.key.impure")
          return nil
        end
        cls = (raw = node.attrs["class"]?) ?
                (raw.includes?('{') ? rt.interpolate(raw) : raw) : ""
        # v2 class list: the memo key resolves the canonical combo path
        # (sorted, dotted) — the same spelling class_paths compiles, so
        # a class-list change flips the memo like any rule change.
        cls = cls.split(' ').reject(&.empty?).sort.join('.') if cls.includes?(' ')
        style_ver = ctx.stylesheet.version
        if (memo = key_memo_hit?(node, rt, cls, style_ver))
          Egui::Bench.count("exml.key.memo")
          # HOVERFLICKER-BISECT: interact_epoch убран из ключа. Вернуть:
          # дописать ctx.memory.interact_epoch в оба tuple ниже.
          return {node.path, memo.fold, memo.resolve_id,
                  memo.resolve_hover_id, fold_hover_states(node, ctx),
                  subtree_generation(node)}.hash
        end
        Egui::Bench.count("exml.key.fold")
        fold = fold_subtree(node, rt)
        names = (@key_names[node.path] ||= subtree_dep_names(node))
        @key_memo[node.path] = KeyMemo.new(fold, cls,
          ctx.stylesheet.resolve(cls).object_id,
          ctx.stylesheet.resolve(cls, "hover").object_id,
          names, names.map { |n| rt.slot_version(n) },
          names.map { |n| rt.lookup(n) || "" },
          style_ver, @doc_version)
        {node.path,
         fold,
         ctx.stylesheet.resolve(cls).object_id,
         ctx.stylesheet.resolve(cls, "hover").object_id,
         fold_hover_states(node, ctx),
         subtree_generation(node)}.hash
      end

      # The memo serves this frame iff the subtree's dependencies, the
      # style epoch and the document epoch all hold — the folded attr
      # hash is then provably identical to last frame's. Two check
      # modes, one per store flavor:
      #
      # - a LONG-LIVED store (root, component scopes) compares SLOT
      #   VERSIONS — O(1) hash reads, zero allocations;
      # - a ROW scope (repeat) is rebuilt each frame, its versions
      #   restart — there the dependency VALUES are compared instead
      #   (the same #lookup interpolation resolves through, so equal
      #   values fold to an equal hash; a row's own fields differ per
      #   row and keep rows apart). The value walk is still cheaper
      #   than the fold: unique names, no attr hashing, no templates.
      private def key_memo_hit?(node : Node, rt : Runtime, cls : String,
                                style_ver : UInt64) : KeyMemo?
        return nil if Egui.pull_diff?
        memo = @key_memo[node.path]?
        return nil unless memo
        return nil unless memo.cls == cls &&
                          memo.style_ver == style_ver &&
                          memo.doc_ver == @doc_version
        names = memo.names
        if rt.cache_interpolations?
          i = 0
          while i < names.size
            return nil if rt.slot_version(names[i]) != memo.vers[i]
            i += 1
          end
        else
          i = 0
          while i < names.size
            return nil if (rt.lookup(names[i]) || "") != memo.vals[i]
            i += 1
          end
        end
        memo
      end

      # The slot names a subtree's attr templates read — extracted
      # statically (INTERP_NAME over every attr of every descendant),
      # computed once per path. Must stay in lockstep with what
      # #fold_subtree hashes: every dynamic value it interpolates is
      # resolved through exactly these names.
      private def subtree_dep_names(node : Node) : Array(String)
        names = [] of String
        walk_dep_names(node, names)
        names.uniq!
        names
      end

      private def walk_dep_names(node : Node, names : Array(String)) : Nil
        node.attrs.each_value do |v|
          v.scan(INTERP_NAME) { |m| names << m[1] }
        end
        # if=/unless= читают слоты напрямую (голое имя или {шаблон}) —
        # их имена тоже в мемо, иначе флип слота не бастнет key-memo и
        # фолд вердикта опоздает бы на кадр (см. #fold_subtree).
        {% for cond in %w[if_cond unless_cond] %}
          if (c = node.{{ cond.id }})
            c.scan(INTERP_NAME) { |m| names << m[1] }
            names << c unless c.includes?('{')
          end
        {% end %}
        node.children.each { |c| walk_dep_names(c, names) }
      end

      # The hover/active verdicts of every custom node in the subtree
      # (root included), folded into one UInt64. Child tags paint their
      # own hover feedback (ibtn, chip, navitem …) from their interact
      # id — the root's verdict alone would replay a stale child hover,
      # so any child's flip must re-key the whole subtree. Both id
      # conventions are folded: "#{path}/hover" (the on_click panels)
      # and the bare "#{path}" (ibtn/navitem/chip/…). Absent ids read
      # nil forever (Memory#interaction_state mirrors the verdict
      # deterministically), so pure children cost two hash lookups
      # each and nothing else. Inert row/column containers recurse
      # through (they never interact themselves). The "#{path}/hover"
      # Id is MEMOIZED (see @@row_hover_ids) — composing and hashing
      # it per node per frame was a per-row string churn.
      private def fold_hover_states(node : Node, ctx : Context) : UInt64
        path = node.path
        id = node.id
        hover_id = if (hid = @@row_hover_ids[path]?)
          hid
        else
          @@row_hover_ids.clear if @@row_hover_ids.size >= 8192
          hid = Id.from("#{path}/hover")
          @@row_hover_ids[path] = hid
          hid
        end
        h = ctx.memory.interaction_state(id).hash &
            ctx.memory.interaction_state(hover_id).hash
        node.children.each do |c|
          case c.kind
          when .custom?, .row?, .column?
            h = h &* 1_000_003 &+ fold_hover_states(c, ctx)
          end
        end
        h
      end

      # Appearance generation: bumps every time the node was NOT
      # rendered last frame (a hidden `if=` branch came back, a page
      # re-appeared). Folded into the key, a re-appearance is always a
      # miss — the handler must run to restart its entrance animation
      # (a stale small-cache entry can never serve it; large caches
      # evict, small ones never do). The generation counter itself
      # keeps the appear-run liveness question OUT of the key: a
      # settled run lingering in Memory is fine, and the frame-1 entry
      # (stored before the run existed) can never collide with a
      # steady-frame key again.
      private def subtree_generation(node : Node) : Int32
        path = node.path
        unless @subtree_last.includes?(path)
          @subtree_gens[path] = (@subtree_gens[path]? || 0) + 1
        end
        @subtree_cur << path
        @subtree_gens[path].not_nil!
      end

      # Fold one node's name + attrs (dynamic ones re-interpolated),
      # then its children recursively. UInt64 overflow wraps — the
      # chain is a plain rolling hash, same trade as the paint cache.
      # An if=/unless= node folds its RESOLVED verdict (the branch it
      # shows): a flip changes the fold, the key, the capture — with
      # the cond's slot in the dep-name memo (#walk_dep_names), the
      # memo busts the same frame the slot flips.
      private def fold_subtree(node : Node, rt : Runtime) : UInt64
        h = node.name.hash
        node.attrs.each do |k, v|
          h = h &* 1_000_003 &+ k.hash
          h = h &* 1_000_003 &+
              (v.includes?('{') ? rt.interpolate(v) : v).hash
        end
        if node.if_cond || node.unless_cond
          h = h &* 1_000_003 &+ (visible?(node, rt) ? 1_u64 : 0_u64)
        end
        node.children.each { |c| h = h &* 1_000_003 &+ fold_subtree(c, rt) }
        h
      end

      # The subtree may only hold cacheable custom tags and inert
      # builtins (row/column/box), with no state-gates inside (an
      # appear run is fine: the generation fold + the global animation
      # gate cover the entrance; a `scroll` attr is gated earlier, in
      # #custom_subtree_key).
      private def subtree_pure?(node : Node) : Bool
        # HOVERFLICKER-BISECT: if=/unless= снова запрещены в чистых
        # поддеревьях (старое поведение), box убран из инертных
        # встроенных; state_gate оставлен в запрете (как в
        # #row_children_cacheable?) — меньше реплеев, безопаснее.
        # Вернуть: `return false if node.state_gate`, `.row?, .column?,
        # .box?`.
        return false if node.if_cond || node.unless_cond || node.state_gate
        node.children.all? do |c|
          case c.kind
          when .row?, .column?
            subtree_pure?(c)
          when .custom?
            Exml.cacheable_tags.includes?(c.name) && subtree_pure?(c)
          else
            false
          end
        end
      end

      # `<repeat for="doc" in="docs" key="id">` — the v-for, Python
      # reading order ("repeat for doc in docs"): `for` names the row
      # variable (default "item"), `in` the list slot. One scope per
      # row, the row's fields FLATTENED into it as "doc.<field>" (so
      # `{doc.name}` and `bind` need no changes), plus "_i" (the row
      # index, displayable as {_i}). Children are re-pathed per row —
      # under the `key` field's value when given (stable ids across
      # reorders, Vue's :key lesson), under the index otherwise.
      # Firing an action from a row writes "_i" into the ROOT store
      # first — list actions know which row fired.
      private def render_repeat(node : Node, ui : Ui, ctx : Context,
                                rt : Runtime) : Nil
        over = rt.interpolate(node.repeat_in || "")
        as_name = node.repeat_for || "item"
        key_field = node.repeat_key

        unless rt.rows?(over)
          unless @warned_custom.includes?("repeat:#{over}")
            @warned_custom << "repeat:#{over}"
            STDERR.puts "exml: <repeat in=\"#{over}\"> — no such list" \
                        " slot; publish it as rt.rows[\"#{over}\"]"
          end
          return
        end

        rt.rows?(over).not_nil!.each_with_index do |row, i|
          Egui::Bench.count("exml.row")
          seg = (key_field.try { |kf| row[kf]? } || "i#{i}")
          # Row virtualization (Ui#virtual_row): inside a `virtual:`
          # scroll a row entirely outside the visible band is not built
          # at all — its cached extent is replayed into the flow, so a
          # long feed (logs, chats) costs O(visible) per frame. The key
          # carries the repeat's node path: two repeats in one scroll
          # must not share extent-cache entries. Outside a virtual
          # scroll the call is a plain block — every existing screen
          # renders exactly as before. The scope is built inside the
          # block: skipped rows don't pay for it either.
          row_key = repeat_row_key(node.path, seg)
          ui.virtual_row(row_key) do
            # Retained-row replay: a pure row's whole render (scope,
            # widgets, layout, paint) is captured once and replayed
            # from the paint cache while its inputs hold — the row
            # subtree was the last big steady-frame allocator of
            # virtualized list pages (~2.5 KB per visible row per
            # frame; caught by the alloc log). See #row_subtree_key
            # for the purity rules and the input recipe.
            skey = row_subtree_key(node, row_key, as_name, row, i, rt, ctx)
            if ENV["ROWDEBUG"]?
              STDERR.puts "ROWDBG #{seg} skey=#{skey.try(&.to_s(16))} anims=#{ctx.subtree_animations_running?} pcache=#{ctx.paint_cache.size}"
            end
            if (skey2 = skey)
              ui.cached_subtree(skey2) do |sub|
                scope = ScopedRuntime.new(rt)
                bind_row_scope(scope, node, as_name, row, i)
                node.children_under(row_key).each do |child|
                  render(child, sub, ctx, scope)
                end
              end
            else
              scope = ScopedRuntime.new(rt)
              bind_row_scope(scope, node, as_name, row, i)
              node.children_under(row_key).each do |child|
                render(child, ui, ctx, scope)
              end
            end
          end
        end
      end

      # The scope-string binding of one repeat row (see #render_repeat):
      # the row's fields under "as_name.<field>", the index under "_i"
      # (and the index alias), repeat_index for action dispatch.
      private def bind_row_scope(scope : ScopedRuntime, node : Node,
                                 as_name : String, row : Hash(String, String),
                                 i : Int32) : Nil
        row.each { |k, v| scope.strings[scope_key(as_name, k)] = v }
        scope.strings["_i"] = index_str(i)
        if (alias_name = node.repeat_index_alias)
          scope.strings[alias_name] = index_str(i)
        end
        scope.repeat_index = i
      end

      # ── retained rows for <repeat> ─────────────────────────────────
      #
      # A row's render is a pure function of (template, row data,
      # parent slots, index, style, region) — the same contract
      # #custom_subtree_key gives custom elements, generalized to the
      # builtin row content (labels, boxes, cacheable custom tags).
      # The key is computed WITHOUT building the row scope: the
      # dependency names resolve through a scope-equivalent resolver
      # (row fields under as_name, the index, parent lookups — exactly
      # what ScopedRuntime would answer), so a stationary frame pays
      # a handful of hash lookups per visible row and skips the scope,
      # the widgets and the layout entirely (Ui#cached_subtree
      # replays paint + registration; its own guards handle gestures,
      # focus, animations and clip-straddling refusals).
      #
      # Purity (the row is NOT cached when violated — it renders as
      # before, no regression): no if=/unless=/state- gates and no
      # appear= anywhere inside (their verdicts would need folding
      # through the scope's condition semantics), no scroll-holding
      # tags, only inert builtins (row/column/box/heading/label/
      # separator/progress) and cache: custom tags. Rows carrying
      # stateful widgets (sliders, inputs) or nested repeats render
      # uncached.
      @row_cacheable = {} of String => Bool
      @row_deps = {} of String => Array(RowDep)
      # Мемо-блоки страниц роутера (m2-gc, #render_routes_body): env
      # r.page/r.modal-замыканий создаётся один раз на страницу.
      @page_blocks = {} of Egui::Exml::Node => Proc(Egui::Ui, Nil)

      private def row_children_cacheable?(node : Node) : Bool
        if (c = @row_cacheable[node.path]?)
          return c
        end
        ok = node.children.all? { |child| row_node_cacheable?(child) }
        @row_cacheable.clear if @row_cacheable.size >= 4096
        @row_cacheable[node.path] = ok
        ok
      end

      private def row_node_cacheable?(node : Node) : Bool
        return false if node.if_cond || node.unless_cond || node.state_gate
        return false if node.attrs["appear"]? || node.attrs["scroll"]?
        case node.kind
        when .row?, .column?, .box?, .heading?, .label?, .separator?, .progress?
          node.children.all? { |c| row_node_cacheable?(c) }
        when .custom?
          Exml.cacheable_tags.includes?(node.name) &&
            node.children.all? { |c| row_node_cacheable?(c) }
        else
          false
        end
      end

      # The row key: row identity (path/segment) + the resolved values
      # of every name the template interpolates + the index + style
      # and document epochs + the hover/active fold of the row's
      # (re-pathed) nodes. All inputs are O(1) lookups — no scope, no
      # interpolation, no allocation.
      private def row_subtree_key(node : Node, row_key : String,
                                  as_name : String, row : Hash(String, String),
                                  i : Int32, rt : Runtime,
                                  ctx : Context) : UInt64?
        return nil if Egui.pull_diff?
        return nil unless row_children_cacheable?(node)
        names = row_deps(node, as_name)
        h = row_key.hash &* 1_000_003 &+ i.hash
        h = h &* 1_000_003 &+ ctx.stylesheet.version
        h = h &* 1_000_003 &+ @doc_version
        # HOVERFLICKER-BISECT: interact_epoch из строк-ключей убран —
        # любое движение указателя (квант 4 пт) переключало ВСЕ строки
        # live↔replay, курсор мерцал. Вернуть:
        # h = h &* 1_000_003 &+ ctx.memory.interact_epoch
        names.each do |n|
          h = h &* 1_000_003 &+ row_dep_value(n, row, i, rt).hash
        end
        node.children_under(row_key).each do |child|
          h = h &* 1_000_003 &+ row_fold_hover(child, ctx)
        end
        h
      end

      # One dependency of a repeat-row template, PRE-RESOLVED against
      # the row scope (m2-gc): the name set is static per repeat node,
      # so the "#{as_name}." prefix test and the field suffix are paid
      # once, not per row per frame. :index = the row index, :field =
      # the row's own field under `suffix`, :parent = the parent
      # store's slot under `name` (the scope's fallthrough).
      private record RowDep, name : String, kind : Symbol, suffix : String

      # The row-scope view of #subtree_dep_names for one repeat node
      # (see RowDep): names walked once, kinds resolved against the
      # repeat's `as_name` (stable per node).
      @row_deps = {} of String => Array(RowDep)

      private def row_deps(node : Node, as_name : String) : Array(RowDep)
        if (deps = @row_deps[node.path]?)
          return deps
        end
        names = [] of String
        node.children.each { |c| walk_dep_names(c, names) }
        names.uniq!
        prefix = "#{as_name}."
        deps = names.map do |n|
          if n == "_i"
            RowDep.new(n, :index, "")
          elsif n.starts_with?(prefix)
            RowDep.new(n, :field, n[(as_name.size + 1)..])
          else
            RowDep.new(n, :parent, "")
          end
        end
        @row_deps.clear if @row_deps.size >= 4096
        @row_deps[node.path] = deps
        deps
      end

      # One dependency resolved the way the row's ScopedRuntime would
      # answer it — allocation-free on the hot path (see RowDep).
      private def row_dep_value(dep : RowDep,
                                row : Hash(String, String), i : Int32,
                                parent : Runtime) : String
        case dep.kind
        when :index  then index_str(i)
        when :field  then row[dep.suffix]? || ""
        else               parent.lookup(dep.name) || ""
        end
      end

      # The hover/active verdicts of every node in the row subtree
      # (full walk — inert leaves interact too), folded into one
      # UInt64; any flip re-keys the row so its captured paint can
      # never serve a stale hover. Absent ids read nil forever
      # (Memory#interaction_state mirrors the verdict
      # deterministically), so inert rows cost two hash lookups per
      # node and nothing else. The "#{path}/hover" Id is MEMOIZED —
      # composing and hashing it per node per row per frame was
      # ~20 KB/frame on the logs page (caught by the alloc log).
      @@row_hover_ids = {} of String => Id

      private def row_fold_hover(node : Node, ctx : Context) : UInt64
        path = node.path
        hover_id = if (hid = @@row_hover_ids[path]?)
          hid
        else
          @@row_hover_ids.clear if @@row_hover_ids.size >= 8192
          hid = Id.from("#{path}/hover")
          @@row_hover_ids[path] = hid
          hid
        end
        h = ctx.memory.interaction_state(node.id).hash &
            ctx.memory.interaction_state(hover_id).hash
        node.children.each do |c|
          h = h &* 1_000_003 &+ row_fold_hover(c, ctx)
        end
        h
      end

      # (as_name, field) → "as_name.field" — a repeat's field set is
      # stable frame to frame, so the scope-string keys are composed
      # once, not per row per frame.
      @@scope_key_memo = {} of {String, String} => String

      private def scope_key(as_name : String, field : String) : String
        if (s = @@scope_key_memo[{as_name, field}]?)
          return s
        end
        @@scope_key_memo.clear if @@scope_key_memo.size >= 8192
        s = "#{as_name}.#{field}"
        @@scope_key_memo[{as_name, field}] = s
        s
      end

      # (repeat node path, row segment) → "path/seg" — the same row key
      # is rebuilt for the virtual_row id and children_under lookup on
      # every frame otherwise; a stationary feed's segments are stable,
      # so this memoizes the whole composed key.
      @@row_key_memo = {} of {String, String} => String

      private def repeat_row_key(path : String, seg : String) : String
        if (s = @@row_key_memo[{path, seg}]?)
          return s
        end
        @@row_key_memo.clear if @@row_key_memo.size >= 8192
        s = "#{path}/#{seg}"
        @@row_key_memo[{path, seg}] = s
        s
      end

      # Row indices → to_s (0..N of a scrolling feed) — memoized for
      # the same reason as #scope_key.
      @@index_str_memo = {} of Int32 => String

      private def index_str(i : Int32) : String
        if (s = @@index_str_memo[i]?)
          return s
        end
        @@index_str_memo.clear if @@index_str_memo.size >= 8192
        s = i.to_s
        @@index_str_memo[i] = s
        s
      end

      # `<openfile>`/`<savefile>`: a button driving the native file
      # dialog (SystemPorts, fiber-backed — the frame loop never
      # blocks) plus a label showing the bound slot's path. The button
      # text walks three states — idle (`text=`, default "Open…"/
      # "Save…"), choosing (`text_choosing=`, while the dialog is up)
      # and chosen (`text_done=`, the slot holds a path). The choosing
      # flag lives in the store under "<bind>/choosing" — it survives
      # renderer rebuilds and stays readable from markup
      # (`{src/choosing}`); a cancel keeps the old slot value and the
      # state falls back to what it was. The path label carries the
      # class "file-label" (overridable via `label_class=`) for
      # styling, including the `visible: false` style key — the
      # display:none way to turn the label off. `filters=` is a
      # pipe-separated glob list ("*.png|*.jpg"); savefile's suggested
      # name is `default_name=`, falling back to the chosen path's
      # basename. `on_change=` fires after a successful pick.
      # `<openfile multiple>` picks several files: the bound string
      # slot holds the newline-JOINED paths (split with '\n' from app
      # code), the label shows the first path plus " (+N)" when more
      # than one file is chosen.
      private def render_file_picker(node : Node, ui : Ui, ctx : Context,
                                     rt : Runtime, save : Bool) : Nil
        key = node.bind_key || ""
        choosing_key = "#{key}/choosing"
        path = rt.string(key)
        choosing = rt.bool(choosing_key)
        idle = text_of(node, rt, save ? "Save…" : "Open…")
        text = if choosing
          node.file_choosing_text.try { |t| rt.interpolate(t) } || idle
        elsif !path.empty?
          node.file_done_text.try { |t| rt.interpolate(t) } || idle
        else
          idle
        end

        ui.horizontal do |h|
          if h.button(text, id: node.path).clicked? && !choosing
            rt.bools[choosing_key] = true
            title = node.title_attr.try { |t| rt.interpolate(t) } ||
                    (save ? "Save file" : "Open file")
            filters = node.file_filters
            directory = node.file_directory.try { |d| rt.interpolate(d) }
            done = ->(picked : String?) do
              rt.bools[choosing_key] = false
              if picked
                rt.strings[key] = picked
                fire_named(node.on_change, rt)
              end
            end
            if save
              Egui::SystemPorts::SaveFileDialog.show(
                title: title, filters: filters, directory: directory,
                default_name: node.file_default_name.try { |n| rt.interpolate(n) } ||
                              (path.empty? ? nil : File.basename(path))) do |picked|
                done.call(picked)
              end
            elsif node.file_multiple?
              done_multi = ->(paths : Array(String)?) do
                done.call(paths.try(&.join('\n')))
              end
              Egui::SystemPorts::OpenFileDialog.show_multiple(
                title: title, filters: filters, directory: directory) do |paths|
                done_multi.call(paths)
              end
            else
              Egui::SystemPorts::OpenFileDialog.show(
                title: title, filters: filters, directory: directory) do |picked|
                done.call(picked)
              end
            end
          end
          next if path.empty?
          raw_cls = node.file_label_class || "file-label"
          label_cls = raw_cls.includes?('{') ? rt.interpolate(raw_cls) : raw_cls
          next if ctx.stylesheet.resolve(label_cls).bool?("visible") == false
          shown = path
          if node.file_multiple? && (parts = path.split('\n')) && parts.size > 1
            shown = "#{parts.first} (+#{parts.size - 1})"
          end
          h.with_style_scope(label_cls) { |s| s.label(shown) }
        end
      end

      # The multi-line editor. With `editor_id` the textarea runs in a
      # child Ui id'd by the INTERPOLATED attribute — per-tab editors,
      # each keeping its own caret/selection — and a changed id takes
      # keyboard focus (focus follows the tab, the notepad idiom).
      private def render_textarea(node : Node, ui : Ui, ctx : Context,
                                  rt : Runtime) : Nil
        key = node.bind_key || ""
        hint = node.hint_attr
        rows = node.rows_count
        frame = node.framed
        on_act = node.on_change

        if editor_attr = node.editor_id
          editor_id = rt.interpolate(editor_attr)
          # fill_child: the editor fills the container remainder (the
          # fill-editor pattern, clamped to the visible fold — see
          # Ui#fill_child).
          editor = ui.fill_child(Egui::Id.from(editor_id))
          resp = editor.textarea(rt.string(key), hint: hint, rows: rows,
            frame: frame) do |t|
            rt.strings[key] = t
            rt.fire(on_act.not_nil!) if on_act
          end
          ref_set(node, resp)
          if editor_id != @last_editor_id
            @last_editor_id = editor_id
            ctx.memory.focus.request(resp.id)
          end
        else
          ref_set(node, ui.textarea(rt.string(key), hint: hint, rows: rows,
            frame: frame) do |t|
            rt.strings[key] = t
            rt.fire(on_act.not_nil!) if on_act
          end)
        end
      end

      # ── window frame ────────────────────────────────────────────────

      # `style=` of a frame element → the WindowFrame::Style (unknown
      # names fall back to Windows, warn-once); `{placeholder}` values
      # re-resolve every frame — a live theme switch.
      private def frame_style_of(node : Node,
                                 rt : Runtime) : Egui::WindowFrame::Style
        raw = node.frame_style.try { |s| rt.interpolate(s) } || "windows"
        Egui::WindowFrame.parse_style?(raw) ||
          Egui::WindowFrame::Style::Windows
      end

      # <window-frame-custom>: the explicit caption composition. The
      # <window-button> children name the button set (laid out in the
      # style's cluster idiom); every OTHER child renders INTO the
      # caption's content area (tabs, a search strip) in tree order —
      # with content present the title text is not painted (the
      # WindowFrame caption-hook idiom, now markup). A button's
      # on_click= replaces the native action; without it minimize /
      # maximize / close do what they always did.
      private def render_window_frame_custom(node : Node, ui : Ui,
                                             ctx : Context,
                                             rt : Runtime) : Nil
        # `if=`/`unless=` gate a button out of the set (hide maximize in
        # a dialog); content children check their own gates in #render.
        buttons = node.children.select(&.kind.window_button?)
          .select { |b| visible?(b, rt) }
        content = node.children.reject(&.kind.window_button?)
        content_proc = if content.empty?
          nil
        else
          # Rendered inside the frame's draw, at the caption's content
          # area: a child Ui over the area on the caption-content layer
          # (above the drag strip, below the caption buttons — the
          # TitleBarTabs layering).
          ->(c : Context, area : Rect) do
            cap = ui.child_ui(area, Id.from(node.path))
            cap.layer = LayerId.new(Order::Middle,
              Id.from("window_frame/content"), 40)
            cap.clip = area
            content.each { |child| render(child, cap, c, rt) }
          end
        end
        spec = buttons.map do |b|
          name = rt.interpolate(b.button_type || "close")
          {name, b.on_click.nil?}
        end
        drawn = Egui::WindowFrame.show_custom(ctx,
          interp(node.title_attr, rt) || "", frame_style_of(node, rt),
          height: node.frame_height, buttons: spec, content: content_proc)
        drawn.each_with_index do |(name, resp), i|
          if (act = buttons[i]?.try(&.on_click)) && resp.clicked?
            fire_named(act, rt)
          end
        end
      end

      # ── helpers ──────────────────────────────────────────────────────

      # Markup hotkeys (`@keyup.enter="save"` → `hotkey="enter"` +
      # `on_keyup="save"`): the key is WINDOW-global (like Vue's
      # document-level listener), fired through the regular HotkeyMap.
      # The binding rides the map namespaced `exml:<action>`; the
      # firing is consumed HERE and routed to the store's registered
      # proc (rt.fire) — the app's own HotkeyActions never collide.
      # Binding repeats every frame (idempotent); a markup binding
      # replaces an app one bound earlier — markup binds last, markup
      # wins — and lapsing with visibility returns the key (see
      # #render_routes). Skipped in a flex measure pass: the consume
      # is exactly-once state, the real pass must see it.
      private def bind_hotkey(node : Node, ui : Ui, ctx : Context,
                              rt : Runtime) : Nil
        hk_attr = node.hotkey_attr || return
        act = node.on_key_event || return
        return unless hotkey = Hotkey.parse?(rt.interpolate(hk_attr))
        name = rt.interpolate(act)
        action = HotkeyAction.new("exml:#{name}")
        ctx.hotkeys.bind(hotkey, action)
        @markup_hotkeys << hotkey
        return if ui.measuring?
        rt.fire(name) if ctx.consume_action(action)
      end

      private def interp(text : String?, rt : Runtime) : String?
        text.try { |t| rt.interpolate(t) }
      end

      # Register a widget's Response under its `id=` attr (the
      # template-ref bridge, see #ref); returns the response so call
      # sites compose (`ref_set(node, ui.button(…)).clicked?`).
      private def ref_set(node : Node, response : Response) : Response
        if (name = node.ref_name)
          @refs[name] = response
        end
        response
      end

      # The `text` attribute interpolated, "" when absent.
      private def text_of(node : Node, rt : Runtime, default = "") : String
        node.text_attr.try { |t| rt.interpolate(t) } || default
      end

      # A markup boolean attr: "true"/"1"/"yes" (after `{slot}`
      # interpolation) — per-frame, unlike the parse-time Node flags.
      private def truthy_attr?(node : Node, rt : Runtime, key : String) : Bool
        raw = node.attrs[key]?
        return false unless raw
        {"true", "1", "yes"}.includes?(rt.interpolate(raw))
      end

      # `<svg>` children of a `<button>` — the icon channel: the FIRST
      # svg child becomes the leading icon (`Button#icon`), sized by
      # its `width` attr (Button#ui paints it square). Extra svg
      # children warn once (a trailing icon is an explicit
      # `#icon_trailing` channel, not markup-driven).
      private def wire_button_icon(node : Node, btn : Egui::Button) : Nil
        svgs = node.children.select { |c| c.name == "svg" }
        return if svgs.empty?
        if (svg = Egui::Exml.svg_of(svgs.first))
          w = (svgs.first.attrs["width"]? || "24").to_f? || 24.0
          btn.icon(svg).icon_size(w)
        end
        if svgs.size > 1 && !@warned_button_extra_svg.includes?(node.path)
          @warned_button_extra_svg << node.path
          STDERR.puts "exml: <button> #{svgs.size - 1} extra <svg> " \
                      "children ignored at #{node.path}"
        end
      end

      # `icon="provider:name"` — the pack channel: markup icon names
      # resolved at RUNTIME through the registered packs
      # (`Egui::Icon.register(Icon.pack(…))` — the app embeds the set;
      # `Icon.from_file` stays the per-name compile-time path for
      # code-built widgets). `icon-color` (#rrggbb, interpolatable —
      # the dim-state idiom) tints the glyph, `icon-size` (points)
      # scales it; a `<svg>` child wins over the attribute. Warn-once
      # per spec on a miss (unregistered pack, unknown icon).
      private def wire_button_icon_attr(node : Node, btn : Egui::Button,
                                        rt : Runtime) : Nil
        spec = node.attrs["icon"]?
        return if spec.nil? || spec.empty? ||
                  node.children.any? { |c| c.name == "svg" }
        spec = rt.interpolate(spec)
        color = node.attrs["icon-color"]?.try { |c| Exml.svg_color(rt.interpolate(c)) }
        if (svg = Egui::Icon.resolve(spec, color))
          size = (node.attrs["icon-size"]? || "20").to_f? || 20.0
          btn.icon(svg).icon_size(size)
        elsif @warned_button_icon.add?(spec)
          STDERR.puts "exml: <button icon=\"#{spec}\"> did not resolve " \
                      "(pack registered via Icon.register?) at #{node.path}"
        end
      end

      private def visible?(node : Node, rt : Runtime) : Bool
        if (g = node.state_gate)
          # <state-word in="key"> reads the "#{key}_state" slot; a bare
          # <state-…> reads the nearest "state" slot — ScopedRuntime#string
          # falls back to the parent, so a Component's local state wins
          # over the page's global one. An UNSET or out-of-vocabulary
          # value falls back to "present" (warn-once): a screen nobody
          # drives shows its content, never a blank.
          scope_key = node.repeat_in.try { |v| rt.interpolate(v) }
          key = scope_key ? "#{scope_key}_state" : "state"
          value = rt.string(key)
          if !value.empty? && !STATE_WORDS.includes?(value) &&
             !@warned_state_values.includes?(node.path)
            @warned_state_values << node.path
            STDERR.puts "exml: state slot #{key.inspect} is #{value.inspect}," \
                        " not one of #{STATE_WORDS.join("/")}" \
                        " — rendering the present branch at #{node.path}"
          end
          value = "present" if value.empty? || !STATE_WORDS.includes?(value)
          return false unless value == g
        end
        if cond = node.if_cond
          return false unless rt.bool(rt.interpolate(cond))
        end
        if cond = node.unless_cond
          return false if rt.bool(rt.interpolate(cond))
        end
        true
      end

      # `disabled` on a page/modal (see render_routes): true when the
      # attr resolves to "true" — a literal, or a `{slot}` the app
      # publishes. The password= idiom: interpolate, compare to "true".
      private def page_disabled?(page : Node, rt : Runtime) : Bool
        (raw = page.disabled_attr) ? rt.interpolate(raw) == "true" : false
      end

      # The `visible` style key (a bool): a class rule
      # `.x { visible: false }` drops the element — and its subtree —
      # from the frame, the display:none cousin. Applies to every
      # element carrying `class=`; the label of a file picker reads it
      # separately (see render_file_picker). Unlike `if=/unless=`,
      # widget memory lives on by Id-path — same trade as v-show.
      private def style_visible?(node : Node, ctx : Context, rt : Runtime) : Bool
        raw = node.attrs["class"]?
        return true unless raw
        cls = raw.includes?('{') ? rt.interpolate(raw) : raw
        return true if cls.empty?
        ctx.stylesheet.resolve(cls).bool?("visible") != false
      end

      # Fire the (optional, possibly interpolated) named action.
      private def fire_named(name : String?, rt : Runtime) : Nil
        rt.fire(rt.interpolate(name)) if name
      end
    end

    # Global custom-widget handlers — what the top-level `widget`
    # sugar fills. Every Renderer consults them when its instance has
    # no handler of its own: `Renderer#on` stays the per-instance
    # override, and registration order never matters (a widget may be
    # declared after the renderer exists).
    class_property widgets = {} of String => Renderer::CustomHandler

    # Component subclasses by element name (`macro inherited` fills
    # it) — the linter checks use sites against the declared props
    # without a renderer instance (see Component's `prop` macro).
    class_property component_types = {} of String => Component.class

    # `bindable` declarations per subclass (see Component's bind=
    # contract, этап 2): (name, flavor) in declaration order.
    class_property component_bindables = {} of Component.class => Array(Tuple(String, Symbol))

    def self.declare_bindable(t : Component.class, name : String,
                              flavor : Symbol = :strings) : Nil
      # accept the singular spellings (:bool/:float) too
      case flavor
      when :bool   then flavor = :bools
      when :float  then flavor = :floats
      when :string then flavor = :strings
      end
      list = (component_bindables[t] ||= [] of Tuple(String, Symbol))
      list << {name, flavor} unless list.any? { |(n, _)| n == name }
    end

    # Prop/state declarations, keyed by the subclass type (`prop`/
    # `state` fill them from class bodies at program init). A nil
    # default is a REQUIRED prop — the linter errors when a use site
    # omits it; defaults are seeded by the engine.
    class_property component_prop_defs = {} of Component.class => Hash(String, Component::PropDef)
    class_property component_state_defs = {} of Component.class => Hash(String, Component::PropDef)

    def self.declare_prop(t : Component.class, name : String,
                          default : String?) : Nil
      (component_prop_defs[t] ||= {} of String => Component::PropDef)[name] =
        Component::PropDef.new(default)
    end

    def self.declare_state(t : Component.class, name : String,
                           default : String?) : Nil
      (component_state_defs[t] ||= {} of String => Component::PropDef)[name] =
        Component::PropDef.new(default)
    end

    # Tags declared pure (the `cache: true` mark of the `widget`
    # sugar): candidates for Renderer's retained subtrees AND the only
    # custom tags a cached subtree may contain (see
    # Renderer#custom_subtree_key).
    class_property cacheable_tags = Set(String).new
  end
end

# `widget :name do |node, ui, ctx, rt, r| … end` — top-level sugar
# for `Renderer#on`: registers a custom element every renderer sees,
# no renderer plumbing at the call site. Instance `#on` still wins,
# so an app can override a shared widget locally.
#
#   widget :cpu_graph do |node, ui, ctx, rt, r|
#     series = GRAPHS[rt.interpolate(node.attrs["series"]? || "")]
#     rect = ui.allocate_space(Egui::Vec2.new(ui.available_width, 160.0))
#     SysMon.graph(ui.painter, rect, series, Time.relative, 100.0)
#   end
#                                  # NOT cache: — Time-relative
#
# `cache: true` promises the handler is a pure function of (attrs,
# store, style, region, interaction epoch) — the renderer replays its
# subtree from the paint cache (see Renderer#custom_subtree_key). A
# pure container (panel) keeps the mark even when its CHILDREN render
# through the regular dispatch: the purity walk checks the children's
# tags.
#
# INVERTED DEFAULT (браузерная семантика): кэшируемо ПО УМОЛЧАНИЮ —
# retained paint под immediate API для любого тега без явного
# opt-out. Correctness несёт interaction-epoch в ключах (любое
# изменение ввода → ключи → полный прогон → кадр оседает; статичный
# кадр реплеится) плюс существующие гейты: hover/active-fold,
# generation (ре-появления), глобальный animation-gate,
# subtree_hit_ok? (фокус/нажатие внутри поддерева = прогон без
# записи). Опция `stateful: true` — ВЫКЛЮЧАЕТ кэш для хендлеров,
# чей вывод зависит от того, что эпоха не видит: время (живые часы,
# RND), фоновые фиберы/таймеры, edit-стейт вне Memory-interact.
# `cache: false` — синоним (обратная совместимость); `cache: true`
# теперь ничего не меняет (дефолт).
def widget(name : String | Symbol, cache : Bool? = nil,
            stateful : Bool = false,
            &handler : Egui::Exml::Renderer::CustomHandler) : Nil
  tag = name.to_s
  # HOVERFLICKER-BISECT: инвертированный дефолт ВЫКЛЮЧЕН — старое
  # поведение, кэш только явным `cache: true` (stateful: теперь
  # неважно, тег без `cache: true` не кэшируется). Вернуть:
  # cacheable = cache.nil? ? !stateful : cache
  cacheable = cache == true
  # Per-tag bench span: the span table answers "which block renders
  # worst" without hand-written spans per widget. Self time excludes
  # nested tags, so a panel's row excludes the cards it walks inside.
  inner = handler
  wrapped = ->(node : Egui::Exml::Node, ui : Egui::Ui,
               ctx : Egui::Context, rt : Egui::Exml::Runtime,
               r : Egui::Exml::Renderer) do
    Egui::Bench.span("exml.tag.#{tag}") { inner.call(node, ui, ctx, rt, r) }
  end
  Egui::Exml.widgets[tag] = wrapped
  Egui::Exml.cacheable_tags << tag if cacheable
end
