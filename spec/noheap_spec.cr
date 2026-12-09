# NoHeap/NoHeapStore (m2-gc.tasks.md M2-T10): упаковка записей
# приложения в атомик-блоки — вне сканируемого графа GC.
require "spec"
require "../src/egui/noheap"

enum Role
  User
  Assistant
  ToolRun
  ToolResult
  Think
  CI
end

class ChatMessage
  include Egui::NoHeap

  property role : Role
  property text : String
  property rows : Int32 = 1
  property wrap_width : Float64 = -1.0

  def initialize(@role : Role, @text : String)
  end
end

class Tiny
  include Egui::NoHeap

  property flag : Bool = false
  property n : Int16 = 0

  def initialize(@flag : Bool = false, @n : Int16 = 0)
  end
end

describe Egui::NoHeapStore do
  it "round-trips a record with enum, String, Int and Float" do
    log = Egui::NoHeapStore(ChatMessage).new
    log << ChatMessage.new(:user, "добавь поле поиска ##{42}")
    log << ChatMessage.new(:assistant, "Готово: индекс перестроен")
    log << ChatMessage.new(Role::ToolResult, "→ 24 examples, 0 failures")

    log.size.should eq 3

    m = log[0]
    m.role.should eq Role::User
    m.text.should eq "добавь поле поиска ##{42}"
    m.rows.should eq 1
    m.wrap_width.should eq -1.0

    log[1].text.should eq "Готово: индекс перестроен"
    log[2].role.should eq Role::ToolResult
  end

  it "round-trips Bool and Int16" do
    s = Egui::NoHeapStore(Tiny).new
    s << Tiny.new(flag: true, n: -300)
    s << Tiny.new
    s[0].flag.should be_true
    s[0].n.should eq -300
    s[1].flag.should be_false
    s[1].n.should eq 0
  end

  it "grows record and text buffers past the initial capacity" do
    log = Egui::NoHeapStore(ChatMessage).new(2) # records capacity = 2
    1000.times do |i|
      log << ChatMessage.new(:user, "строка номер #{i}" + "х" * 100)
    end
    log.size.should eq 1000
    log[0].text.should eq "строка номер 0" + "х" * 100
    log[999].text.should eq "строка номер 999" + "х" * 100
    # texts capacity растёт от 64 KiB: 1000 × ~110 байт > 64 KiB
    log.bytesize.should be > 100_000
  end

  it "keeps empty strings and unicode intact" do
    log = Egui::NoHeapStore(ChatMessage).new
    log << ChatMessage.new(:think, "")
    log << ChatMessage.new(:think, "⠹ Обдумано · 0.9 с")
    log[0].text.bytesize.should eq 0
    log[1].text.should eq "⠹ Обдумано · 0.9 с"
  end

  it "clear resets count; old reads are out of range" do
    log = Egui::NoHeapStore(ChatMessage).new
    log << ChatMessage.new(:ci, "CI passed")
    log.clear
    log.size.should eq 0
    expect_raises(IndexError) { log[0] }
    # после clear можно писать заново
    log << ChatMessage.new(:ci, "CI passed again")
    log[0].text.should eq "CI passed again"
  end
end
