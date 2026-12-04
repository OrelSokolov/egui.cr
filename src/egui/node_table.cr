# NO_MUTATIONS: NodeTable — сплющенное дерево (раздел «Бинарные
# структуры» плана). Дерево Exml::Node (heap-объекты, children-массивы)
# читается один раз на версию контента и укладывается в плоский буфер
# фиксированных записей: обход становится индексной арифметикой без
# аллокаций и указателей. Таблица строится на холодном пути рядом с
# FlowTable (flow_table.cr) и живёт в том же BandFlow-слоте: версия
# контента {store-writes, stylesheet version, doc version} — та же.
#
# Раскладка: top-level дети потока занимают индексы 0..n-1 — ИНВАРИАНТ
# «индекс i в таблице == индекс ребёнка i в kids массиве flow-корня»
# (FlowEntry#node и band2-фильтр ходят по нему напрямую); поддеревья
# дописываются курсором в порядке заполнения. Дети КАЖДОГО узла —
# сплошной диапазон [first_child(i), first_child(i) + child_count(i));
# подъём — parent (NT_NO_PARENT = top-level). sticky-вердикты
# (position: sticky, в т.ч. где-нибудь в поддереве) считаются при
# сплющивании одним пост-ордером и читаются битом флага — вместо
# рекурсии с hash-мемо на hot-пути.
#
# SoA-payload'ы — тексты узлов (text_attr/label_attr) одним сегментом
# байт с оффсетами UInt32: чтение текста не трогает Node.
#
# Отступление от буквы плана: рендер по-прежнему получает Node
# (полная payload-таблица атрибутов — следующий этап); `nodes` —
# параллельный слот-порядок, index→Node O(1) для стадий, которым нужен
# живой узел. Структурные запросы (дети, sticky, наличие детей) —
# только из таблицы.

