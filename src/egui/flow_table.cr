# NO_MUTATIONS: общий бинарный контракт результата обхода потока
# (раздел «Бинарные структуры» плана). FlowEntry — одна запись
# layout-таблицы, ровно 32 байта (две на 64-байтную кэш-линию), поля
# от горячих к холодным: y/h читает бинарный поиск, остальное —
# только для выбранных полосой блоков. Float32 точен до пикселя на
# документах до 16.7M px (мантисса 24 бита).
#
# FlowTable — иммутабельный буфер + O(log n + k) выборка полосы и
# префиксные id-базы: band-кадр сеет Ui#child_counter базой блока, и
# пропущенные выше полосы блоки не сдвигают id видимых (тот же
# приём, что Ui#cull_subtree / #virtual_row, на уровне блоков) —
# Memory-состояние (hover, фокус, выделение) переживает прокрутку.
#
# Координаты — CONTENT-space: поток вьюпорт-относителен
# (cursor.y = content_y − offset), capture прибавляет
# Ui#scroll_port.offset, поиск полосы отнимает. Кэш переживает скролл.
#
# Потребители: Markdown (LAYOUT_CACHE по source) и Exml::Renderer
# (per-page таблица с версией контента) — см. NO_MUTATIONS.md.

module Egui
  struct FlowEntry
    getter y : Float32        # верх блока в content-space
    getter h : Float32        # высота потока (extent dy)
    getter id_span : UInt32   # сколько child-id занимает блок
    getter node : UInt32      # индекс узла в списке потока
    getter x : Float32        # левый край блока в content-space
    getter kind : UInt8       # словарь потребителя (markdown kind_code и т.п.)
    getter level : UInt8      # уровень заголовка / глубина
    getter flags : UInt16     # sticky/interactive/anchor (этап 4)
    getter reserved : UInt64  # до 32 байт; якорь id при надобности

    def initialize(@y : Float32, @h : Float32, @id_span : UInt32,
                   @node : UInt32, @x : Float32, @kind : UInt8,
                   @level : UInt8, @flags : UInt16, @reserved : UInt64)
    end

    # reserved — бит-пак состояния потока ребёнка: младшие 32 бита —
    # дельта нарисованной границы (min_rect.max.y − y0 в content-
    # space; длина потока h — это курсор, нарисованная граница меньше
    # на хвостовые отступы последнего блока — ScrollArea/фоны судят
    # по min_rect, и синтез по длине потока давал фантомную высоту,
    # перелетавшую knife-edge guard скроллбара); старшие 32 — входящий
    # хвостовой margin предыдущего брата (Float32, NaN = не задан) —
    # источник коррекции #apply_flow_gap: фильтр band-кадра
    # восстанавливает его ПЕРЕД ребёнком, и коррекция совпадает с
    # полным обходом (иначе первый после пропусков отрисованный блок
    # уезжал на gap-коррекции пропущенных соседей).
    def self.pack_state(bottom_delta : Float64, prev_margin : Float64?) : UInt64
      low = bottom_delta.to_f32!.unsafe_as(UInt32).to_u64
      hi = (prev_margin || Float64::NAN).to_f32!.unsafe_as(UInt32).to_u64
      low | (hi << 32)
    end

    def bottom_delta : Float32
      @reserved.to_u32!.unsafe_as(Float32)
    end

    def prev_margin : Float64?
      hi = (@reserved >> 32).to_u32!.unsafe_as(Float32).to_f64
      hi.nan? ? nil : hi
    end
  end

  # Контракт NO_MUTATIONS: запись ровно 32 байта. sizeof — compile-
  # time константа; нарушение раскладки ловится на первой сборке.
  FLOW_ENTRY_SIZE = sizeof(FlowEntry)

  class FlowTable
    getter entries : Slice(FlowEntry)
    getter id_bases : Slice(UInt64)
    getter width : Float64
    # Нарисованная высота потока: max(y + bottom_delta) относительно
    # верха — то, чем был бы inner.min_rect при полном обходе
    # (ScrollArea/фоны судят по нему). Длина потока — total_height.
    getter painted_height : Float64
    # Подтверждена ли таблица вторым независимым снятием. На первом
    # кадре поток меряется КОРЯВО (первокадровый квирк движка: тело
    # very_long_scroll меряется 2072px вместо 12021 — воспроизводится
    # чистым walk'ом без band-кода) — свежесобранная таблица
    # provision-альная и НЕ ведёт рендер, пока следующее снятие не
    # совпало (drift → пересборка, снова provision-альная). Цена —
    # один лишний холодный кадр на холодный старт.
    property confirmed : Bool = false

      def self.build(capture : Array(FlowEntry), width : Float64) : FlowTable
        if FLOW_ENTRY_SIZE != 32
          raise "FlowEntry must pack to exactly 32 bytes " \
                "(got #{FLOW_ENTRY_SIZE}) — see NO_MUTATIONS.md"
        end
        entries = Slice(FlowEntry).new(capture.size) { |i| capture[i] }
        # Префиксные суммы id_span: id-база блока i — сколько child-id
        # накопили ВСЕ блоки выше.
        bases = Slice(UInt64).new(capture.size)
        acc = 0_u64
        capture.each_with_index do |e, i|
          bases[i] = acc
          acc += e.id_span
        end
        top = capture.empty? ? 0.0 : capture[0].y.to_f64
        painted = capture.max_by? { |e| e.y.to_f64 + e.bottom_delta.to_f64 }
        painted = painted ? (painted.y.to_f64 + painted.bottom_delta.to_f64 - top) : 0.0
        FlowTable.new(entries, bases, width, painted)
      end

    def initialize(@entries : Slice(FlowEntry),
                   @id_bases : Slice(UInt64), @width : Float64,
                   @painted_height : Float64)
    end

    def size : Int32
      @entries.size
    end

    def id_base(i : Int32) : UInt64
      @id_bases[i]
    end

    # Полный поток: верх первого блока и суммарная высота (band-кадр
    # синтезирует из них min_rect контента — ScrollArea измеряет
    # размер из inner.min_rect).
    def top : Float64
      @entries.empty? ? 0.0 : @entries[0].y.to_f64
    end

    def total_height : Float64
      return 0.0 if @entries.empty?
      last = @entries.last
      (last.y + last.h - @entries[0].y).to_f64
    end

    # Первый индекс с y >= y0. Поток строго не убывает по y
    # (инвариант сборки) — классический lower_bound.
    def lower_bound(y : Float64) : Int32
      lo = 0
      hi = @entries.size
      while lo < hi
        mid = (lo + hi) // 2
        if @entries[mid].y < y
          lo = mid + 1
        else
          hi = mid
        end
      end
      lo
    end

    # Диапазон индексов [from, till) блоков, пересекающих полосу
    # [y0, y1). O(log n + k).
    def band_range(y0 : Float64, y1 : Float64) : Tuple(Int32, Int32)
      i = lower_bound(y0)
      # Предыдущий блок ещё может пересекать y0 — полоса режет его
      # хвост (пол-абзаца над вьюпортом).
      i -= 1 if i > 0 && @entries[i - 1].y + @entries[i - 1].h > y0
      till = i
      while till < @entries.size && @entries[till].y < y1
        till += 1
      end
      {i, till}
    end

    # Блоки полосы — по записи (shadow-поиск).
    def band(y0 : Float64, y1 : Float64, & : FlowEntry ->) : Int32
      from, till = band_range(y0, y1)
      count = 0
      while from < till
        yield @entries[from]
        count += 1
        from += 1
      end
      count
    end

    # Инварианты сборки: y не убывает; зазор между блоками не больше
    # полпикселя. Возвращает число нарушений — верификация считает их
    # в Bench-счётчик, не бросая: таблица — продукт наблюдения.
    def integrity_violations : Int32
      return 0 if @entries.size < 2
      v = 0
      (1...@entries.size).each do |i|
        prev = @entries[i - 1]
        cur = @entries[i]
        v += 1 if cur.y < prev.y
        v += 1 if (cur.y - (prev.y + prev.h)).abs > 0.5
      end
      v
    end

    # Сверка кэша с наблюдением: та же длина, y/h/x в пределах
    # четверти пикселя (Float32-округление записи против
    # Float64-наблюдения), id_span и kind совпадают. Любое
    # расхождение — пересборка: инвалидация ЯВНАЯ и полная.
    def self.drifted?(entries : Slice(FlowEntry),
                      capture : Array(FlowEntry)) : Bool
      return true if entries.size != capture.size
      capture.each_with_index do |e, i|
        o = entries.unsafe_fetch(i)
        return true if (e.y - o.y).abs > 0.25 || (e.h - o.h).abs > 0.25 ||
                       (e.x - o.x).abs > 0.25 ||
                       e.id_span != o.id_span || e.kind != o.kind
      end
      false
    end
  end
end
