# ObjectPool (m2-gc: пул переиспользуемых объектов стационарного
# кадра): выдача очищенных объектов, рост по мере необходимости,
# отсутствие аллокаций на нагретом пуле, guard'ы release.
require "spec"
require "../src/egui"

private class Probe
  include Egui::ReusableObject

  property n : Int32 = 0
  property tag : String? = nil

  def clear! : Nil
    @n = 0
    @tag = nil
  end
end

describe Egui::ObjectPool do
  it "get on an empty pool allocates a fresh object" do
    pool = Egui::ObjectPool(Probe).new(->{ Probe.new })
    obj = pool.get
    obj.should be_a Probe
    obj.n.should eq 0 # fresh == T.new
    pool.live.should eq 1
    pool.recycled.should eq 0
  end

  it "release clears state in place and get returns the SAME object" do
    pool = Egui::ObjectPool(Probe).new(->{ Probe.new })
    obj = pool.get
    obj.n = 42
    obj.tag = "dirty"

    pool.release(obj)
    pool.live.should eq 0

    again = pool.get
    again.object_id.should eq obj.object_id # реюз памяти, не новая аллокация
    again.n.should eq 0                     # clear! отработал на release
    again.tag.should be_nil
    pool.recycled.should eq 1
    pool.live.should eq 1
  end

  it "a warmed pool stops allocating (grow on demand, then steady)" do
    pool = Egui::ObjectPool(Probe).new(->{ Probe.new })
    objs = Array(Probe).new
    10.times { objs << pool.get }
    10.times { |i| pool.release(objs[i]) } # всё отдано — пул нагрет
    # последующие выдачи — те же десять экземпляров (Reference#== —
    # тождество, Probe == не переопределяет)
    10.times do
      o = pool.get
      objs.includes?(o).should be_true
      pool.release(o)
    end
    pool.recycled.should eq 10
    pool.live.should eq 0
  end

  it "raises on double release" do
    pool = Egui::ObjectPool(Probe).new(->{ Probe.new })
    obj = pool.get
    pool.release(obj)
    expect_raises(ArgumentError, "double release") do
      pool.release(obj)
    end
  end

  it "raises on releasing an object this pool never issued" do
    pool = Egui::ObjectPool(Probe).new(->{ Probe.new })
    stranger = Probe.new
    expect_raises(ArgumentError, "not issued by this pool") do
      pool.release(stranger)
    end
  end

  it "clear! happens on release, not on get (per contract)" do
    # Из пула выдаётся уже очищенное: между release и get никто
    # не трогает объект — проверяем, что clear! был вызван именно
    # при release.
    pool = Egui::ObjectPool(Probe).new(->{ Probe.new })
    obj = pool.get
    obj.n = 7
    pool.release(obj)
    obj.n.should eq 0 # уже очищен ДО следующего get
  end
end

# Контракт модуля: include без реализации clear! не компилируется
# (abstract def). Зафиксировано комментарием — Crystal не даёт
# спекнуть ошибку компиляции.
# private class Bad < ... include Egui::ReusableObject; end  → Error: abstract method
