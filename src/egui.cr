# egui-cr — immediate-mode GUI for Crystal.
#
# A 1:1 architectural port of egui (Rust):
#
#   RawInput → Context#begin_frame → app update (Ui, widgets) →
#   Context#end_frame → paint commands → backend (sokol_gfx)
#
# The core (this file tree, minus src/c_extensions/) is platform-pure and
# headless-testable; only src/egui/driver touches native code.

require "set"

require "./egui/math"
require "./egui/log"
require "./egui/phase"
require "./egui/object_pool"
require "./egui/deferred"
require "step"

require "./egui/display"
require "./egui/math3d"
require "./egui/transform"
require "./egui/assets"
require "./egui/driver/base"
require "./egui/color"
require "./egui/gradient"
require "./egui/smart_aim"
require "./egui/history"
require "./egui/galley"
require "./egui/rich_text"
require "./egui/textures"
require "./egui/shaders"
require "./egui/image_codec"
require "./egui/image_loader"
require "./egui/background"
require "./egui/busy"
require "./egui/http"
require "./egui/mvc/router"
require "./egui/mvc/transport"
require "./egui/mvc/state"
require "./egui/mvc/async"
require "./egui/camera"
require "./egui/voice_recorder"
require "./egui/layer"
require "./egui/id"
require "./egui/sense"
require "./egui/input"
require "./egui/hotkeys"
require "./egui/spring"
require "./egui/appear"
require "./egui/state"
require "./egui/memory"
require "./egui/noheap"
require "./egui/text_selection"
require "./egui/frame_arena"
require "./egui/paint_cache"
require "./egui/painter"
require "./egui/fonts"
require "./egui/font_cuts"
require "./egui/cursor_icon"
require "./egui/style"
require "./egui/css_selector"
require "./egui/stylesheet"
require "./egui/theme"
require "./egui/default_theme"
require "./egui/macos_theme"
require "./egui/gnome_theme"
require "./egui/kde_theme"
require "./egui/winxp_theme"
require "./egui/response"
require "./egui/live_text"
require "./egui/reactive"
require "./egui/layout"
require "./egui/widgets/icons"
require "./egui/widgets/widget"
require "./egui/widgets/styled_part"
require "./egui/widgets/label"
require "./egui/widgets/rich_label"
require "./egui/widgets/markdown"
require "./egui/flow_table"
require "./egui/scroll_sweep"
require "./egui/node_table"
require "./egui/widgets/markdown_layout"
require "./egui/widgets/table_text_renderer"
require "./egui/widgets/button"
require "./egui/widgets/checkbox"
require "./egui/widgets/radio_button"
require "./egui/widgets/separator"
require "./egui/widgets/progress_bar"
require "./egui/widgets/spinner"
require "./egui/widgets/overlay"
require "./egui/widgets/hyperlink"
require "./egui/widgets/slider"
require "./egui/widgets/drag_value"
require "./egui/widgets/number_input"
require "./egui/widgets/text_edit"
require "./egui/widgets/text_edit_menu"
require "./egui/widgets/textarea"
require "./egui/widgets/scrolled_label"
require "./egui/widgets/about_modal"
require "./egui/widgets/embedded_window"
require "./egui/widgets/hotkey_edit"
require "./egui/widgets/image"
require "./egui/widgets/remote_image"
require "./egui/auto_repaint"
require "./egui/widgets/canvas"
require "./egui/canvas2d"
require "./egui/widgets/viewport3d"
require "./egui/nanosvg_cr"
require "./egui/lottie"
require "./egui/driver/lottie_cr"
require "./egui/widgets/svg"
require "./egui/widgets/text_path"
require "./egui/widgets/side_image"
require "./egui/widgets/lottie"
require "./egui/widgets/image_view"
require "./egui/icon"
require "./egui/widgets/color_picker"
require "./egui/widgets/selectable_label"
require "./egui/widgets/select_box"
require "./egui/widgets/toggle_button"
require "./egui/widgets/segmented"
require "./egui/widgets/calendar_picker"
require "./egui/widgets/wheel_field_picker"
require "./egui/widgets/date_picker"
require "./egui/widgets/time_picker"
require "./egui/widgets/collapsing_header"
require "./egui/containers/combo_box"
require "./egui/containers/sidebar"
require "./egui/containers/tabs"
require "./egui/containers/title_bar_tabs"
require "./egui/containers/page"
require "./egui/containers/menu"
require "./egui/containers/context_menu"
require "./egui/containers/scroll_area"
require "./egui/containers/grid"
require "./egui/containers/flex"
require "./egui/containers/tree_view"
require "./egui/containers/expander"
require "./egui/containers/table"
require "./egui/containers/table_view"
require "./egui/containers/plot"
require "./egui/containers/window_frame"
require "./egui/containers/wizard"
require "./egui/containers/rounded_window"
require "./egui/router"
require "./egui/redirects"
require "./egui/nav_history"
require "./egui/debug_page"
require "./egui/i18n"
require "./egui/nav_gesture"
require "./egui/cli"
require "./egui/system_ports/system_ports"
require "./egui/terminal/theme"
require "./egui/terminal/cell"
require "./egui/terminal/grid"
require "./egui/terminal/parser"
require "./egui/terminal/term"
require "./egui/terminal/keymap"
require "./egui/terminal/backend"
require "./egui/terminal/config"
require "./egui/terminal/widget"
# WebView widget + backend seam — the native driver (WebKit) is
# opt-in: require "egui/driver/webview"; without it the widget paints
# a placeholder and links no WebKit.
require "./egui/webview/backend"
require "./egui/widgets/webview"
require "./egui/ui"
# Mobile widget set (plans/todo/mobile_widgets.md) — after `ui`: the
# widget files reopen Egui::Ui for their sugar helpers.
require "./egui/widgets/mobile"
require "./egui/app"
require "./egui/form"
require "./egui/ecss"
require "./egui/exml"
require "./egui/exml_nav"
require "./egui/exml_svg"
require "./egui/exml_img"
require "./egui/exml_scroll"
require "./egui/exml_text_path"
# exml custom tags defined by the framework itself — after `exml`:
# registration goes through the top-level `widget` sugar.
require "./egui/widgets/unlock_slider"
require "./egui/context"
require "./egui/webfonts"
require "./egui/visible_screen"
require "./egui/base_inspector"
require "./egui/inspector"
require "./egui/pages_inspector"
require "./egui/state_inspector"
require "./egui/review/store"
require "./egui/review/capture"
require "./egui/review_inspector"
require "./egui/bench"
require "./egui/capybara"
require "./egui/crash_report"
require "./egui/fiber_crash"
require "./egui/tz_compat"
require "./egui/input_log"
require "./egui/selftest"
require "./egui/single_instance"

