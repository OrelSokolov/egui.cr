# NO_MUTATIONS: layout markdown-документа как ДАННЫЕ. `Markdown#ui`
# ничего не возвращает — он мутирует painter/Ui/Memory по ходу обхода,
# и координаты блока существуют только транзитом в курсоре
# (NO_MUTATIONS.md). Здесь появляется продукт обхода: плоский бинарный
# буфер `LayoutEntry` фиксированного размера (32 байта, две записи на
# кэш-линию) + `LayoutTable` поверх него с O(log n + k) выборкой
# видимой полосы и префиксными id-базами.
#
# Этап 1 (shadow): старый обход остаётся авторитетным; по ходу него
# захватывается {y, h, x, id_span, kind} каждого top-level блока,
# сверяется с кэшированной таблицей и при расхождении таблица
# пересобирается. Этап 3 (band): кадр с живой таблицей ВООБЩЕ не
# обходит документ — lower_bound находит полосу, рендерятся только
# пересекающие её блоки (id-база из префиксных сумм — пропущенные
# блоки не сдвигают id видимых), полный экстент синтезируется из
# таблицы (ScrollArea читает content size из inner.min_rect).
#
# Координаты потока — вьюпорт-относительные (cursor.y = content_y −
# offset; clip в том же пространстве, поэтому ниже-клип cull и
# работает), таблица хранит CONTENT-space (capture прибавляет
# scroll_port.offset, поиск полосы отнимает): кэш переживает скролл.
#
# Откат этапа 3: EGUI_MD_FULLWALK=1 — каждый кадр полным обходом
# (роловбэк на один релизный цикл, как EGUI_EXML_CULL).

require "../exml"

