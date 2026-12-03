# spaces_arena.cr — порт карусели АФИШИ страницы
# https://mooon.by/spaces/arena (Silver Screen, ТРЦ Arena City):
# свайп-карусель карточек фильмов, 1:1 к сайту. Разметка — assets/
# spaces_arena.exml (данные афиши захардкожены: первые 10 событий
# POST rest.mooon.by/apigateway/events, theaterId 2), стили — assets/
# spaces_arena.ecss.
#
# Оригинал — Swiper FilmsSlider (slidesPerView "auto", spaceBetween
# 30, loop false, grabCursor, стрелки; пагинации на десктопе нет),
# карточки — FilmCard: постер 328×473, чипы возраста/языков, бейдж
# «Премьера», заголовок на градиенте, hover-панель с blur(15px) и
# кнопками «Купить билет»/«Подробнее».
#
# Карусель — на ДВИЖКОВЫХ механизмах (plans/todo/css-parity-scroll.md):
#   * <hscroll snap=360 bars=none> — ScrollArea: драг/инерция/тачпад,
#     scroll-snap-сетка, без баров;
#   * <img fit=cover blur=15> — exml_img.cr + блюр-пайплайн движка
#     (GPU: Dual Kawase-пирамида; CPU-зеркало 9×9 в capybara);
#   * стрелки — host-API ScrollArea.scroll_to (JS-слой сайта, паритет).
# Остальное в приложении (апп-тегов больше НЕТ):
#   * ховер карточек: сенсоры-кнопки s0..s9 дают ref-прямоугольники,
#     приложение хит-тэстит указатель → слоты hov0..hov9 (до Stage 4 —
#     :hover на боксах);
#   * данные афиши и слоты доступности стрелок.
#
# Запуск: rake build:dev[spaces_arena] && ./bin/clones/spaces_arena

{% unless env("EGUI_EMBEDDED") %}
require "../src/egui/driver_selector"
{% end %}

class SpacesArenaApp < Egui::App
  # Геометрия карусели — 1:1 с CSS сайта: FilmCard 330×475
  # (spaceBetween 30 → snap-шаг 360, см. hscroll в разметке).
  STEP    = 360.0
  CARDS   = 10             # слайдов в разметке (s0..s9 / hov0..hov9)

  # Стабильный id ленты — контракт host-API ScrollArea.
  STRIP_ID = Egui::Id.from("strip") # <hscroll id="strip">

  ASSETS = File.join(File.dirname(__DIR__), "assets")

  @exml = Egui::Exml::Document.load(
    File.join(ASSETS, "spaces_arena.exml"))
  @rt = Egui::Exml::Runtime.new
  @renderer = Egui::Exml::Renderer.new
  @ecss : Egui::Ecss::Session? = nil
  @styled = false

  @want_prev = false
  @want_next = false

  def initialize
    super
    @rt.bools["can_prev"] = false
    @rt.bools["can_next"] = true
    CARDS.times { |i| @rt.bools["hov#{i}"] = false }
    @rt.actions["prev"] = -> { @want_prev = true }
    @rt.actions["next"] = -> { @want_next = true }
  end

  def update(ctx : Egui::Context) : Nil
    unless @styled
      @styled = true
      # Тёмная страница сайта: #0f0f0f (LayoutWrapper). Панели без
      # инсетов и промежутков — лента идёт до края окна, все зазоры
      # объявлены в ecss/разметке (gap/margin).
      ctx.style.visuals.panel_fill = Egui::Color32.rgb(15, 15, 15)
      ctx.style.visuals.window_fill = Egui::Color32.rgb(15, 15, 15)
      ctx.style.spacing.window_padding = Egui::Vec2.zero
      ctx.style.spacing.item_spacing = Egui::Vec2.zero
      @ecss = Egui::Ecss::Session.new(ctx,
        File.join(ASSETS, "spaces_arena.ecss"))
    end

    @exml.reload_if_changed
    # Страница скроллится ГОРИЗОНТАЛЬНО: двухпальцевый свайп тачпада
    # должен листать карусель, а не роутер (router.trackpad_swipe —
    # фреймворковый opt-out для горизонтально-скроллящихся страниц).
    ctx.router.try(&.trackpad_swipe = false)

    drive_strip(ctx)
    sync_hover(ctx)
    @renderer.render_routes(ctx, @exml, @rt)
  end

  # ── ховер карточек ─────────────────────────────────────────────
  # Сенсоры s0..s9 — невидимые кнопки в разметке; их ref-прямоугольники
  # (прошлый кадр) накрывают карточки целиком. Хит-тэст по ПРЯМОУГОЛЬНИКУ,
  # а не по response.hovered?: поверх сенсора лежат кнопки hover-панели,
  # и наведение на них не должно гасить панель. Новый кадр приходит с
  # движением мыши — доп. перезапрос не нужен.
  private def sync_hover(ctx : Egui::Context) : Nil
    pos = ctx.input.pointer_pos
    CARDS.times do |i|
      hov = false
      if pos && (resp = @renderer.ref("s#{i}"))
        hov = resp.rect.contains?(pos)
      end
      @rt.bools["hov#{i}"] = hov
    end
  end

  # ── стрелки (JS-слой сайта) ────────────────────────────────────
  # Драг/инерцию/снап ведёт ScrollArea; приложение только перекладывает
  # экшены стрелок в программный скролл (slideNext/slidePrev) и держит
  # слоты доступности (isBeginning/isEnd).
  private def drive_strip(ctx : Egui::Context) : Nil
    if @want_prev || @want_next
      off = Egui::ScrollArea.offset(ctx, STRIP_ID).x
      max = Egui::ScrollArea.max_offset(ctx, STRIP_ID)
      if @want_prev
        @want_prev = false
        Egui::ScrollArea.scroll_to(ctx, STRIP_ID,
          {off - STEP, 0.0}.max)
      end
      if @want_next
        @want_next = false
        Egui::ScrollArea.scroll_to(ctx, STRIP_ID,
          {off + STEP, max}.min)
      end
    end

    off = Egui::ScrollArea.offset(ctx, STRIP_ID).x
    max = Egui::ScrollArea.max_offset(ctx, STRIP_ID)
    @rt.bools["can_prev"] = off > 0.5
    @rt.bools["can_next"] = off < max - 0.5
  end
end

{% unless env("EGUI_EMBEDDED") %}
Egui.run(SpacesArenaApp.new,
  title: "Афиша — mooon.by/spaces/arena (exml)",
  width: 1280, height: 760, inspector: :hidden)
{% end %}
