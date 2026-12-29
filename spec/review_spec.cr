require "spec"
require "file_utils"
require "../src/egui"

RV_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero, Egui::Vec2.new(800.0, 600.0))

def rv_frame(ctx : Egui::Context, events : Array(Egui::Event) = [] of Egui::Event,
             time : Float64 = 0.016, &app : Egui::Context ->)
  raw = Egui::RawInput.new(RV_SCREEN, events, time)
  ctx.begin_frame(raw)
  ctx.pump_inspectors
  yield ctx
  ctx.end_frame
end

# Dir.mktmpdir lives in the `tmp` shard on Crystal 1.22 (not a
# dependency) — the hand-rolled temp dir with cleanup.
def rv_tmpdir(&block : String ->)
  dir = File.tempname("egui_review_spec", ".d")
  Dir.mkdir(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

def rv_review(comment : String, x : Float64, y : Float64,
              digest : String? = "d1") : Egui::Review::Review
  fw = Egui::Review::FrameworkInfo.new("spec", "Spec", "main/root")
  region = Egui::Rect.from_min_size(Egui::Pos2.new(x, y), Egui::Vec2.new(40.0, 20.0))
  r = Egui::Review::Review.new(comment, region, 2.0, Egui::Vec2.new(800.0, 600.0),
    fw, [] of Egui::Review::WidgetRef)
  r.attach_screenshot(digest) if digest
  r
end

# A frame with two buttons at known, separate spots (left "a", right
# "b") — the widgets_in probe targets.
def rv_widgets(ctx : Egui::Context) : Nil
  ctx.window("w") do |ui|
    ui.horizontal(wrap: false) do |row|
      row.add_sized(Egui::Vec2.new(60.0, 30.0), Egui::Button.new("A", id: "a"))
      row.allocate_space(Egui::Vec2.new(100.0, 0.0))
      row.add_sized(Egui::Vec2.new(60.0, 30.0), Egui::Button.new("B", id: "b"))
    end
  end
end

describe "review store" do
  it "round-trips reviews through JSON per page" do
    rv_tmpdir do |dir|
      store = Egui::Review::Store.new(dir)
      store.add("main/root", rv_review("first", 10.0, 20.0))
      store.add("main/settings", rv_review("other page", 0.0, 0.0))
      store.for_page("main/root").size.should eq(1)

      # A fresh store over the same dir reads the document back.
      again = Egui::Review::Store.new(dir)
      reviews = again.for_page("main/root")
      reviews.size.should eq(1)
      reviews[0].comment.should eq("first")
      reviews[0].x.should eq(10.0)
      reviews[0].y.should eq(20.0)
      reviews[0].dpr.should eq(2.0)
      reviews[0].framework.page.should eq("main/root")
      reviews[0].screenshot.should eq("shots/main_root/#{reviews[0].id}.png")
      again.for_page("main/settings").size.should eq(1)
      File.exists?(File.join(dir, "reviews.json")).should be_true
    end
  end

  it "formats a review as agent text with the screenshot path" do
      rv_tmpdir do |dir|
        ctx = Egui::Context.new
        ctx.inspector_enabled = true
        ctx.inspector.recording = true
        rv_frame(ctx) do |c|
          c.window("w") { |ui| ui.add(Egui::Button.new("Save", id: "save")) }
        end
        meta = ctx.inspector.meta_for(Egui::Id.from("save")).not_nil!
        ctx.inspector_enabled = false

        store = Egui::Review::Store.new(dir)
        widget = Egui::Review::WidgetRef.new(meta,
          Egui::Rect.from_min_size(Egui::Pos2.new(10.0, 88.0), Egui::Vec2.new(80.0, 30.0)))
        fw = Egui::Review::FrameworkInfo.new("spec", "Spec", "main/root")
        region = Egui::Rect.from_min_size(Egui::Pos2.new(10.0, 88.0), Egui::Vec2.new(200.0, 120.0))
        r = Egui::Review::Review.new("button overlaps the filter", region, 2.0,
          Egui::Vec2.new(800.0, 600.0), fw, [widget] of Egui::Review::WidgetRef)
        r.attach_screenshot("d1")
        store.add("main/root", r)
        File.write(store.screenshot_path_for(r), "png") # mkdir_p's the page dir

        prompt = r.to_prompt(store.screenshot_path(r))
        prompt.should start_with("## Review of main/root (spec)\n")
        prompt.should contain("button overlaps the filter\n")
        prompt.should contain("Region: 200×120 at (10, 88) · dpr 2.0 · window 800×600\n")
        prompt.should contain("Screenshot: #{File.join(dir, r.screenshot_name)}\n")
        prompt.should contain("- Button #save · Save · .button — 80×30 @ (10, 88)\n")
        prompt.should_not contain("Stale")
      end
    end

  it "marks stale only when the refresh digest differs" do
    rv_tmpdir do |dir|
      store = Egui::Review::Store.new(dir)
      r = store.add("main/root", rv_review("c", 0.0, 0.0, digest: "abc"))
      store.mark_stale("main/root", r.id, "abc").should be_false
      store.for_page("main/root")[0].stale.should be_false
      store.mark_stale("main/root", r.id, "changed").should be_true
      store.for_page("main/root")[0].stale.should be_true
      store.for_page("main/root")[0].digest.should eq("changed")
      store.mark_stale("main/root", "nope", "x").should be_nil
    end
  end

  it "deletes a review with its screenshot and clears a page" do
    rv_tmpdir do |dir|
      store = Egui::Review::Store.new(dir)
      a = store.add("main/root", rv_review("a", 0.0, 0.0))
      png = store.screenshot_path_for(a)
      File.write(png, "png")
      b = store.add("main/root", rv_review("b", 50.0, 0.0))
      File.write(store.screenshot_path_for(b), "png")
      store.add("main/settings", rv_review("keep", 0.0, 0.0))

      store.delete("main/root", a.id).should be_true
      File.exists?(png).should be_false
      store.for_page("main/root").map(&.id).should eq([b.id])
      store.delete("main/root", "missing").should be_false

      store.clear_page("main/root")
      store.for_page("main/root").should be_empty
      File.exists?(store.screenshot_path(b).not_nil!).should be_false
      Dir.exists?(File.join(dir, "shots", "main_root")).should be_false
      store.for_page("main/settings").size.should eq(1) # other pages intact
    end
  end

  it "discards an unsaved draft's screenshot" do
    rv_tmpdir do |dir|
      store = Egui::Review::Store.new(dir)
      r = rv_review("draft", 0.0, 0.0)
      path = store.screenshot_path_for(r)
      File.write(path, "png")
      store.discard_screenshot(r)
      File.exists?(path).should be_false
    end
  end

  it "recovers from a corrupt document" do
    rv_tmpdir do |dir|
      File.write(File.join(dir, "reviews.json"), "{not json")
      store = Egui::Review::Store.new(dir)
      store.for_page("main/root").should be_empty
      store.add("main/root", rv_review("ok", 0.0, 0.0))
      Egui::Review::Store.new(dir).for_page("main/root").size.should eq(1)
    end
  end
end

describe "Memory#widgets_in" do
  it "returns the widgets whose rect intersects the region, largest first" do
    ctx = Egui::Context.new
    rv_frame(ctx) { |c| rv_widgets(c) }
    rv_frame(ctx, time: 0.032) { |c| rv_widgets(c) }
    a = ctx.memory.prev_widget_rects[Egui::Id.from("a")]
    b = ctx.memory.prev_widget_rects[Egui::Id.from("b")]

    # A region covering only "a": the button plus its parent row/window
    # containers that span it — "b" must stay out.
    hits = ctx.memory.widgets_in(a)
    ids = hits.map(&.[0])
    ids.should contain(Egui::Id.from("a"))
    ids.should_not contain(Egui::Id.from("b"))

    # A region around "b" alone.
    ids_b = ctx.memory.widgets_in(b).map(&.[0])
    ids_b.should contain(Egui::Id.from("b"))
    ids_b.should_not contain(Egui::Id.from("a"))

    # Largest first: the window container (whole screen) before the 60×30 button.
    areas = hits.map { |_, rect| rect.width * rect.height }
    areas.each_cons(2).all? { |pair| pair[0] >= pair[1] }.should be_true

    # Nothing at an empty corner strip.
    far = Egui::Rect.from_min_size(Egui::Pos2.new(700.0, 500.0), Egui::Vec2.new(50.0, 50.0))
    ctx.memory.widgets_in(far).should be_empty
  end

  it "honors the modal gate unless the caller lifts it" do
    ctx = Egui::Context.new
    rv_frame(ctx) { |c| rv_widgets(c) }
    # mark_modal inside a frame → the gate takes effect at the NEXT
    # begin_frame (Memory#begin_frame copies modal_next); the probe
    # frame's prev-geometry is still the widgets frame's.
    rv_frame(ctx, time: 0.032) do |c|
      rv_widgets(c)
      c.memory.mark_modal
    end
    rv_frame(ctx, time: 0.048) do |c|
      a = c.memory.prev_widget_rects[Egui::Id.from("a")]
      c.memory.modal_open?.should be_true
      c.memory.widgets_in(a).should be_empty
      c.memory.widgets_in(a, modal_gate: false).map(&.[0])
        .should contain(Egui::Id.from("a"))
    end
  end
end

describe "review inspector panel" do
  it "renders the header, the tool and the page's reviews" do
    rv_tmpdir do |dir|
      ctx = Egui::Context.new
      ctx.inspector_enabled = true
      ctx.inspector.open = false # isolate the review panel
      # The panel resolves its store dir from ENV["EGUI_REVIEWS"] at
      # construction — point it at the tmp dir before the lazy build.
      ENV["EGUI_REVIEWS"] = dir
      panel = ctx.review_inspector
      panel.open = true
      store = Egui::Review::Store.new(dir)
      store.add("main/root", rv_review("button overlaps the filter", 10.0, 88.0))
      rv_frame(ctx) { |c| c.routes { |r| r.page("main/root") { |ui| ui.label("Home") } } }
      rv_frame(ctx, time: 0.032) { |c| c.routes { |r| r.page("main/root") { |ui| ui.label("Home") } } }
      texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      texts.should contain("Reviews")
      texts.should contain("Select area")
      # Wrapped labels split into several text runs — join and squash
      # the whitespace before matching.
      texts.join(' ').gsub(/\s+/, " ").includes?("button overlaps the filter").should be_true

      # «Copy»: the review lands in the clipboard as agent text.
      copy = ctx.painter.commands.select(Egui::TextCmd).find(&.text.==("Copy")).not_nil!
      cp = Egui::Pos2.new(copy.pos.x + 10.0, copy.pos.y + 5.0)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(cp),
                             Egui::Event.pointer_pressed(cp),
                             Egui::Event.pointer_released(cp)], time: 0.048) do |c|
        c.routes { |r| r.page("main/root") { |ui| ui.label("Home") } }
      end
      clip = Egui::SystemPorts::Clipboard.text.to_s
      clip.should start_with("## Review of main/root (")
      clip.should contain("button overlaps the filter")
      rv_frame(ctx, time: 0.064) { |c| c.routes { |r| r.page("main/root") { |ui| ui.label("Home") } } }
      ctx.painter.commands.select(Egui::TextCmd).map(&.text).should contain("Copied")
      ctx.inspector_enabled = false
      ENV.delete("EGUI_REVIEWS")
    end
  end

  it "runs the selection flow: the tool click starts the mode, a drag opens the dialog" do
    rv_tmpdir do |dir|
      ctx = Egui::Context.new
      ctx.inspector_enabled = true
      ctx.inspector.open = false
      # The app's `inspector: :hidden` run mode: meta recording OFF
      # until a panel needs it — the review panel must turn it on
      # itself (the open transition is invisible to before_update: the
      # panel is opened by an external `open = true`).
      ctx.inspector.recording = false
      ENV["EGUI_REVIEWS"] = dir
      panel = ctx.review_inspector
      panel.open = true
      app = ->(c : Egui::Context) { c.window("w") { |ui| ui.label("Home") } }
      rv_frame(ctx, &app)
      rv_frame(ctx, time: 0.032, &app)
      ctx.inspector.recording?.should be_true

      # Click «Select area»: the release that clicks the button lands on
      # the frame the mode turns on — it must not cancel it.
      btn = ctx.painter.commands.select(Egui::TextCmd).find(&.text.==("Select area")).not_nil!
      click = Egui::Pos2.new(btn.pos.x + 10.0, btn.pos.y + 5.0)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(click),
                             Egui::Event.pointer_pressed(click),
                             Egui::Event.pointer_released(click)], time: 0.048, &app)
      panel.selecting?.should be_true

      # The drag over the app area, then the release: no readback
      # backend in specs, so the draft dialog opens right away.
      p1 = Egui::Pos2.new(2.0, 2.0)
      p2 = Egui::Pos2.new(150.0, 80.0) # the label sits top-left
      rv_frame(ctx, events: [Egui::Event.pointer_moved(p1),
                             Egui::Event.pointer_pressed(p1)], time: 0.064, &app)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(p2)], time: 0.080, &app)
      rv_frame(ctx, events: [Egui::Event.pointer_released(p2)], time: 0.096, &app)
      panel.selecting?.should be_false
      rv_frame(ctx, time: 0.112, &app)
      texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      texts.should contain("New review")
      # The region's widget list carries the recorded meta (kind +
      # label), not bare "?" rects — the recording borrow works.
      texts.any?(&.includes?("Label")).should be_true

      # Esc closes the dialog as Cancel: nothing persisted, and the
      # panel stays usable for the next review.
      rv_frame(ctx, events: [Egui::Event.key_pressed(Egui::KeyCode::Escape)], time: 0.112, &app)
      panel.draft?.should be_nil
      Egui::Review::Store.new(dir).for_page("main/root").should be_empty

      # Second round: re-arm the mode (Esc ended it), drag → the dialog
      # again; the «Cancel» button drops the draft.
      rv_frame(ctx, events: [Egui::Event.pointer_moved(click),
                             Egui::Event.pointer_pressed(click),
                             Egui::Event.pointer_released(click)], time: 0.128, &app)
      panel.selecting?.should be_true
      rv_frame(ctx, events: [Egui::Event.pointer_moved(p1),
                             Egui::Event.pointer_pressed(p1)], time: 0.144, &app)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(p2)], time: 0.160, &app)
      rv_frame(ctx, events: [Egui::Event.pointer_released(p2)], time: 0.176, &app)
      rv_frame(ctx, time: 0.192, &app)
      texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      texts.should contain("New review")

      # «Cancel» drops the draft: nothing persisted.
      cancel = ctx.painter.commands.select(Egui::TextCmd).find(&.text.==("Cancel")).not_nil!
      cc = Egui::Pos2.new(cancel.pos.x + 10.0, cancel.pos.y + 5.0)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(cc),
                             Egui::Event.pointer_pressed(cc),
                             Egui::Event.pointer_released(cc)], time: 0.208, &app)
      panel.draft?.should be_nil
      Egui::Review::Store.new(dir).for_page("main/root").should be_empty

      # Closing the panel gives the recording flag back to the app.
      panel.open = false
      rv_frame(ctx, time: 0.224, &app)
      ctx.inspector.recording?.should be_false
      ctx.inspector_enabled = false
      ENV.delete("EGUI_REVIEWS")
    end
  end

  it "is never covered by an app modal: the scrim skips the panel, a review is captured from the modal" do
    rv_tmpdir do |dir|
      ctx = Egui::Context.new
      ctx.inspector_enabled = true
      ctx.inspector.open = false
      ENV["EGUI_REVIEWS"] = dir
      panel = ctx.review_inspector
      panel.open = true
      # The app holds a modal open on every frame.
      app = ->(c : Egui::Context) do
        c.window("w") { |ui| ui.label("Home") }
        c.modal("confirm", title: "Sure?") do |ui|
          ui.add(Egui::Button.new("Delete", id: "modal_delete"))
        end
      end
      rv_frame(ctx, &app)
      rv_frame(ctx, time: 0.032, &app)
      ctx.memory.modal_open?.should be_true

      # The modal's scrim ends at the app area's edge — the panel's
      # column (the window minus #app_screen_rect) stays untouched.
      ctx.app_screen_rect.right.should be < RV_SCREEN.width
      dim = ctx.style.visuals.modal_dim
      ctx.painter.commands.select(Egui::RectCmd)
        .select(&.fill.==(dim))
        .map(&.rect.right)
        .all? { |r| r <= ctx.app_screen_rect.right + 0.5 }.should be_true

      # The panel is clickable under the modal: «Select area» arms the mode.
      btn = ctx.painter.commands.select(Egui::TextCmd).find(&.text.==("Select area")).not_nil!
      click = Egui::Pos2.new(btn.pos.x + 10.0, btn.pos.y + 5.0)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(click),
                             Egui::Event.pointer_pressed(click),
                             Egui::Event.pointer_released(click)], time: 0.048, &app)
      panel.selecting?.should be_true

      # The drag runs over the modal's card (the app area), the release
      # opens the draft dialog listing the MODAL's button.
      p1 = Egui::Pos2.new(10.0, 200.0)
      p2 = Egui::Pos2.new(300.0, 320.0)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(p1),
                             Egui::Event.pointer_pressed(p1)], time: 0.064, &app)
      rv_frame(ctx, events: [Egui::Event.pointer_moved(p2)], time: 0.080, &app)
      rv_frame(ctx, events: [Egui::Event.pointer_released(p2)], time: 0.096, &app)
      panel.selecting?.should be_false
      rv_frame(ctx, time: 0.112, &app)
      texts = ctx.painter.commands.select(Egui::TextCmd).map(&.text)
      texts.should contain("New review")
      texts.any?(&.includes?("Button")).should be_true

      ctx.inspector_enabled = false
      ENV.delete("EGUI_REVIEWS")
    end
  end
end
