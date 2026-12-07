# SystemAction — объект-действие, требующее системного права.
#
# Паттерн: действие с разрешением — это НЕ функция, а объект. Право
# декларируется макросом `requirement` (символ + функции вычисления
# текстов — литералов нет) и регистрируется в реестре АВТОМАТИЧЕСКИ:
# `inherited`-хук материализует в теле подкласса вызов
# `__register_requirements`, который генерирует только макрос
# `requirement`. Класс без декларации не скомпилируется — забыть
# право невозможно. Право проверяется в КОНСТРУКТОРЕ (guard):
# создать объект = проверить право; выполнить — только через run!.
#
#   class SoundAlarmAction < SystemPorts::SystemAction
#     requirement :exact_alarms,
#       label: -> { I18n.t("req.exact_alarms.label") },
#       hint:  -> { I18n.t("req.exact_alarms.hint") }
#
#     def initialize(@id : String, @at : Time, &@job : String ->)
#       super # guard: все requirement'ы класса проверяются здесь
#     end
#
#     def run! : Bool
#       once!
#       Alarm.install(@id, @at, true, @job)
#     end
#   end
#
#   action = SoundAlarmAction.new(id, at) { |key| ... }
#   #      ↑ при отказе — обработчик реестра (дефолт: сообщение +
#   #        системные настройки) и ActionNotAllowed; объект не создан
#   ok = action.run!
#
# run! однократный: действие — единица работы, не ручка; повторный
# вызов — ошибка программирования (RuntimeError).

module Egui
  module SystemPorts
    abstract class SystemAction
      # АвтоРегистрация требования при компиляции/загрузке подкласса:
      # `__register_requirements` генерирует ТОЛЬКО макрос
      # `requirement` — класс без декларации не скомпилируется
      # (undefined method на этой строке).
      macro inherited
        {{ @type.id }}.__register_requirements
      end

      # Декларация права: символ + функции вычисления текстов
      # (Proc(String) — литералы типом не проходят). Право на действие
      # — одно: действие-класс — атомарная единица охраны; несколько
      # прав = композиция действий.
      macro requirement(action, label, hint)
        def self.__register_requirements : Nil
          SystemPorts::Requirements.declare({{action}}, {{label}}, {{hint}})
        end

        def self.__requirement_actions : Array(Symbol)
          [{{action}}]
        end
      end

      # Guard: все requirement'ы класса проверяются при создании
      # объекта. Платформа без чекера — проход (право не гейтится);
      # отказ — обработчик реестра и ActionNotAllowed, объект не
      # создаётся.
      def initialize
        self.class.__requirement_actions.each do |sym|
          Requirements.allow!(sym)
        end
      end

      # Выполнить действие. Однократно.
      abstract def run!

      @ran = false

      private def once! : Nil
        raise "действие #{self.class} уже выполнено" if @ran
        @ran = true
      end
    end
  end
end