module Egui
  struct NodeEntry
    getter kind        : UInt16 # словарь тегов (Exml::Kind#value)
    getter flags       : UInt16 # sticky/has-children биты (NodeFlags)
    getter payload     : UInt32 # оффсент текста в SoA-таблице
    getter parent      : UInt32 # индекс родителя; NT_NO_PARENT = top-level
    getter first_child : UInt32 # дети: [first_child, first_child+child_count)

    def initialize(@kind : UInt16, @flags : UInt16, @payload : UInt32,
                   @parent : UInt32, @first_child : UInt32)
    end
  end

  # Контракт NO_MUTATIONS: запись ровно 16 байт — ловится на сборке.
  NT_ENTRY_SIZE = sizeof(NodeEntry)

  module NodeFlags
    STICKY_SELF  = 1_u16 # сам узел sticky (ecss chain / position= attr)
    STICKY       = 2_u16 # в ПОДДЕРЕВЕ узла есть sticky (пост-ордер)
    HAS_CHILDREN = 4_u16
  end

  NT_NO_PARENT = UInt32::MAX

  class NodeTable
    getter entries : Slice(NodeEntry)
    getter child_counts : Slice(UInt32)
    getter nodes : Array(Exml::Node)    # параллельный слот-порядок
    getter texts : Slice(UInt8)         # SoA: все тексты одним сегментом
    getter text_offsets : Slice(UInt32) # size+1 оффсентов

    def initialize(@entries : Slice(NodeEntry),
                   @child_counts : Slice(UInt32),
                   @nodes : Array(Exml::Node),
                   @texts : Slice(UInt8),
                   @text_offsets : Slice(UInt32))
    end

    # Корни — слоты 0..n-1 (инвариант kids-индекса), поддеревья —
    # дописью. sticky_leaf — листовой вердикт (node_sticky?).
    def self.build(kids : Array(Exml::Node),
                   &sticky_leaf : Exml::Node -> Bool) : NodeTable
      if NT_ENTRY_SIZE != 16
        raise "NodeEntry must pack to exactly 16 bytes " \
              "(got #{NT_ENTRY_SIZE}) — see NO_MUTATIONS.md"
      end
      b = Builder.new(sticky_leaf)
      kids.each { |k| b.push_entry(k, NT_NO_PARENT) }
      kids.each_with_index { |k, i| b.fill(k, i) }
      b.finish
    end

    def size : Int32
      @entries.size
    end

    def node(i : Int32) : Exml::Node
      @nodes.unsafe_fetch(i)
    end

    def entry(i : Int32) : NodeEntry
      @entries.unsafe_fetch(i)
    end

    def kind(i : Int32) : Exml::Kind
      Exml::Kind.new(@entries.unsafe_fetch(i).kind.to_i32!)
    end

    def child_count(i : Int32) : Int32
      @child_counts.unsafe_fetch(i).to_i32!
    end

    def children_range(i : Int32) : Range(Int32, Int32)
      fc = @entries.unsafe_fetch(i).first_child.to_i32!
      fc...(fc + child_count(i))
    end

    def parent(i : Int32) : Int32?
      p = @entries.unsafe_fetch(i).parent
      p == NT_NO_PARENT ? nil : p.to_i32!
    end

    # В поддереве узла есть sticky (сам узел или потомок) — band-ход
    # обязан держать такие узлы в отрисовке (position: sticky всплывает
    # обратно во вьюпорт, в потоке полосы их нет).
    def sticky?(i : Int32) : Bool
      (@entries.unsafe_fetch(i).flags & NodeFlags::STICKY) != 0
    end

    def sticky_self?(i : Int32) : Bool
      (@entries.unsafe_fetch(i).flags & NodeFlags::STICKY_SELF) != 0
    end

    def has_children?(i : Int32) : Bool
      (@entries.unsafe_fetch(i).flags & NodeFlags::HAS_CHILDREN) != 0
    end

    # Текст узла из SoA — без касания Node.
    def text(i : Int32) : String
      o = @text_offsets
      from = o.unsafe_fetch(i).to_i32!
      till = o.unsafe_fetch(i + 1).to_i32!
      from == till ? "" : String.new(@texts[from, till - from])
    end

    # ── сборка ──────────────────────────────────────────────────────

    private class Builder
      def initialize(@sticky_leaf : Exml::Node -> Bool)
        @entries = Array(NodeEntry).new(64)
        @counts = Array(UInt32).new(64)
        @nodes = Array(Exml::Node).new(64)
        @text_offsets = Array(UInt32).new(64)
        @text_total = 0_u32
      end

      # Слот узла: текст в SoA, живой узел, запись-заглушка (fc/флаги
      # дозаполняются в fill после детей).
      def push_entry(node : Exml::Node, parent : UInt32) : Nil
        text = node.text_attr || node.label_attr || ""
        size = text.bytesize.to_u32
        @text_offsets << @text_total
        @text_total += size
        @nodes << node
        @entries << NodeEntry.new(node.kind.value.to_u16!, 0_u16,
          @text_total - size, parent, 0_u32)
        @counts << 0_u32
      end

      # Дети узла slot: смежный диапазон дописью, затем рекурсия в
      # каждого; пост-ордером — флаги, first_child, child_count.
      def fill(node : Exml::Node, slot : Int32) : Nil
        cc = node.children.size
        return set_leaf(slot, node) if cc.zero?
        fc = @entries.size
        node.children.each { |c| push_entry(c, slot.to_u32!) }
        node.children.each_with_index { |c, k| fill(c, fc + k) }
        sticky = @sticky_leaf.call(node)
        flags = NodeFlags::HAS_CHILDREN
        flags |= NodeFlags::STICKY_SELF if sticky
        (fc...fc + cc).each do |j|
          sticky ||= (@entries.unsafe_fetch(j).flags & NodeFlags::STICKY) != 0
        end
        flags |= NodeFlags::STICKY if sticky
        set_slot(slot, flags, fc.to_u32, cc.to_u32)
      end

      private def set_leaf(slot : Int32, node : Exml::Node) : Nil
        sticky = @sticky_leaf.call(node)
        flags = sticky ? (NodeFlags::STICKY | NodeFlags::STICKY_SELF) : 0_u16
        set_slot(slot, flags, 0_u32, 0_u32)
      end

      private def set_slot(slot : Int32, flags : UInt16,
                           fc : UInt32, cc : UInt32) : Nil
        e = @entries.unsafe_fetch(slot)
        @entries[slot] = NodeEntry.new(e.kind, flags, e.payload, e.parent, fc)
        @counts[slot] = cc
      end

      def finish : NodeTable
        offsets = Slice(UInt32).new(@text_offsets.size + 1)
        @text_offsets.each_with_index { |v, i| offsets[i] = v }
        offsets[@text_offsets.size] = @text_total
        texts = Slice(UInt8).new(@text_total.to_i32)
        @nodes.each_with_index do |n, i|
          text = n.text_attr || n.label_attr || ""
          text.to_slice.copy_to(texts + offsets[i].to_i32)
        end
        entries = Slice(NodeEntry).new(@entries.size) { |i| @entries[i] }
        counts = Slice(UInt32).new(@counts.size) { |i| @counts[i] }
        NodeTable.new(entries, counts, @nodes, texts, offsets)
      end
    end
  end
end