# Global renderer selection (the NOOP twins of the font/SVG
# renderers): EGUI_NOFONTS=1 swaps every font stack the app/backend
# installs for NoopFonts (Context#fonts= intercepts); EGUI_NOSVG=1
# makes every Svg bake a blank transparent raster (Svg.noop!). Both
# keep layout geometry — only the rendering cost disappears, so a
# benchmark measures everything-except-fonts/svg.
Egui::Svg.noop! if Egui::Svg.noop_selected?

module Egui
  # Global kill switches (the same read-once-per-process env pattern as
  # EGUI_NOFONTS/EGUI_NOSVG above — the "what does X cost?" A/B legs).
  #
  # EGUI_NOGRADIENTS=1 — gradient-carrying fills paint NOTHING in
  # every backend (the GPU tessellated/SDF paths and the CPU reference
  # raster): the full CSS background-gradient and the two-color
  # fill/fill2 pair both vanish; plain fills, border plates and
  # shadows keep drawing, so layout and everything else is unchanged.
  #
  # EGUI_NOANIMATIONS=1 — every animation system snaps to its settled
  # state: style transitions, springs and Id-keyed value animations
  # return the target immediately, keyframes fall back to the base
  # cascade values, appear runs never start — no repaint churn and no
  # animation gates trip on the paint/subtree caches.
  def self.no_gradients? : Bool
    @@no_gradients ||= (env = ENV["EGUI_NOGRADIENTS"]?) ? env != "0" : false
  end

  def self.no_animations? : Bool
    @@no_animations ||= (env = ENV["EGUI_NOANIMATIONS"]?) ? env != "0" : false
  end

  # EGUI_PULLDIFF=1 — the exml renderer's subtree-key memoization
  # (push-дифф §8, FPS_OPTIMIZATION.md) goes off: keys fold from
  # scratch every frame, the pre-push-diff pull behavior. The debug/
  # fallback leg for "a store-driven view looks stale" bisects.
  def self.pull_diff? : Bool
    @@pull_diff ||= (env = ENV["EGUI_PULLDIFF"]?) ? env != "0" : false
  end

  # Spec/harness helper: the env-derived flags above are cached on
  # first read; a spec file that pins one for its own frames must not
  # leak the pinned value into the rest of the process (spec files
  # share one process — spec-order flakiness, caught by the appear/
  # transition suites after mobile_gestures). Reset before AND after.
  def self.reset_env_flags! : Nil
    @@no_gradients = nil
    @@no_animations = nil
    @@pull_diff = nil
  end
end
