# i18n — the SEED of the framework's translation layer
# (plans/todo/framework-todo.md → i18n; the full gettext-like layer with
# plurals/bidi is a separate plan). What exists today serves one
# consumer: the INTERACTIVE WINDOW TITLE (see Router#sync_window_title)
# — routed apps whose pages have a localized name read
# "App - Page" in the title bar.
#
# The table is module-global app state (the NavHistory pattern): apps
# register page translations once at boot, the router looks the
# current page up every routed frame.
#
#   Egui::I18n.locale = "ru"
#   Egui::I18n.register("ru", {"main/settings" => "Настройки"})
#
# Lookup by route page_id ("main/settings"), nil when the current
# locale has no entry — the caller keeps its default.

module Egui
  module I18n
    @@locale = "en"
    # locale → page_id → localized title.
    @@pages : Hash(String, Hash(String, String)) =
      {} of String => Hash(String, String)
    # locale → ключ → строка (общая таблица: права Requirements,
    # состояния, любые app-ключи).
    @@strings : Hash(String, Hash(String, String)) =
      {} of String => Hash(String, String)

    # The active locale — the lookup key into the pages table.
    def self.locale : String
      @@locale
    end

    def self.locale=(locale : String) : String
      @@locale = locale
    end

    # Merge `pages` into a locale's table (a re-register updates the
    # individual entries, never clears the rest).
    def self.register(locale : String, pages : Hash(String, String)) : Nil
      table = (@@pages[locale] ||= {} of String => String)
      pages.each { |page_id, title| table[page_id] = title }
    end

    # The localized title for a routed page ("main/settings" →
    # "Настройки") in the current locale; nil when there is no entry.
    def self.page_title(page_id : String) : String?
      @@pages[@@locale]?.try(&.[page_id]?)
    end

    # Общие строки: locale → {ключ => текст}. Ре-регистрация обновляет
    # отдельные записи, остальное не трогает.
    def self.register_strings(locale : String,
                              strings : Hash(String, String)) : Nil
      table = (@@strings[locale] ||= {} of String => String)
      strings.each { |key, text| table[key] = text }
    end

    # Значение по ключу в текущей локали; фолбэк — дефолт-локаль
    # ("en"); nil = перевода нет (потребитель решает: показать сам
    # ключ как диагностику или своё значение).
    def self.t(key : String) : String?
      @@strings[@@locale]?.try(&.[key]?) ||
        (@@locale == "en" ? nil : @@strings["en"]?.try(&.[key]?))
    end

    # Drop every table (spec isolation).
    def self.reset : Nil
      @@pages = {} of String => Hash(String, String)
      @@strings = {} of String => Hash(String, String)
      @@locale = "en"
    end
  end
end
