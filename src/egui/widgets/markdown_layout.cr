# NO_MUTATIONS: markdown над общим потоковым контрактом
# (`flow_table.cr`): таблица блочного потока документа + словарь
# kind'ов. Потребитель band-пути — `Markdown#ui` (этап 3): таблица
# кэшируется на классе по source, холодный путь (полный обход +
# capture + drift-check) — её строитель; откат — EGUI_MD_FULLWALK=1.
# См. NO_MUTATIONS.md.

require "../flow_table"

module Egui
  class Markdown
    # Общий бинарный контракт (FlowEntry — 32 байта, FlowTable —
    # lower_bound O(log n) + band O(log n+k) + префиксные id-базы).
    alias LayoutEntry = FlowEntry
    alias LayoutTable = FlowTable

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
    LAYOUT_CACHE = {} of String => FlowTable

    # Рабочий буфер захвата: переиспользуется между кадрами и между
    # вызовами (capacity живёт, продукт копируется в Slice при
    # пересборке). Это рабочая лошадка, не результат — результат
    # всегда иммутабельный Slice в FlowTable.
    @@capture : Array(FlowEntry) = Array(FlowEntry).new(1024)
  end
end
