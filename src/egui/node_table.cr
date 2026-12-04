# NO_MUTATIONS: NodeTable — сплющенное дерево (раздел «Бинарные
# структуры» плана). Дерево Exml::Node (heap-объекты, children-массивы)
# читается один раз на версию контента и укладывается в плоский буфер
# фиксированных записей: обход становится индексной арифметикой без
# аллокаций и указателей. Таблица строится на холодном пути рядом с
# FlowTable (flow_table.cr) и живёт в том же BandFlow-слоте: версия
# контента {store-writes, stylesheet version, doc version} — та же.
#
# Порядок узлов — DFS, поддерево целиком перед следующим братом:
# top-level дети потока занимают индексы 0..n-1 (индекс i в таблице ==
# индекс ребёнка i в kids массиве flow-корня), потомки идут следом.
# Дети узла i — сплошной диапазон
# [first_child(i), first_child(i) + child_count(i)); подъём — parent
# (NT_NO_PARENT = top-level). sticky-вердикты (position: sticky,
# в т.ч. где-нибудь в поддереве) считаются при сплющивании одним
# пост-ордером и читаются битом флага — вместо рекурсии с hash-мемо
# на hot-пути.
#
# SoA-payload'ы — тексты узлов (text_attr/label_attr) одним сегментом
# байт с оффсетами UInt32: чтение текста не трогает Node.
#
# Отступление от буквы плана: рендер по-прежнему получает Node
# (полная payload-таблица атрибутов — следующий этап); `nodes` —
# параллельный DFS-порядок, index→Node O(1) для стадий, которым нужен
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
    getter nodes : Array(Exml::Node)    # параллельный DFS-порядок
    getter texts : Slice(UInt8)         # SoA: все тексты одним сегментом
    getter text_offsets : Slice(UInt32) # size+1 оффсентов

    def initialize(@entries : Slice(NodeEntry),
                   @child_counts : Slice(UInt32),
                   @nodes : Array(Exml::Node),
                   @texts : Slice(UInt8),
                   @text_offsets : Slice(UInt32))
    end

    def self.build(kids : Array(Exml::Node),
                   &sticky_leaf : Exml::Node -> Bool) : NodeTable
      if NT_ENTRY_SIZE != 16
        raise "NodeEntry must pack to exactly 16 bytes " \
              "(got #{NT_ENTRY_SIZE}) — see NO_MUTATIONS.md"
      end
      Builder.new(sticky_leaf).tap { |b| kids.each { |k| b.add_root(k) } }.finish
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
      from == till ? "" : String.new(@texts[from, till - from])    end

    # ── сборка ──────────────────────────────────────────────────────

    private class Builder
      def initialize(@sticky_leaf : Exml::Node -> Bool)
        @entries = Array(NodeEntry).new(64)
        @counts = Array(UInt32).new(64)
        @nodes = Array(Exml::Node).new(64)
        @text_parts = Array(Slice(UInt8)).new(64)
        @text_offsets = [0_u32]
        @text_total = 0_u32
      end

      def add_root(kid : Exml::Node) : Nil
        add(kid, NT_NO_PARENT)
      end

      # Pre-order укладка записи, пост-ордер досчёт (после детей):
      # first_child, child_count и sticky-поддерево известны, когда все
      # дети уложены следом за родителем.
      private def add(node : Exml::Node, parent : UInt32) : Nil
        i = @entries.size
        text = node.text_attr || node.label_attr || ""
        bytes = text.to_slice
        @text_parts << bytes
        @text_offsets << @text_total
        @text_total += bytes.size.to_u32
        @nodes << node
        @entries << NodeEntry.new(node.kind.value.to_u16!, 0_u16,
          @text_offsets[-1], parent, 0_u32)
        @counts << 0_u32

        node.children.each { |c| add(c, i.to_u32!) }

        cc = node.children.size
        flags = 0_u16
        fc = cc.zero? ? 0_u32 : (i + 1).to_u32
        sticky = @sticky_leaf.call(node)
        flags |= NodeFlags::STICKY_SELF if sticky
        if cc > 0
          flags |= NodeFlags::HAS_CHILDREN
          # дети лежат [i+1, i+1+cc) — их флаги уже финальные
          (i + 1...i + 1 + cc).each do |j|
            sticky ||= (@entries.unsafe_fetch(j).flags & NodeFlags::STICKY) != 0
          end
        end
        flags |= NodeFlags::STICKY if sticky
        @entries[i] = NodeEntry.new(node.kind.value.to_u16!, flags,
          @text_offsets[i], parent, fc)
        @counts[i] = cc.to_u32
      end

      def finish : NodeTable
        offsets = Slice(UInt32).new(@text_offsets.size)
        @text_offsets.each_with_index { |v, i| offsets[i] = v }
        parts = @text_parts
        total = @text_total.to_i32
        texts = Slice(UInt8).new(total)
        pos = 0
        parts.each do |p|
          p.copy_to(texts + pos)
          pos += p.size
        end
        entries = Slice(NodeEntry).new(@entries.size) { |i| @entries[i] }
        counts = Slice(UInt32).new(@counts.size) { |i| @counts[i] }
        NodeTable.new(entries, counts, @nodes, texts, offsets)
      end
    end
  end
end
