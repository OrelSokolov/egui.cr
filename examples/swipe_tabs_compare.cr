# egui-cr swipe tabs compare — сверка 50/50 мобильных свайп-вкладок:
# один и тот же экран дважды. Слева — движок egui.cr: exml-разметка
# assets/swipe_tabs.exml + ecss-стили assets/swipe_tabs.ecss, весь
# словарь фреймворковый (tabs/pager/pane — src/egui/exml_mobile.cr,
# карточки — HTML-словарь webview_compare_components/html_tags.cr),
# кастомных виджетов нет. Справа — настоящий WKWebView (драйвер
# "egui/driver/webview") с ЧИСТЫМ html + css, ноль JS: свайп —
# нативный scroll-snap, ползунок вкладок — scroll-driven animation
# (animation-timeline), клик по вкладке — обычный якорь.
#
# Обе половины интерактивны. Слева тяните мышью (Sense.drag пейджера)
# и кликайте вкладки; справа — трекпад двумя пальцами или shift+колесо
# (WebKit не скроллит div обычным перетаскиванием мыши) и клики по
# якорям. Состояние: слот "tab" в Runtime — вкладка и пейджер пишут в
# него и читают из него каждый кадр, клик и свайп взаимно синхронны;
# HTML-твин — фрагменты #p0/#p1/#p2.
#
# Половины стартуют 50/50 (перетаскивайте разделитель, как в
# examples/webview_compare.cr). Правка .exml/.ecss видна живьём.

require "../src/egui/driver_selector"
require "../src/egui/driver/webview"
require "../src/egui/exml_mobile"
require "./webview_compare_components/html_tags"

# Полужирные лица (вес >= 600) для заголовков карточек — без этого
# ecss font_weight: 600 тихо рисует обычный кегль (см.
# webview_compare.cr: движок не эмулирует вес).
Egui::Driver::Sokol.install_bundled_fonts

