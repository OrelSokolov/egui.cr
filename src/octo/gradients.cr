# Octo::Gradients — курируемый набор градиентов для «иконок-букв»:
# когда у приложения нет своей иконки, octo генерирует её из первой
# буквы имени (латиница / кириллица / цифра) + фиксированного
# градиентного фона. Один и тот же набор виден в ревью-стенде
# examples/appicon_gallery.cr и в HTML-дубликате gradient_icons.html —
# три источника синхронизируются руками: это ДАННЫЕ выбора дизайна
# (ревью закончено — набор заморожен), не конфиг.
#
# Палитры из открытой коллекции uiGradients (ghosh/uiGradients).
# Stdlib-only, как и весь octo: require "egui" сюда НЕ тянутся —
# Egui::Color32 и painter живут в приложении-потребителе.
#
# Направление градиента — 135° (TL→BR), как в иконках iOS; цвет буквы
# подбирается по яркости среднего стопа (тёмная буква на светлых
# палитрах), точечные override'ы — как в ревью-версии HTML.

module Octo
  module Gradients
    VERSION = "1.0.0"

    # Порядок букв = порядок палитр: i-й символ строки получает i-ю
    # палитру. Латиница, полный кириллический алфавит, цифры.
    LETTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZ" +
              "АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ" +
              "0123456789"

    FG_LIGHT = "#ffffff"
    FG_DARK  = "#20242e"

    # Одна палитра набора: имя из uiGradients, группа (для витрин),
    # стопы градиента («#RRGGBB»), буква-владелец и цвет буквы
    # (авто-выбор по яркости либо override из ревью).
    record Palette,
      name : String,
      group : String,
      stops : Array(String),
      letter : Char,
      fg : String

    # {группа, имя, стопы, override цвета буквы?} — override с "!"
    # префиксом, как в gradient_icons.html (переносится один в один).
    private DATA = [
      {"Фиолетовые", "Amin", ["#8E2DE2", "#4A00E0"], nil},
      {"Фиолетовые", "Electric Violet", ["#4776E6", "#8E54E9"], nil},
      {"Фиолетовые", "Neuromancer", ["#f953c6", "#b91d73"], nil},
      {"Фиолетовые", "Ultra Voilet", ["#654ea3", "#eaafc8"], nil},
      {"Фиолетовые", "Farhan", ["#9400D3", "#4B0082"], nil},
      {"Фиолетовые", "Purple Dream", ["#bf5ae0", "#a811da"], nil},
      {"Фиолетовые", "Purpink", ["#7F00FF", "#E100FF"], nil},
      {"Фиолетовые", "Moon Purple", ["#4e54c8", "#8f94fb"], nil},
      {"Фиолетовые", "Amethyst", ["#9D50BB", "#6E48AA"], nil},
      {"Фиолетовые", "Slight Ocean View", ["#a8c0ff", "#3f2b96"], nil},
      {"Фиолетовые", "Kashmir", ["#614385", "#516395"], nil},
      {"Фиолетовые", "Mauve", ["#42275a", "#734b6d"], nil},

      {"Синие", "Bluelagoo", ["#0052D4", "#4364F7", "#6FB1FC"], nil},
      {"Синие", "Skyline", ["#1488CC", "#2B32B2"], nil},
      {"Синие", "Very Blue", ["#0575E6", "#021B79"], nil},
      {"Синие", "Frost", ["#000428", "#004e92"], nil},
      {"Синие", "Royal", ["#141E30", "#243B55"], nil},
      {"Синие", "Cool Blues", ["#2193b0", "#6dd5ed"], nil},
      {"Синие", "Scooter", ["#36D1DC", "#5B86E5"], nil},
      {"Синие", "Blue Raspberry", ["#00B4DB", "#0083B0"], nil},
      {"Синие", "Jupiter", ["#ffd89b", "#19547b"], nil},

      # Тёмные — в середине набора (после синих), чтобы цифры не
      # собирали одни тёмные плитки (итог ревью HTML-версии).
      {"Тёмные", "Moonlit Asteroid", ["#0F2027", "#203A43", "#2C5364"], nil},
      {"Тёмные", "Lawrencium", ["#0f0c29", "#302b63", "#24243e"], nil},
      {"Тёмные", "Steel Gray", ["#1F1C2C", "#928DAB"], nil},
      {"Тёмные", "Deep Sea Space", ["#2C3E50", "#4CA1AF"], nil},
      {"Тёмные", "Mirage", ["#16222A", "#3A6073"], nil},

      {"Бирюзовые", "Reef", ["#00d2ff", "#3a7bd5"], nil},
      {"Бирюзовые", "Aqua Marine", ["#1A2980", "#26D0CE"], nil},
      {"Бирюзовые", "Visions of Grandeur", ["#000046", "#1CB5E0"], nil},
      {"Бирюзовые", "Maldives", ["#B2FEFA", "#0ED2F7"], nil},
      {"Бирюзовые", "Bora Bora", ["#2BC0E4", "#EAECC6"], "!#20242e"},
      {"Бирюзовые", "Chitty Chitty Bang Bang", ["#007991", "#78ffd6"], nil},
      {"Бирюзовые", "Cinnamint", ["#4AC29A", "#BDFFF3"], nil},

      {"Зелёные", "Emerald Water", ["#348F50", "#56B4D3"], nil},
      {"Зелёные", "Mojito", ["#1D976C", "#93F9B9"], nil},
      {"Зелёные", "Quepal", ["#11998e", "#38ef7d"], nil},
      {"Зелёные", "Green Beach", ["#02AAB0", "#00CDAC"], nil},
      {"Зелёные", "Sea Weed", ["#4CB8C4", "#3CD3AD"], nil},
      {"Зелёные", "Lush", ["#56ab2f", "#a8e063"], nil},
      {"Зелёные", "Summer Dog", ["#a8ff78", "#78ffd6"], nil},
      {"Зелёные", "Ibtesam", ["#00F5A0", "#00D9F5"], nil},

      {"Жёлтые и оранжевые", "Sun on the Horizon", ["#fceabb", "#f8b500"], nil},
      {"Жёлтые и оранжевые", "Juicy Orange", ["#FF8008", "#FFC837"], "!#20242e"},
      {"Жёлтые и оранжевые", "Mango", ["#ffe259", "#ffa751"], nil},
      {"Жёлтые и оранжевые", "Citrus Peel", ["#FDC830", "#F37335"], nil},
      {"Жёлтые и оранжевые", "Flare", ["#f12711", "#f5af19"], nil},
      {"Жёлтые и оранжевые", "Burning Orange", ["#FF416C", "#FF4B2B"], nil},
      {"Жёлтые и оранжевые", "Sunrise", ["#FF512F", "#F09819"], nil},
      {"Жёлтые и оранжевые", "Koko Caramel", ["#D1913C", "#FFD194"], "!#20242e"},

      {"Красные и розовые", "Bloody Mary", ["#FF512F", "#DD2476"], nil},
      {"Красные и розовые", "Cherry", ["#EB3349", "#F45C43"], nil},
      {"Красные и розовые", "Day Tripper", ["#f857a6", "#ff5858"], nil},
      {"Красные и розовые", "Vanusa", ["#DA4453", "#89216B"], nil},
      {"Красные и розовые", "Shifter", ["#bc4e9c", "#f80759"], nil},
      {"Красные и розовые", "Blush", ["#B24592", "#F15F79"], nil},
      {"Красные и розовые", "Pinky", ["#DD5E89", "#F7BB97"], nil},
      {"Красные и розовые", "Tranquil", ["#EECDA3", "#EF629F"], nil},
      {"Красные и розовые", "Sweet Morning", ["#FF5F6D", "#FFC371"], nil},
      {"Красные и розовые", "Aubergine", ["#AA076B", "#61045F"], nil},
      {"Красные и розовые", "Purple Love", ["#cc2b5e", "#753a88"], nil},
      {"Красные и розовые", "Grapefruit Sunset", ["#e96443", "#904e95"], nil},

      {"Многоцветные", "Atlas", ["#FEAC5E", "#C779D0", "#4BC0C8"], nil},
      {"Многоцветные", "Nepal", ["#de6161", "#2657eb"], nil},
      {"Многоцветные", "Sublime Vivid", ["#FC466B", "#3F5EFB"], nil},
      {"Многоцветные", "JShine", ["#12c2e9", "#c471ed", "#f64f59"], nil},
      {"Многоцветные", "Wiretap", ["#8A2387", "#E94057", "#F27121"], nil},
      {"Многоцветные", "Argon", ["#03001e", "#7303c0", "#ec38bc"], nil},
      {"Многоцветные", "Lunada", ["#5433FF", "#20BDFF", "#A5FECB"], nil},
      {"Многоцветные", "Azur Lane", ["#7F7FD5", "#86A8E7", "#91EAE4"], nil},
    ] of {String, String, Array(String), String?}

    PALETTES = DATA.each_with_index.map do |(group, name, stops, fg), i|
      Palette.new(name, group, stops, LETTERS[i],
        fg ? fg.not_nil!.lchop('!') : letter_fg(stops))
    end.to_a

    # Витринная группировка: порядок групп = порядок набора.
    def self.groups : Array({String, Array(Palette)})
      grouped = [] of {String, Array(Palette)}
      PALETTES.each do |pal|
        if grouped.last? && grouped.last[0] == pal.group
          grouped.last[1] << pal
        else
          grouped << {pal.group, [pal]}
        end
      end
      grouped
    end

    # Палитра для буквы имени приложения: nil, когда буквы нет в
    # наборе (тогда octo берёт хэш-выбор из PALETTES).
    def self.for_letter(char : Char) : Palette?
      i = LETTERS.index(char.downcase) || LETTERS.index(char.upcase)
      i ? PALETTES[i]? : nil
    end

    # Детерминированный выбор для произвольной строки (имени
    # приложения): буква из набора → её палитра, иначе позиция
    # хэша; одна и та же строка всегда даёт одну и ту же иконку.
    def self.for_name(name : String) : Palette
      ch = name.strip.empty? ? ' ' : name.strip[0]
      if (pal = for_letter(ch))
        pal
      else
        PALETTES[name.hash % PALETTES.size]
      end
    end

    # CSS-спеллинг (ECSS background-gradient / HTML-дубликат).
    def self.css(pal : Palette) : String
      "linear-gradient(135deg, #{pal.stops.join(", ")})"
    end

    # Иконка «буква + градиент» как SVG — исходник для запекания
    # платформенных иконок (PNG/ICO через растеризацию, macOS может
    # брать SVG напрямую). <text> достаточен для векторных
    # потребителей; при растеризации через NanoSVG букву придётся
    # разворачивать в пути (NanoSVG не рендерит <text>) — это
    # забота octo-билдеров, не данных.
    def self.svg(pal : Palette, size : Int32 = 512) : String
      rx = (size * 0.24).round.to_i
      fsize = (size * 0.55).round.to_i
      stops = pal.stops.each_with_index.map do |hex, i|
        %(<stop offset="#{(i.to_f64 / (pal.stops.size - 1)).round(4)}" stop-color="#{hex}"/>)
      end.join
      <<-SVG
      <svg xmlns="http://www.w3.org/2000/svg" width="#{size}" height="#{size}" viewBox="0 0 #{size} #{size}">
      <defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">#{stops}</linearGradient></defs>
      <rect width="#{size}" height="#{size}" rx="#{rx}" fill="url(#g)"/>
      <text x="50%" y="53%" text-anchor="middle" dominant-baseline="middle" font-family="-apple-system, 'Inter', 'Segoe UI', Roboto, 'Noto Sans', sans-serif" font-size="#{fsize}" font-weight="700" fill="#{pal.fg}">#{pal.letter}</text>
      </svg>
      SVG
    end

    # Цвет буквы по яркости среднего стопа (контракт HTML-ревью:
    # luminance > 160 → тёмная буква). Публично — приложение без
    # override-механизма само решает, какой цвет ставить.
    def self.letter_fg(stops : Array(String)) : String
      hex = stops[(stops.size - 1) // 2]
      r = hex[1, 2].to_i(16)
      g = hex[3, 2].to_i(16)
      b = hex[5, 2].to_i(16)
      (0.299 * r + 0.587 * g + 0.114 * b) > 160 ? FG_DARK : FG_LIGHT
    end
  end
end