module Egui
  class Markdown
    # Одна запись layout-таблицы. 32 байта ровно (ENTRY_SIZE-check при
    # сборке): две записи на 64-байтную кэш-линию, поля упорядочены от
    # горячих (y/h — их читает бинарный поиск) к холодным. Float32
    # точен до пикселя на документах до 16.7M px (мантисса 24 бита) —
    # наш рекорд 408k px далёк от границы.
    struct LayoutEntry
      getter y : Float32        # верх блока в content-space
      getter h : Float32        # высота потока (extent dy)
      getter id_span : UInt32   # сколько child-id занимает блок
      getter node : UInt32      # индекс top-level узла (nodes_cached)
      getter x : Float32        # левый край блока в content-space
      getter kind : UInt8       # p/pre/table/… — kind_code ниже
      getter level : UInt8      # уровень заголовка (h1→1 … h6→6), иначе 0
      getter flags : UInt16     # sticky/interactive/anchor (этап 4)
      getter reserved : UInt64  # до 32 байт; якорь id при надобности

      def initialize(@y : Float32, @h : Float32, @id_span : UInt32,
                     @node : UInt32, @x : Float32, @kind : UInt8,
                     @level : UInt8, @flags : UInt16, @reserved : UInt64)
      end
    end

    # Контракт NO_MUTATIONS: запись ровно 32 байта (две на кэш-линию).
    # sizeof структуры — compile-time константа; нарушение раскладки
    # ловится на первой сборке таблицы.
    ENTRY_SIZE = sizeof(LayoutEntry)

    def self.build_table(capture : Array(LayoutEntry),
                         width : Float64) : LayoutTable
      if ENTRY_SIZE != 32
        raise "Markdown::LayoutEntry must pack to exactly 32 bytes " \
              "(got #{ENTRY_SIZE}) — see NO_MUTATIONS.md"
      end
      entries = Slice(LayoutEntry).new(capture.size) { |i| capture[i] }
      # Префиксные суммы id_span: id-база блока i — сколько child-id
      # накопили ВСЕ блоки выше. Band-кадр сеет body.child_counter этой
      # базой, и id видимых блоков совпадают с полным обходом байт-в-
      # байт (hover/фокус/выделение в Memory переживают переключение
      # полосы).
      bases = Slice(UInt64).new(capture.size)
      acc = 0_u64
      capture.each_with_index do |e, i|
        bases[i] = acc
        acc += e.id_span
      end
      LayoutTable.new(entries, bases, width)
    end

    # Словарь блоков, уложенный в байт (LayoutEntry#kind).
    def self.kind_code(name : String) : UInt8
      case name
      when "p"          then 1_u8
      when "li"         then 2_u8
      when "pre"         then 3_u8
      when "blockquote" then 4_u8
      when "ul"         then 5_u8
      when "ol"         then 6_u8
      when "hr"         then 7_u8
      when "img"         then 8_u8
      when "table"       then 9_u8
      when "h1"          then 10_u8
      when "h2"          then 11_u8
      when "h3"          then 12_u8
      when "h4"          then 13_u8
      when "h5"          then 14_u8
      when "h6"          then 15_u8
      else                    0_u8
      end
    end

    # Уровень заголовка из имени тега ("h3" → 3); не-заголовки — 0
    # (lchop безопасен: "hr" → "r", to_i? — nil).
    def self.kind_level(name : String) : UInt8
      (name.lchop('h').to_i? || 0).to_u8!
    end

    # Layout-таблица: иммутабельные Slice'ы + ширина измерения.
    # Кэшируется на классе по source (как PARSE_CACHE и соседние) —
    # кадр только ЧИТАЕТ её.
    class LayoutTable
      getter entries : Slice(LayoutEntry)
      getter id_bases : Slice(UInt64)
      getter width : Float64

      def initialize(@entries : Slice(LayoutEntry),
                     @id_bases : Slice(UInt64), @width : Float64)
      end

      def size : Int32
        @entries.size
      end

      def id_base(i : Int32) : UInt64
        @id_bases[i]
      end

      # Полный поток в content-space: верх первого блока (content-ноль
      # потока — она же точка отсчёта таблицы) и суммарная высота.
      # Band-кадр синтезирует из них min_rect контента (ScrollArea
      # измеряет размер из inner.min_rect).
      def top : Float64
        @entries.empty? ? 0.0 : @entries[0].y.to_f64
      end

      def total_height : Float64
        return 0.0 if @entries.empty?
        last = @entries.last
        (last.y + last.h - @entries[0].y).to_f64
      end

      # Первый индекс с y >= y0. Поток строго не убывает по y
      # (инвариант сборки), так что это классический lower_bound.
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
      # [y0, y1). O(log n + k): один lower_bound плюс линейный проход
      # ровно по пересекающим.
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

      # Блоки полосы — по записи (shadow-поиск этапа 1).
      def band(y0 : Float64, y1 : Float64, & : LayoutEntry ->) : Int32
        from, till = band_range(y0, y1)
        count = 0
        while from < till
          yield @entries[from]
          count += 1
          from += 1
        end
        count
      end

      # Инварианты сборки: y не убывает; зазор между блоками (хвост
      # предыдущего → голова следующего) не больше полпикселя.
      # Возвращает число нарушений — shadow-верификация считает их в
      # Bench-счётчик (md.layout.gap), не бросая: таблица — продукт
      # наблюдения, а не вера.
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
    end

    # Откат этапа 3: EGUI_MD_FULLWALK=1 держит каждый кадр на полном
    # обходе (сборка таблицы продолжается — полоса не используется).
    @@fullwalk : Bool = ENV["EGUI_MD_FULLWALK"]? ? ENV["EGUI_MD_FULLWALK"] != "0" : false

    def self.fullwalk=(v : Bool) : Bool
      @@fullwalk = v
    end

    def self.fullwalk? : Bool
      @@fullwalk
    end

    # Кэш по source, ширина внутри записи (смена ширины окна —
    # пересборка). Ограничен, как соседние кэши виджета.
    LAYOUT_CACHE = {} of String => LayoutTable

    # Рабочий буфер захвата: переиспользуется между кадрами и между
    # вызовами (capacity живёт, продукт копируется в Slice при
    # пересборке). Это рабочая лошадка, не результат — результат
    # всегда иммутабельный Slice в LayoutTable.
    @@capture : Array(LayoutEntry) = Array(LayoutEntry).new(1024)

    # Сверка кэша с наблюдением: та же длина, y/h/x в пределах четверти
    # пикселя (Float32-округление записи против Float64-наблюдения),
    # id_span и kind совпадают. Любое расхождение — пересборка
    # (счётчик md.layout.miss): инвалидация ЯВНАЯ и полная, никакой
    # надежды на «само-лечение при прокрутке» (урок cull-записей).
    def self.drifted?(entries : Slice(LayoutEntry),
                      capture : Array(LayoutEntry)) : Bool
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
