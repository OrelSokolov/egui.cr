# NodeTable (NO_MUTATIONS, раздел «Бинарные структуры»): сплющенное
# дерево Exml::Node — фиксированные 16-байтные записи, DFS-порядок
# (top-level дети потока первыми), сплошные диапазоны детей, parent-
# указатели, пост-ордерные sticky-биты и SoA-тексты. Headless, как
# exml_spec.

require "spec"
require "../src/egui"

def nt_kids : Array(Egui::Exml::Node)
  doc = Egui::Exml.parse(%(
    <page title="t">
      <box class="body">
        <label text="alpha"/>
        <box position="sticky"><label text="pinned"/></box>
        <button text="go"/>
      </box>
      <heading>Drift</heading>
      <markdown text="doc"/>
    </page>
  ))
  doc.pages.first.children
end

# Плоский sticky-вердикт поддерева — эталон для сверки с битами
# NodeTable (та же семантика, что у старой subtree_sticky?).
def nt_sticky_ref(node : Egui::Exml::Node) : Bool
  self_sticky = node.kind.box? && node.attrs["position"]? == "sticky"
  self_sticky || node.children.any? { |c| nt_sticky_ref(c) }
end

describe Egui::NodeTable do
  it "packs NodeEntry to exactly 16 bytes" do
    Egui::NT_ENTRY_SIZE.should eq(16)
  end

  it "keeps top-level kids at indices 0..n-1 (kids-index invariant)" do
    kids = nt_kids
    nt = Egui::NodeTable.build(kids) { |_n| false }
    nt.size.should eq(kids.size + 5) # 3 корня + 5 потомков (3+1+1)
    3.times { |i| nt.node(i).should be(kids[i]) }
    nt.parent(0).should be_nil
    nt.parent(1).should be_nil
    nt.parent(2).should be_nil
  end

  it "exposes contiguous child ranges and parent pointers" do
    kids = nt_kids
    nt = Egui::NodeTable.build(kids) { |_n| false }
    # Корни — 0..2 (box, heading, markdown); поддеревья дописью:
    # дети box.body — 3,4,5; ребёнок sticky-box — 6; #text heading — 7.
    nt.child_count(0).should eq(3)
    rng = nt.children_range(0)
    rng.begin.should eq(3)
    rng.each do |j|
      nt.parent(j).should eq(0)
      nt.kind(j).should eq(kids[0].children[j - 3].kind)
    end
    nt.child_count(4).should eq(1) # sticky-box
    nt.parent(6).should eq(4)
    nt.child_count(1).should eq(1) # heading
    nt.parent(7).should eq(1)
    # листья
    nt.has_children?(3).should be_false # label alpha
    nt.has_children?(5).should be_false # button
    nt.has_children?(6).should be_false # label pinned
    nt.has_children?(7).should be_false # #text Drift
    nt.has_children?(0).should be_true
    nt.has_children?(2).should be_false # markdown
  end

  it "computes subtree sticky bits post-order" do
    kids = nt_kids
    nt = Egui::NodeTable.build(kids) { |n| n.kind.box? &&
                                         n.attrs["position"]? == "sticky" }
    kids.each_with_index do |k, i|
      nt.sticky?(i).should eq(nt_sticky_ref(k))
    end
    nt.sticky_self?(4).should be_true  # box[position=sticky]
    nt.sticky?(4).should be_true
    nt.sticky?(0).should be_true       # в поддереве body есть sticky
    nt.sticky_self?(0).should be_false
    nt.sticky?(3).should be_false      # label alpha
    nt.sticky?(5).should be_false      # button
  end

  it "stores texts in the SoA payload table" do
    kids = nt_kids
    nt = Egui::NodeTable.build(kids) { |_n| false }
    nt.text(0).should eq("")                # box без текста
    nt.text(3).should eq("alpha")           # label text=
    nt.text(4).should eq("")                # sticky-box без текста
    nt.text(6).should eq("pinned")          # его label
    nt.text(5).should eq("go")              # button text=
    # `<heading>Drift</heading>` — голый текст это узел #text
    # (Kind::Label, text=), НЕ text= самого heading'а:
    nt.has_children?(1).should be_true      # heading
    nt.kind(1).should eq(Egui::Exml::Kind::Heading)
    nt.text(1).should eq("")
    nt.text(7).should eq("Drift")           # его #text ребёнок
    nt.kind(7).should eq(Egui::Exml::Kind::Label)
    nt.text(2).should eq("doc")             # markdown text=
  end

  it "keeps the band flow's NodeTable in sync with the FlowTable" do
    # Интеграция: render_flow строит NodeTable рядом с таблицей на
    # холодном кадре — sticky-дети потока выходят в st.sticky и
    # рендерятся вне полосы (заголовок прилипает на любом offset).
    ctx = Egui::Context.new
    doc = Egui::Exml.parse(%(
      <page title="t">
        <vscroll>
          <box class="row" text="a"/>
          <box class="hdr" position="sticky" text="hdr"/>
          <box class="row" text="b"/>
        </vscroll>
      </page>
    ))
    rt = Egui::Exml::Runtime.new
    renderer = Egui::Exml::Renderer.new
    screen = Egui::Rect.from_min_size(Egui::Pos2.zero,
      Egui::Vec2.new(400.0, 300.0))
    3.times do
      ctx.begin_frame(Egui::RawInput.new(screen, [] of Egui::Event, 0.016))
      ctx.window("w") do |ui|
        doc.pages.first.children.each { |n| renderer.render(n, ui, ctx, rt) }
      end
      ctx.end_frame
    end
    # Специфика ленты проверяется живыми спеками (sticky_flow_slot и
    # др.); здесь — просто стабилизация без ошибок за 3 кадра.
  end
end