# Документ правой половины: тот же экран, что
# assets/swipe_tabs.exml, стилями на настоящем CSS. Держите
# синхронно с exml/ecss-твинами (классы и размеры совпадают).
DEMO_HTML = <<-HTML
  <!DOCTYPE html>
  <html>
  <head>
  <meta charset="utf-8">
  <style>
    html, body { height: 100%; }
    body {
      margin: 0;
      display: flex; flex-direction: column;
      font: 15px -apple-system, system-ui, sans-serif;
      background: #f2f2f7; color: #1c1c1e;
      timeline-scope: --pager;   /* таймлайн прокрутки виден и в шапке */
    }
    .tabs {
      position: relative;
      display: grid; grid-template-columns: repeat(3, 1fr);
      background: #fff; border-bottom: 1px solid #e5e5ea;
      flex: none;
    }
    .tabs a {
      text-align: center; padding: 12px 0 13px;
      font-size: 15px; color: #8e8e93; text-decoration: none;
    }
    .glow {
      position: absolute; left: 0; bottom: 0;
      width: calc(100% / 3); height: 3px;
      background: #3478f6; border-radius: 3px 3px 0 0;
      animation: slide linear both;
      animation-timeline: --pager;  /* едет вместе с прокруткой, без JS */
    }
    @keyframes slide { to { translate: 200% 0; } }
    .pager {
      flex: 1;
      display: flex;
      overflow-x: auto;
      scroll-timeline: --pager inline;
      scroll-snap-type: x mandatory;
      scroll-behavior: smooth;      /* клик по вкладке листает плавно */
      overscroll-behavior-x: contain;
      scrollbar-width: none;
    }
    .pager::-webkit-scrollbar { display: none; }
    .pager > section {
      flex: 0 0 100%;
      scroll-snap-align: start;
      padding: 16px;
      display: grid; gap: 12px; align-content: start;
    }
    .card {
      background: #fff; border-radius: 10px; padding: 14px;
      box-shadow: 0 1px 3px rgba(0,0,0,.15);
    }
    .card h3 { margin: 0 0 4px; font-size: 17px; font-weight: 600; }
    .card p  { margin: 0; font-size: 14px; color: #555; }
  </style>
  </head>
  <body>
    <nav class="tabs">
      <a href="#p0">Лента</a><a href="#p1">Поиск</a><a href="#p2">Профиль</a>
      <span class="glow"></span>
    </nav>
    <div class="pager">
      <section id="p0">
        <div class="card">
          <h3>Свайп работает</h3>
          <p>Тяните страницу влево или вправо — она доводится до соседней вкладки. Никакого JS: momentum и snap даёт сам скролл контейнера.</p>
        </div>
        <div class="card">
          <h3>Вкладки — якоря</h3>
          <p>Нажмите «Поиск» или «Профиль» — прокрутка плавно уедет к нужной секции (scroll-behavior: smooth).</p>
        </div>
      </section>
      <section id="p1">
        <div class="card">
          <h3>Ползунок без JS</h3>
          <p>Синяя полоса под вкладками едет сама: это scroll-driven animation, привязанная к позиции прокрутки (animation-timeline).</p>
        </div>
        <div class="card">
          <h3>50 / 50</h3>
          <p>Слева тот же экран рисует egui.cr: exml-разметка + ecss-стили. Жесты и клики работают в обеих половинах.</p>
        </div>
      </section>
      <section id="p2">
        <div class="card">
          <h3>Никакого JS</h3>
          <p>scroll-snap-type: x mandatory + scroll-timeline — вся механика. Без поддержки таймлайнов свайп остаётся, ползунок — нет.</p>
        </div>
        <div class="card">
          <h3>egui.cr</h3>
          <p>Тот же экран декларативно: tabbar + pager из exml, состояние — слот tab. Справа — чистый CSS.</p>
        </div>
      </section>
    </div>
  </body>
  </html>
HTML

class SwipeTabsCompareApp < Egui::App
  @exml : Egui::Exml::Document
  @renderer = Egui::Exml::Renderer.new
  @rt = Egui::Exml::Runtime.new
  @ecss : Egui::Ecss::Session? = nil
  @backend : Egui::WebView::Backend
  @loaded_demo = false

  def self.asset_path(name : String) : String
    root = File.dirname(__DIR__) # examples/ → корень проекта
    path = File.join(root, "assets", name)
    raise "assets/#{name} not found" unless File.exists?(path)
    path
  end

  def initialize
    super # App#initialize owns the Context
    @exml = Egui::Exml::Document.load(self.class.asset_path("swipe_tabs.exml"))
    # Словарь разметки: div/h3/p — HtmlTags (как в webview_compare),
    # tabs/pager/pane — фреймворковый мобильный словарь exml_mobile.
    # Кастомных виджетов у примера больше нет: экран — чистые exml+ecss.
    HtmlTags.install(@renderer)
    # Создаётся при строительстве приложения — сам WKWebView
    # подключается лениво, на первом кадре (контракт шима).
    @backend = Egui::WebView::Native.new
    # Слот выделенной вкладки — семя до первого кадра (вкладка и
    # пейджер синхронизируются через него каждый кадр).
    @rt.floats["tab"] = 0.0
  end

  def update(ctx : Egui::Context) : Nil
    unless @ecss
      ctx.theme = Egui::Theme.light
      # Мобильный экран: панель без рамки (HTML body { margin: 0 }), фон
      # #f2f2f7 — как у страницы справа. item_spacing = 0 — все зазоры
      # задают ecss-маржины карточек (CSS-семантика max/схлопывание),
      # 1 к 1 с gap в HTML.
      ctx.style.spacing.window_padding = Egui::Vec2.new(0.0, 0.0)
      ctx.style.spacing.item_spacing = Egui::Vec2.new(0.0, 0.0)
      @ecss = Egui::Ecss::Session.new(ctx,
        self.class.asset_path("swipe_tabs.ecss"))
    end

    ctx.routes do |r|
      r.page "main/root" do
        # Левая половина: egui.cr-твин — дети страницы exml, от края до
        # края. Ширина: половина окна (сверка стартует 50/50; grip
        # разделителя перераспределяет половины, как в webview_compare).
        ctx.side_panel(:left, id: "egui_side",
                       width: ctx.available_rect.width / 2.0,
                       fill: Egui::Color32.rgb(242, 242, 247)) do |ui|
          @exml.reload_if_changed
          @exml.pages.first?.try &.children.each do |node|
            @renderer.render(node, ui, ctx, @rt)
          end
          # Загрузить документ в браузерную половину один раз — после
          # первого кадра (ленивое подключение окна уже случилось).
          unless @loaded_demo
            @backend.load_html(DEMO_HTML)
            @loaded_demo = true
          end
        end

        # Правая половина: настоящий браузер.
        ctx.central_panel(id: "webview") do |ui|
          ui.webview(@backend)
        end
      end
    end
  end
end

Egui.run(SwipeTabsCompareApp.new,
  title: "egui.cr — swipe tabs compare", width: 900, height: 700)
