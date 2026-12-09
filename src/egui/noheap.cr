# Egui::NoHeap — данные приложения вне графа GC (m2-gc.tasks.md M2-T10).
#
# STW-пауза Boehm = mark ЖИВОГО набора: сколько объектов и указателей
# надо обойти от корней. Приложение, хранящее сто тысяч записей как
# объекты (запись + String на каждую), платит за них при КАЖДОЙ сборке,
# даже если на экране видно тридцать (замеры — plans/m2-gc.tasks.md,
# M2-T9: chat100k, 200k живых объектов, 15-20 мс паузы на телефоне).
#
# NoHeap перекладывает записи в плоские атомик-блоки — память, которую
# bdwgc НЕ сканирует (как Array(Int32) в memory.cr): примитивы лежат
# байтами в буфере записей фиксированной длины, строки — в отдельном
# текст-регионе ([len][байты]), связь — смещения (Int32), а не
# указатели. Весь лог для GC — два объекта вместо 2N.
#
# Использование:
#
#     class ChatMessage
#       include Egui::NoHeap
#
#       property role : Role   # enum
#       property text : String
#     end
#
#     log = Egui::NoHeapStore(ChatMessage).new
#     log << ChatMessage.new(:user, "привет")   # упаковать объект
#     msg = log[0]                              # распаковать в объект
#     log.size
#     log.clear                                 # обнулить (память остаётся)
#
# Правила (проверяются компилятором):
#   - поля-примитивы (Bool/Int*/Float*), enum (база Int32) — байты;
#   - поле String — текст-регион, в записи смещение; чтение возвращает
#     короткоживущий String (для видимых записей — копейки мусора);
#   - прочие типы (ссылки, Symbol, nilable, union) — ошибка компиляции:
#     скрытая в блобе ссылка от GC не видна, цель будет собрана →
#     битый указатель. Замена: enum или индекс (Int32) соседней записи.
#   - только class: структура без ссылок уже плоская и в NoHeap не
#     нуждается (Array(T) компилятор кладёт атомиком сам).
#
# Жизненный цикл — «всё или ничего» (арена): записи не удаляются
# поодиночке; хранилище умирает целиком (GC забирает два блока
# разом) или обнуляется #clear. Для данных с индивидуальными сроками
# жизни NoHeap не нужен — это обычные объекты GC.
#
# NB: генерация — паттерн stdlib-сериализаторов (URI::Params::
# Serializable): тела методов в {% verbatim do %}, раскрытие
# @type.instance_vars отложено до анализа метода — в момент
# macro included поля класса ещё не объявлены.

