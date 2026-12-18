# Egui::DebugPage — встроенная страница «Отладка» (main/settings/debug).
#
# Страница настроек разработчика, живущая в ДВИЖКЕ и потому доступная в
# каждом приложении по умолчанию, без правок кода приложения: движок
# объявляет её в `Context#routes` после деклараций приложения (см.
# router.cr — точка инъекции). Вся движковая диагностика, которую
# приложения раньше таскали в своих настройках (тумблеры FPS/REAL_FPS/
# FRAME_OVERLAY), переезжает сюда; приложение-специфичная диагностика
# остаётся в приложениях.
#
# Построена кодом из фреймворковых виджетов (AppBar/Card/ListTile/
# Switch — как inspectors), стили — те же имена классов дизайн-системы
# (app_bar / card-list / list_tile / section-title / switch / note-line):
# дефолты захардкожены в DefaultTheme (см. default_theme.cr), а ecss
# приложения мержится ПОВЕРХ — в приложениях с дизайн-системой страница
# подхватывает их палитру, стили перестали копироваться из приложения в
# приложение.
#
# Персистентность: файлы-флаги "on"/"off" в UserDirs.config/egui (та же
# схема, что у приложений); применяются один раз при первом объявлении
# роутов (не при показе — HUD должен висеть с первого кадра), env-
# переменные (EGUI_BENCH и родня) при заданном значении имеют приоритет
# над файлом.
#
# «Режим оформления» — переключение @media-слоя стилей на лету (см.
# StyleSheet#forced_media=): форс подменяет вьюпорт, media-правила
# приложения и дефолтной темы матчатся по нему — дизайн видно в любом
# окне и на любом устройстве, выбор персистится как строка в том же
# каталоге.

