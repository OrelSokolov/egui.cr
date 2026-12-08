# ObjectPool — переиспользование объектов стационарного кадра
# (plans/m2-gc.tasks.md): вместо new-каждый-кадр объект захватывается
# из пула и возвращается в него. Boehm собирает только когда есть что
# собирать — кадр без аллокаций не даёт сборщику повода, и STW-паузы
# исчезают как явление. Пул — стопка страховки для GC, а не замена:
# код приложений продолжает жить в Boehm как раньше.
#
# Контракт через модуль ReusableObject (include, не наследование —
# слот предка у виджетов занят своей иерархией, а структуры классам
# не наследуются вовсе): единственное, что пул требует от объекта —
# `clear!`. Семантика: после release очистка делает ОБЪЕКТ (пул зовёт
# clear!, не get — возвращает заново инициализированный в той же
# памяти). Инвариант: после `pool.get` объект семантически равен
# `T.new`.
#
# Ограничения:
# - T — только ссылочный тип. Структурное переиспользование лежит в
#   других механизмах: буферы Array растут до high-water (Painter),
#   POD-срезы режутся из FrameArena — struct в Array и так пере
#   используется байт-в-байт, отдельный пул ему не нужен.
# - Пул однопоточный, как и кадр: никаких локов, кадр строится на
#   одном потоке (см. FrameArena).
# - Trade-off: удерживаемые пулом объекты живут вечно и входят в
#   живое множество — mark-фаза редких сборок чуть длиннее. Плата за
#   нулевую частоту сборок в стационаре; баланс виден в строке
#   gc-бюджета HUD.
module Egui
  module ReusableObject
    # Полная реинициализация: объект после вызова семантически
    # равен .new. Пул зовёт при release; get возвращает очищенное.
    abstract def clear! : Nil
  end

  class ObjectPool(T)
    @free : Deque(T)
    # Guard'ы release: кто вообще выдавался этим пулом и кто лежит
    # в свободном списке сейчас. Идентичность: Set(T) по Reference#==
    # — потому и ограничение на ссылочные типы.
    @owned : Set(T)
    @in_pool : Set(T)
    # Фабрика объектов: по умолчанию T.new (пул-бустрап-конструктор
    # обязателен у типа), для типов без пустого каркаса — переданная
    # Proc (например, первый Ui с реальным Context'ом).
    @make : Proc(T)
    getter live : Int32    # выданы и не возвращены
    getter recycled : Int32 # get, вернувший объект из свободного списка

    def initialize(factory : Proc(T))
      # T — только ссылочный тип (см. шапку): guard на инстанциации.
      # Фабрика обязательна: у части типов (Ui с обязательным Context)
      # нет нуль-аргового каркаса, а макро-проверка арности T.new
      # ненадёжна (has_method? не различает перегрузки).
      {% raise "#{@type}: T must be a reference type — struct reuse lives in Array buffers / FrameArena" unless T < Reference %}
      @make = factory
      @free = Deque(T).new
      @owned = Set(T).new
      @in_pool = Set(T).new
      @live = 0
      @recycled = 0
    end

    # Захват объекта: из свободного списка, иначе новый (рост без
    # предела — «раздуваем по мере необходимости»). clear! зовётся
    # на release, не здесь: из пула выдаётся уже очищенное.
    def get : T
      if (obj = @free.pop?)
        @in_pool.delete(obj)
        @recycled += 1
      else
        obj = @make.call
        @owned.add(obj)
      end
      @live += 1
      obj
    end

    # Вернуть объект: clear! на месте (та же память переинициализируется)
    # и обратно в свободный список. Двойной release и чужие объекты —
    # ArgumentError: в кадровом коде двойной release тихо теряет живой
    # объект, лучше падать при тестировании.
    def release(obj : T) : Nil
      raise ArgumentError.new("object was not issued by this pool") unless @owned.includes?(obj)
      raise ArgumentError.new("double release") if @in_pool.includes?(obj)
      obj.clear!
      @in_pool.add(obj)
      @free.push(obj)
      @live -= 1
    end
  end

  # Стирание типа для per-class пула (Context#pool_for): дженерики в
  # Crystal инвариантны, поэтому Hash(Class, _) хранит упакованный пул,
  # типизированный доступ — каст бокса.
  module PoolBase
  end

  class PoolBox(T)
    include PoolBase

    getter pool : ObjectPool(T)

    def initialize(factory : Proc(T))
      @pool = ObjectPool(T).new(factory)
    end
  end
end