module Egui
  module NoHeap
    macro included
      {% if @type.struct? %}
        {% raise "NoHeap: #{@type} — struct, он уже плоский: храните Array(#{@type}) напрямую" %}
      {% end %}

      # Размер записи: Bool — 1, String/enum — 4 (смещение/значение),
      # прочие примитивы — sizeof.
      def self.__noheap_record_bytes : Int32
        {% verbatim do %}
          n = 0
          {% for ivar in @type.instance_vars %}
            {% t = ivar.type.resolve? %}
            {% if t.nil? %}
              n += 0
            {% elsif t <= Bool %}
              n += 1
            {% elsif (t <= String) || (t <= Enum) %}
              n += 4
            {% else %}
              n += sizeof({{t.id}})
            {% end %}
          {% end %}
          n
        {% end %}
      end

      # Упаковать self в запись по rec (record_bytes байт): примитивы —
      # байты, String — texts.push → смещение. Курсор p бежит по записи.
      def __noheap_store(rec : Pointer(UInt8), texts) : Nil
        {% verbatim do %}
          p = rec
          {% for ivar in @type.instance_vars %}
            {% t = ivar.type.resolve? %}
            {% if t.nil? %}
              {% raise "NoHeap: поле #{@type}##{ivar.name} : #{ivar.type} — nilable/union не поддерживается" %}
            {% elsif t <= Bool %}
              p.value = @{{ivar.id}} ? 1_u8 : 0_u8
              p += 1
            {% elsif t <= String %}
              p.as(Pointer(Int32)).value = texts.push(@{{ivar.id}})
              p += 4
            {% elsif t <= Enum %}
              p.as(Pointer(Int32)).value = @{{ivar.id}}.value
              p += 4
            {% elsif [Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Float32, Float64].includes?(t) %}
              p.as(Pointer({{t.id}})).value = @{{ivar.id}}
              p += sizeof({{t.id}})
            {% else %}
              {% raise "NoHeap: поле #{@type}##{ivar.name} : #{ivar.type} не поддерживается — только примитивы, enum(Int32) и String; ссылки прячьте как индекс/enum" %}
            {% end %}
          {% end %}
        {% end %}
      end

      # Распаковать запись в self (вызывается на allocate-объекте).
      def __noheap_load(rec : Pointer(UInt8), texts) : Nil
        {% verbatim do %}
          p = rec
          {% for ivar in @type.instance_vars %}
            {% t = ivar.type.resolve? %}
            {% if t <= Bool %}
              @{{ivar.id}} = p.value != 0
              p += 1
            {% elsif t <= String %}
              @{{ivar.id}} = texts.text(p.as(Pointer(Int32)).value)
              p += 4
            {% elsif t <= Enum %}
              @{{ivar.id}} = {{t.id}}.new(p.as(Pointer(Int32)).value)
              p += 4
            {% else %}
              @{{ivar.id}} = p.as(Pointer({{t.id}})).value
              p += sizeof({{t.id}})
            {% end %}
          {% end %}
        {% end %}
      end

      # Собрать объект из записи (allocate + __noheap_load).
      def self.__noheap_unpack(rec : Pointer(UInt8), texts) : self
        obj = allocate
        obj.__noheap_load(rec, texts)
        obj
      end
    end
  end

  # Хранилище NoHeap-записей: буфер записей фикс. длины + текст-регион,
  # оба атомик (Pointer(UInt8).malloc — компилятор кладёт его как
  # malloc_atomic, содержимое не сканируется). Рост — удвоением, как
  # у Array; старый буфер умирает обычным мусором.
  class NoHeapStore(T)
    include Enumerable(T)
    # Текст-регион: конкатенация строк с [len:4][байты]-префиксами;
    # смещение префикса — «адрес» строки внутри региона.
    class Texts
      @buf : Pointer(UInt8)
      @size : Int32 = 0
      @capacity : Int32

      def initialize(@capacity : Int32 = 1 << 16)
        @buf = Pointer(UInt8).malloc(@capacity)
      end

      # Положить текст → смещение его len-префикса.
      def push(text : String) : Int32
        len = text.bytesize
        need = 4 + len
        if @size + need > @capacity
          cap = @capacity
          cap = need if cap < need
          while @size + need > cap
            cap *= 2
          end
          fresh = Pointer(UInt8).malloc(cap)
          @buf.copy_to(fresh, @size)
          @buf = fresh
          @capacity = cap
        end
        off = @size
        (@buf + off).as(Pointer(Int32)).value = len.to_i32!
        text.to_slice.copy_to(@buf + off + 4, len)
        @size += need
        off
      end

      # Прочитать текст по смещению — короткоживущий String.
      def text(off : Int32) : String
        len = (@buf + off).as(Pointer(Int32)).value
        String.new(@buf + off + 4, len)
      end

      def clear : Nil
        @size = 0
      end

      def bytesize : Int32
        @size
      end
    end

    @recs : Pointer(UInt8)
    @count : Int32 = 0
    @rec_capacity : Int32
    @rec_bytes : Int32
    @texts = Texts.new

    def initialize(records : Int32 = 1024)
      @rec_capacity = {records, 1}.max
      @rec_bytes = T.__noheap_record_bytes
      @recs = Pointer(UInt8).malloc(@rec_bytes * @rec_capacity)
    end

    # Размер одной записи (сгенерирован NoHeap).
    def record_bytes : Int32
      @rec_bytes
    end

    # Упаковать и добавить объект.
    def <<(obj : T) : self
      ensure_recs(@count + 1)
      obj.__noheap_store(@recs + @count * @rec_bytes, @texts)
      @count += 1
      self
    end

    def append(obj : T) : Nil
      self << obj
    end

    # Распаковать запись в объект (String-поля — свежие).
    def [](index : Int32) : T
      raise IndexError.new unless index >= 0 && index < @count
      T.__noheap_unpack(@recs + index * @rec_bytes, @texts)
    end

    # Итерация с распаковкой (Enumerable: map/select/… поверх #each).
    def each(& : T ->) : Nil
      i = 0
      while i < @count
        yield T.__noheap_unpack(@recs + i * @rec_bytes, @texts)
        i += 1
      end
    end

    def size : Int32
      @count
    end

    # Обнулить записи и тексты; выделенная память остаётся.
    def clear : Nil
      @count = 0
      @texts.clear
    end

    # Занятые байты (HUD/инспектор).
    def bytesize : Int32
      @count * @rec_bytes + @texts.bytesize
    end

    private def ensure_recs(needed : Int32) : Nil
      return if needed <= @rec_capacity
      cap = @rec_capacity
      while needed > cap
        cap *= 2
      end
      fresh = Pointer(UInt8).malloc(cap * @rec_bytes)
      @recs.copy_to(fresh, @count * @rec_bytes)
      @recs = fresh
      @rec_capacity = cap
    end
  end
end