module Egui
  module DebugPage
    ADDRESS = "main/settings/debug"
    TITLE   = "Отладка"

    # Appbody-геометрия страницы настроек приложений (pad 16/10/22, зазор
    # 12 между секциями) — вертикальный ритм той же дизайн-системы.
    PAD_SIDE   = 16.0
    PAD_TOP    = 10.0
    PAD_BOTTOM = 22.0
    GAP        = 12.0

    @@booted = false
    @@page_block : Proc(Ui, Nil)? = nil

    # Шов к бенч-флагам драйвера: ядро `require "egui"` driver-free, страница
    # не может звать FrameBench напрямую. Sokol ставит свою реализацию при
    # загрузке (driver_selector.cr); без драйвера (headless-спеки) работает
    # стаб — тумблеры читают false, сеттеры no-op.
    class BenchBridge
      def hud? : Bool
        false
      end

      # Вкл/выкл HUD производительности (EGUI_BENCH: full-таблица + сам
      # оверлей — семантика переключателя «Показывать FPS» приложений).
      def hud=(v : Bool) : Nil
      end

      def realfps? : Bool
        false
      end

      def realfps=(v : Bool) : Nil
      end

      def overlay? : Bool
        false
      end

      def overlay=(v : Bool) : Nil
      end

      def graph? : Bool
        false
      end

      def graph=(v : Bool) : Nil
      end

      # Живая частота кадров контента; nil, пока нет замеров.
      def real_fps : Float64?
        nil
      end

      # Оценка CPU-частоты кадров (1000/мс последнего кадра); nil.
      def cpu_fps : Int32?
        nil
      end

      # Фактический MSAA свопчейна (сэмплов на пиксель): 1 = выкл.
      # Android-специфика: решается boot-файлом до старта Crystal (тумблер
      # «MSAA 4×» действует после перезапуска), Sokol доносит число сюда.
      def sample_count : Int32
        1
      end
    end

    @@bench : BenchBridge = BenchBridge.new

    def self.bench=(b : BenchBridge) : Nil
      @@bench = b
    end

    private def self.bench : BenchBridge
      @@bench
    end

    # Объявить страницу этого кадра. Вызывается из Context#routes ПОСЛЕ
    # блока приложения: реестр страниц — обычный Hash, приложение не
    # участвует; регистрация стоит дёшево (страница не на стеке — не
    # рисуется). Здесь же — раз при первом вызове — применяются
    # сохранённые флаги: до первого рендера, чтобы HUD с первого кадра
    # (контракт приложений раньше). Сохранённый «Режим оформления»
    # применяется так же (форс вьюпорта живёт с первого кадра, страница
    # может ни разу не открыться).
    def self.declare(r : Router, ctx : Context) : Nil
      boot_flags
      apply_media_mode(ctx, media_mode)
      r.page(ADDRESS, title: TITLE, &page_block)
    end

    # Один Proc на процесс (мемо, как @page_blocks exml-рендерера):
    # объявление повторяется каждый кадр, замыкание не пересоздаётся.
    private def self.page_block : Proc(Ui, Nil)
      @@page_block ||= ->(ui : Ui) { render(ui) }
    end

    private def self.render(ui : Ui) : Nil
      ctx = ui.ctx
      # Живые числа секции «Состояние» меняются каждый кадр — страница
      # отладки не экономит на repaint (это ровно то, что делает HUD).
      ctx.request_repaint
      # Шапка — как у exml-страниц приложений: app-bar поверх штатного
      # хрома роутера (title: у r.page даёт ему кнопку «назад»).
      if (router = ctx.router?)
        ui.app_bar(TITLE, back: true, id: "debug_app_bar",
          on_back: ->{ router.back; nil })
      else
        ui.app_bar(TITLE, back: true, id: "debug_app_bar")
      end
      # Тело — мобильный скаффолд exml_mobile (<screen>): скролл на весь
      # остаток, полоса скрыта (приложения рисуют свою поверх контента).
      ui.scroll_area(max_height: {ui.available_height, 1.0}.max,
        id: Id.from("debug_body"), show_bars: false) { |inner| body(inner) }
    end

    # ── раскладка тела: appbody приложений (каждая секция — своя
    # клетка child_ui, зазор GAP между ними) ─────────────────────────
    private def self.body(ui : Ui) : Nil
      x = ui.cursor.x + PAD_SIDE
      w = {ui.available_width - PAD_SIDE * 2.0, 1.0}.max
      bottom = ui.cursor.y + PAD_TOP

      bottom = cell(ui, x, bottom, w) do |c|
        c.add(SectionTitle.new("ДИАГНОСТИКА"))
      end
      bottom = cell(ui, x, bottom + GAP, w) { |c| diagnostics_card(c) }
      bottom = cell(ui, x, bottom + GAP, w) do |c|
        c.add(SectionTitle.new("ОФОРМЛЕНИЕ"))
      end
      bottom = cell(ui, x, bottom + GAP, w) { |c| mode_card(c) }
      bottom = cell(ui, x, bottom + GAP, w) do |c|
        c.add(SectionTitle.new("СОСТОЯНИЕ"))
      end
      bottom = cell(ui, x, bottom + GAP, w) { |c| state_card(c) }
      bottom = cell(ui, x, bottom + GAP, w) do |c|
        c.add(NoteLine.new("Страница встроена в egui.cr — одинакова во всех приложениях"))
      end
      ui.allocate_at_least(Vec2.new(ui.available_width,
        bottom + PAD_BOTTOM - ui.cursor.y))
    end

    # Клетка appbody: ребёнок рисуется в своей области, потоку
    # возвращается занятая высота (возвращает нижнюю границу контента).
    private def self.cell(ui : Ui, x : Float64, y : Float64, w : Float64,
                          & : Ui ->) : Float64
      cell = ui.child_ui(Rect.from_min_size(
        Pos2.new(x, y), Vec2.new(w, {ui.available_height, 1.0}.max)))
      yield cell
      {cell.min_rect.bottom, y}.max
    end

    # ── секция «Диагностика»: тумблеры бенч-оверлеев ──────────────────
    private def self.diagnostics_card(ui : Ui) : Nil
      card = Card.new(id: "debug_diag_card") { |inner|
        b = bench
        toggle_row(inner, "Показывать FPS",
          "оверлей производительности EGUI_BENCH в углу экрана",
          "show_fps", b.hud?) do |v|
          b.hud = v
          Prefs.write("show_fps", v)
        end
        toggle_row(inner, "Real FPS",
          "пилюля живой частоты кадров контента (REAL_FPS)",
          "real_fps", b.realfps?) do |v|
          b.realfps = v
          Prefs.write("real_fps", v)
        end
        toggle_row(inner, "Счётчик кадров",
          "крупный счётчик кадров рендера (FRAME_OVERLAY)",
          "frame_overlay", b.overlay?) do |v|
          b.overlay = v
          Prefs.write("frame_overlay", v)
        end
        toggle_row(inner, "График кадров",
          "столбчатый график времени кадра (EGUI_BENCH_GRAPH)",
          "graph", b.graph?) do |v|
          b.graph = v
          Prefs.write("graph", v)
        end
        # MSAA свопчейна (Android only): EGL-конфиг собирается в
        # sokol_main ДО старта Crystal-рантайма, так что тумблер пишет
        # файл files/egui/msaa, который шим читает при следующем
        # запуске (sh_android_msaa_pref). Десктоп берёт msaa из
        # run(msaa:) — строки здесь не нужно.
        {% if flag?(:android) %}
          toggle_row(inner, "MSAA 4×",
            "сглаживание кромок свопчейна (дорого по памяти/пропускной); применяется ПОСЛЕ ПЕРЕЗАПУСКА",
            "msaa", Prefs.flag?("msaa")) do |v|
            Prefs.write("msaa", v)
          end
        {% end %}
      }
      card.element_class = "card-list"
      ui.add(card)
    end

    # Строка-тумблер: свитч в трейлинг-слоте; тап по строке переключает
    # то же (switch «съедает» свой тап — по строке не стреляет).
    private def self.toggle_row(ui : Ui, title : String, subtitle : String,
                                key : String, checked : Bool,
                                &on_flip : Bool ->) : Nil
      switched = false
      resp = ui.list_tile(title, subtitle, id: "debug_row_#{key}",
        divider: true) do |t|
        sw = t.switch(checked, id: "debug_sw_#{key}")
        if sw.changed?
          switched = true
          on_flip.call(!checked)
        end
      end
      on_flip.call(!checked) if resp.clicked? && !switched
    end

    # ── секция «Оформление»: режим @media-слоя стилей ─────────────────
    # Синтетические вьюпорты форса (логические точки): мобильный — под
    # брейкпоинтом DefaultTheme::MOBILE_MAX (600), десктоп — над; авто —
    # живой вьюпорт окна/устройства.
    MOBILE_VIEWPORT  = {390.0, 844.0}
    DESKTOP_VIEWPORT = {1280.0, 800.0}

    @@media_mode : String? = nil

    # Текущий режим (ленивое чтение файла, дальше — память): auto /
    # mobile / desktop.
    def self.media_mode : String
      @@media_mode ||= (Prefs.value?("media_mode") || "auto")
    end

    private def self.media_mode=(mode : String) : Nil
      @@media_mode = mode
      Prefs.write("media_mode", mode)
    end

    # Применить режим к теме контекста: форс вьюпорта media-условий
    # (StyleSheet#forced_media=), nil = живой вьюпорт. Каждый кадр из
    # #declare — дёшево (ранний выход при том же значении), переживает
    # подмену темы приложением.
    def self.apply_media_mode(ctx : Context, mode : String) : Nil
      ctx.stylesheet.forced_media =
        case mode
        when "desktop" then DESKTOP_VIEWPORT
        when "mobile"  then MOBILE_VIEWPORT
        else                nil
        end
    end

    private def self.mode_card(ui : Ui) : Nil
      current = media_mode
      card = Card.new(id: "debug_mode_card") { |inner|
        mode_row(inner, "Авто", "настоящий вьюпорт окна/устройства",
          current == "auto", "auto")
        mode_row(inner, "Мобильный",
          "узкий вьюпорт — мобильные @media-правила стилей",
          current == "mobile", "mobile")
        mode_row(inner, "Десктоп",
          "широкий вьюпорт — desktop-слой @media-правил стилей",
          current == "desktop", "desktop", last: true)
      }
      card.element_class = "card-list"
      ui.add(card)
    end

    # Строка-радио режима: точка в трейлинг-слоте, тап по строке
    # выбирает то же (radio «съедает» свой тап).
    private def self.mode_row(ui : Ui, title : String, subtitle : String,
                              selected : Bool, value : String,
                              last : Bool = false) : Nil
      picked = false
      resp = ui.list_tile(title, subtitle, id: "debug_mode_#{value}",
        divider: !last) do |t|
        radio = t.radio(selected, "")
        if radio.changed?
          picked = true
          media_mode_pick(ui.ctx, value)
        end
      end
      media_mode_pick(ui.ctx, value) if resp.clicked? && !picked
    end

    # Выбор режима: персист + форс на лету — flip роняет кэш резолва
    # стилей, следующий кадр перекрашивается целиком.
    private def self.media_mode_pick(ctx : Context, value : String) : Nil
      return if value == media_mode
      self.media_mode = value
      apply_media_mode(ctx, value)
      ctx.request_repaint
    end

    # ── секция «Состояние»: живые метрики ────────────────────────────
    private def self.state_card(ui : Ui) : Nil
      b = bench
      router = ui.ctx.router?
      card = Card.new(id: "debug_state_card") { |inner|
        info_row(inner, "Real FPS",
          fmt_fps(b.real_fps), divider: true)
        info_row(inner, "CPU FPS",
          b.cpu_fps.try { |n| "#{n}" } || "—", divider: true)
        # фактический MSAA свопчейна (Android: пишется boot-файлом ДО
        # старта — тумблер в «Диагностике» действует после перезапуска)
        {% if flag?(:android) %}
          info_row(inner, "MSAA сейчас",
            "#{bench.sample_count}×", divider: true)
        {% end %}
        route = router.try &.current
        info_row(inner, "Стек роутов", route ? route.to_s : "—")
      }
      card.element_class = "card-list"
      ui.add(card)
    end

    private def self.info_row(ui : Ui, title : String, value : String,
                              divider : Bool = false) : Nil
      ui.list_tile(title, value, id: "debug_info_#{title}",
        divider: divider)
    end

    private def self.fmt_fps(v : Float64?) : String
      v ? "%.1f" % v.not_nil! : "—"
    end

    # ── persistence: UserDirs.config/egui/<name> = "on"/"off ─────────
    # Каталог ленивый: константа при require создавала бы каталог у
    # каждого, кто подключил ядро (включая спеки).
    module Prefs
      def self.dir : String
        @@dir ||= begin
          d = File.join(SystemPorts::UserDirs.config, "egui")
          Dir.mkdir_p(d) rescue nil # read-only fs: значения просто не живут
          d
        end
      end
      @@dir : String? = nil

      def self.flag?(name : String) : Bool
        path = File.join(dir, name)
        File.exists?(path) && File.read(path).strip == "on"
      rescue
        false
      end

      def self.write(name : String, value : Bool) : Nil
        File.write(File.join(dir, name), value ? "on" : "off")
      rescue
        # best effort — диагностика не должна ронять приложение
      end

      # Строковое значение (не флаг): «Режим оформления» хранит
      # auto/mobile/desktop тем же файлом в том же каталоге.
      def self.value?(name : String) : String?
        File.read(File.join(dir, name)).strip
      rescue
        nil
      end

      def self.write(name : String, value : String) : Nil
        File.write(File.join(dir, name), value)
      rescue
        # best effort — диагностика не должна ронять приложение
      end
    end

    # Применить сохранённые флаги один раз (env при заданном значении
    # сильнее файла — как в загрузке приложений раньше).
    private def self.boot_flags : Nil
      return if @@booted
      @@booted = true
      b = bench
      b.hud      = Prefs.flag?("show_fps")      unless ENV.has_key?("EGUI_BENCH")
      b.realfps  = Prefs.flag?("real_fps")      unless ENV.has_key?("EGUI_REAL_FPS")
      b.overlay  = Prefs.flag?("frame_overlay") unless ENV.has_key?("EGUI_FRAME_OVERLAY")
      b.graph    = Prefs.flag?("graph")         unless ENV.has_key?("EGUI_BENCH_GRAPH")
    end

    # .section-title дизайн-системы: подпись над карточкой (текст
    # капсом, как в приложениях).
    class SectionTitle < Label
      def style_class : String?
        "section-title"
      end
    end

    # .note-line: приглушённая заметка под последней карточкой.
    class NoteLine < Label
      def style_class : String?
        "note-line"
      end
    end
  end
end
