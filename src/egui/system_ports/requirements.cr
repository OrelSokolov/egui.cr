# System port Requirements: динамический реестр прав приложения.
#
# Паттерн «действие требует системного разрешения» в форме объекта-
# действия (system_ports/action.cr): класс действия макросом
# `requirement` декларирует право (символ + ФУНКЦИИ вычисления
# текстов — литералов в декларации нет), `inherited`-хук
# регистрирует его в этом реестре при загрузке класса. Конструктор
# объекта-действия охраняет (allow! — при отказе обработчик и
# ActionNotAllowed с символом), выполнить можно только через run!.
#
# Контракт:
# - не объявлено действие — права в реестре нет (страница переходов
#   пуста) — источник истины один: код приложения;
# - объявлено, но платформа не ставит чекер (право не гейтится) —
#   allow! проходит, состояние на странице «OK, разрешение дано»;
# - чекер вернул false — allow! зовёт обработчик (дефолтный —
#   сообщение + переход в системные настройки; кастомный ставится
#   приложением через use) и кидает ActionNotAllowed — конструктор
#   объекта-действия не завершится, выполнить действие нельзя;
# - обработчик зовётся ДО raise: дефолтный уводит в настройки сразу,
#   как у краш-репорта — окно системы, а не падение.
#
# Тексты (label/hint) — функции Proc(String), вызываются лениво при
# каждом чтении: локаль/состояние приложения разрешаются на стороне
# показа (i18n.cr — один из потребителей), реестр хранит поведение,
# а не данные.

module Egui
  module SystemPorts
    module Requirements
      # Отказ действия из-за невыполненного требования системы.
      # `action` — символ требования ("[[exact_alarms]]"), по нему же
      # реестр знает, как открыть настройки.
      class ActionNotAllowed < RuntimeError
        getter action : Symbol

        # Функции вычисления текстов действия (локализация — на
        # стороне показа).
        getter label : Proc(String)
        getter hint : Proc(String)

        def initialize(@action : Symbol, @label : Proc(String),
                       @hint : Proc(String), message : String? = nil)
          super(message || "действие требует разрешения системы: #{@action}")
        end
      end

      # Декларация требования: символ + функции вычисления текстов.
      record Decl,
        action : Symbol, label : Proc(String), hint : Proc(String)

      @@items : Hash(Symbol, Decl) = {} of Symbol => Decl
      @@checks = {} of Symbol => Proc(Bool)
      @@fixes = {} of Symbol => Proc(Bool)
      @@handler : Proc(ActionNotAllowed, Nil)? = nil
      @@default_handler : Proc(ActionNotAllowed, Nil)? = nil

      # Регистрация требования — из макро-декларации класса действия
      # (action.cr). Дубликат символа — RuntimeError при загрузке
      # класса: два действия с одним правом должны ссылаться на одно
      # объявление.
      def self.declare(action : Symbol, label : Proc(String),
                       hint : Proc(String)) : Nil
        raise "требование #{action} уже зарегистрировано" if @@items.has_key?(action)
        @@items[action] = Decl.new(action, label, hint)
      end

      # Платформа ставит чекер (true = право выдано) при установке
      # бэкенда порта.
      def self.check(action : Symbol, &block : Proc(Bool)) : Nil
        @@checks[action] = block
      end

      # Платформа ставит фикс — открыть системные настройки права.
      def self.fix(action : Symbol, &block : Proc(Bool)) : Nil
        @@fixes[action] = block
      end

      # Кастомный обработчик отказа (nil — вернуть дефолтный). Зовётся
      # ДО raise из allow!.
      def self.use(handler : Proc(ActionNotAllowed, Nil)?) : Nil
        @@handler = handler
      end

      def self.registered : Array(Symbol)
        @@items.keys
      end

      # Тексты — вычисление функций (лениво, каждый вызов).
      def self.label(action : Symbol) : String
        (@@items[action]?.try(&.label) || -> { action.to_s }).call
      end

      def self.hint(action : Symbol) : String
        (@@items[action]?.try(&.hint) || -> { "" }).call
      end

      # Состояние права: nil — платформа не гейтит его (нет чекера) —
      # на странице переходов рисуется как «OK, разрешение дано».
      def self.granted?(action : Symbol) : Bool?
        (chk = @@checks[action]?) ? chk.call : nil
      end

      # Открыть системные настройки права (фик, без обработчика).
      # Страница переходов зовёт это по тапу на строку.
      def self.open_settings!(action : Symbol) : Bool
        (@@fixes[action]? || -> { false }).call
      end

      # Охрана действия: зовётся в конструкторе объекта-действия.
      # Тихого прохода при отказе нет — обработчик (дефолт: сообщение
      # + настройки) и исключение с символом.
      def self.allow!(action : Symbol) : Nil
        decl = @@items[action]?
        return unless decl # действия с этим правом нет — не наше
        chk = @@checks[action]?
        return if chk.nil? || chk.call
        e = ActionNotAllowed.new(decl.action, decl.label, decl.hint)
        handle(e)
        raise e
      end

      # Сверка реестра вручную (возврат из системных настроек и
      # подобные точки): невыполненные — через обработчик, без raise.
      def self.verify! : Nil
        @@items.each_value do |decl|
          chk = @@checks[decl.action]?
          next if chk.nil? || chk.call
          handle(ActionNotAllowed.new(decl.action, decl.label, decl.hint))
        end
      end

      private def self.handle(e : ActionNotAllowed) : Nil
        if (h = @@handler)
          h.call(e)
        else
          default_handler.call(e)
        end
      rescue ex
        Log.error "requirements handler failed: #{ex.message}"
      end

      # Дефолтный обработчик — как у краш-репорта: понятное сообщение
      # и сразу переход в системные настройки права. Текст вычисляется
      # функциями действия (локализация — на стороне показа).
      private def self.default_handler : Proc(ActionNotAllowed, Nil)
        @@default_handler ||= Proc(ActionNotAllowed, Nil).new do |e|
          label = e.label.call
          Log.error "требование не выполнено: #{e.action} (#{label})"
          MessageBox.warning(
            "#{label}: действие требует разрешения системы. " \
            "Открываем настройки…", "Требуется разрешение")
          @@fixes[e.action]?.try(&.call)
        end
      end
    end
  end
end
