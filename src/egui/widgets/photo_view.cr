# Egui::Widgets::PhotoView — страница ленты просмотрщика: тёмный
# кинозал на всю страницу, снимок вписан по аспекту в центр.
# Порт `Gallery::PhotoView` приложения-оракула ~/gallery/src/widgets.cr
# (репо заморожен).
#
# Превью — офреймовым лоадером движка (ctx.load_image_async),
# ЛЕСТНИЦЕЙ качества: экранный бокс (вписанный по аспекту, device-px)
# приземляется за долю полного декода и держит первый показ; полный
# кадр (nil-бокс) декодируется ЗАРАНЕЕ, фоном — к зуму. Полный кадр
# живёт в ОТДЕЛЬНОМ слоте лоадера (image_loader.cr: два семейства на
# путь) — плиточный 256px-декод не вытесняется. Выход из просмотра
# выгружает полные кадры (app-сторона), плитки не трогая. :loading —
# дуга-спиннер, :failed — фото-глиф (как у плиток сетки).
#
# ЗУМ/МУЛЬТИТАЧ (конвейер движка — multitouch_demo/ImageView):
#  * щипок двух пальцев → Egui::Event.zoom — кадр растёт вокруг
#    фокальной точки; десктоп — пинч трекпада и колесо у курсора;
#  * зумнутый кадр панорамируется пальцем/мышью (drag), на Android —
#    двухпальцевым центроидом (input.scroll);
#  * двойной тап/клик — тумблер 1x ↔ 2,5x вокруг точки тапа, переход
#    АНИМИРОВАННЫЙ (менеджер анимаций движка): цель в Memory-ячейках,
#    показ анимируется к ней; жесты снапят анимацию ретаргетом;
#  * арбитраж с пейджером: драг включается ТОЛЬКО в зуме (без зума
#    драг остаётся пейджеру — свайп листает ленту); посадка второго
#    пальца гасит драг без коммита (Event#cancelled — конвейер движка);
#  * ПРЕДЕЛ зума — max_zoom (конструктор/слот хоста, 1..16): во
#    сколько раз дальше пиксель-в-пиксель; нижняя граница MAX_ZOOM.
# Пан зажат границами: кадр не отрывается от рамки. Состояние зума/
# пана — Memory-ячейки (IdTypeMap, соли ниже), живут на страницу
# пейджера и переживают кадры; текстура полная — зум только
# увеличивает квад, GPU ресемплирует.
class Egui::Widgets::PhotoView
  include Egui::Widget

  # Предел зума: во сколько раз дальше пиксель-в-пиксель можно
  # приблизить кадр. Пересчитывается каждым кадром (zoom_limit:
  # зависит от вписывания конкретного кадра и pixels_per_point);
  # MAX_ZOOM — нижняя граница (8x вписывания): настройка расширяет
  # зум, но никогда не ужимает ниже прежнего. Шаг двойного тапа и
  # длительность его перехода (smoothstep, как SETTLE_TIME пейджера)
  MAX_ZOOM         = 8.0
  DEFAULT_MAX_ZOOM = 4.0
  DOUBLE_TAP_ZOOM  = 2.5
  ANIM_T           = 0.22

  # Memory-соли состояния (зум/пан), как OFFSET_SALT пейджера
  ZOOM_SALT = 0x9E1_u64
  PANX_SALT = 0x9E2_u64
  PANY_SALT = 0x9E3_u64

  # соли анимации (менеджер анимаций движка, тот же контракт, что у
  # OFFSET пейджера: цель в ячейках, показ — анимация к ней)
  ZANIM_SALT = 0x9E4_u64
  XANIM_SALT = 0x9E5_u64
  YANIM_SALT = 0x9E6_u64

  # соли лестницы качества (Memory-ячейки: страница пересоздаётся
  # каждый кадр, инстанс-поля не живут): FULL — полный кадр уже
  # запускался, SHOWN — текстура последней показанной ступени, T0 —
  # метка первого кадра (тайминги ступеней в лог), UPG — бокс уже
  # апгрейдили при поздно построенном превью (см. ui)
  FULL_SALT  = 0x9E7_u64
  SHOWN_SALT = 0x9E8_u64
  T0_SALT    = 0x9E9_u64
  UPG_SALT   = 0x9EA_u64
  NOW0       = Time.instant

  def initialize(@path : String, id : String? = nil,
                 @max_zoom : Float64 = DEFAULT_MAX_ZOOM,
                 @cache_badge : Bool = false)
    @id_name = id
  end

  def style_class : String?
    "photo_view"
  end

  def inspector_label : String?
    @path
  end

  def ui(ui : Egui::Ui) : Egui::Response
    id = resolve_id(ui)
    rect = ui.allocate_at_least(Egui::Vec2.new(ui.available_width,
      {ui.available_height, 1.0}.max))
    # кинозал: тёмный фон на всё тело
    ui.painter.rect(rect, 0.0, Egui::Color32.new(0x0B, 0x0F, 0x1A, 0xFF))
    path = @path
    response : Egui::Response? = nil
    unless path.empty?
      ctx = ui.ctx
      input = ctx.input
      # put превью (офрейм-нить генератора) будит цикл через этот
      # звонок — см. PreviewCache.wake_from: кадр после приземления
      # превью переоценит upg-самолечение, не дожидаясь тапа
      Egui::Widgets::PreviewCache.wake_from(ctx)

      # ── зум/пан: ЦЕЛЬ в Memory-ячейках, показ — анимация к ней ────
      # Жесты ведут цель за пальцем и снапят анимацию (retarget с
      # duration 0); двойной тап ставит цель с ANIM_T — переход
      # мягкий. Страница живёт кадрами — всё в Memory, как пейджер.
      data = ctx.memory.data
      zoom_id = id.child(ZOOM_SALT)
      panx_id = id.child(PANX_SALT)
      pany_id = id.child(PANY_SALT)
      zanim_id = id.child(ZANIM_SALT)
      xanim_id = id.child(XANIM_SALT)
      yanim_id = id.child(YANIM_SALT)
      full_id = id.child(FULL_SALT)
      shown_id = id.child(SHOWN_SALT)
      t0_id = id.child(T0_SALT)
      upg_id = id.child(UPG_SALT)
      ctx.memory.use_id(zoom_id)
      ctx.memory.use_id(panx_id)
      ctx.memory.use_id(pany_id)
      # лестница качества: ячейки тоже каждый кадр — иначе end-frame
      # prune (keep_only(used_ids)) выметает их и лог флудит
      ctx.memory.use_id(full_id)
      ctx.memory.use_id(shown_id)
      ctx.memory.use_id(t0_id)
      ctx.memory.use_id(upg_id)
      zoom_t = data.get_f64(zoom_id, 1.0)
      pan_t = Egui::Vec2.new(data.get_f64(panx_id, 0.0),
                             data.get_f64(pany_id, 0.0))
      zoomed = zoom_t > 1.0

      # драг чувствует ТОЛЬКО зумнутая страница — арбитраж с пейджером
      # (см. комментарий класса): хиттест идёт по прошлой регистрации,
      # так что драг включается кадром раньше пальца. Цель, не показ:
      # страница «захватывается» туда, куда анимация идёт.
      response = ui.interact(rect, id,
        zoomed ? Egui::Sense.click_and_drag : Egui::Sense.click)

      # просмотр грузит качество ЛЕСТНИЦЕЙ (промежуточный шаг —
      # экранный бокс, полный кадр — заранее, фоном):
      #
      #  1) плитка 256px — пинг КАЖДЫЙ кадр (не стареет под TTL),
      #     её текстура — первый фолбек, пока летит бокс;
      #  2) экранный бокс (бокс-слот лоадера — апгрейд плиточного):
      #     device-px (×ppp), вписанный по аспекту — аспект берём из
      #     уже готового слота пути; пока слотов нет, бокс = страница
      #     целиком. Приземляется за долю полного декода;
      #  3) полный кадр (nil-бокс, СВОЙ слот лоадера) — submit только
      #     когда бокс уже не :loading: не отбирает CPU у боксового
      #     декода, а к зуму готов заранее.
      tile = ctx.load_image_async(path, GalleryGrid::THUMB_MAX,
        GalleryGrid::THUMB_MAX)

      page_w = (rect.width * ctx.pixels_per_point).ceil.to_i32
      page_h = (rect.height * ctx.pixels_per_point).ceil.to_i32
      if (fit = ctx.async_image_size(path)) && fit.x > 0.0 && fit.y > 0.0
        aspect = fit.x / fit.y
        bw = {page_w, (page_h * aspect).round.to_i32}.min
        bh = (bw.to_f / aspect).round.to_i32
      else
        bw = page_w
        bh = page_h
      end
      box_tex = ctx.load_image_async(path, bw, bh)

      # САМОЛЕЧЕНИЕ промаха по свежепостроенному превью: бокс-слот
      # лоадера запомнил ПЕРВЫЙ исход — на холодном кэше это системная
      # миниатюра — и тот же бокс больше не перезапрашивает, хотя
      # превью уже лежит на диске (кэш PreviewCache). Если
      # текстура бокса мельче запрошенного класса, а превью в кэше
      # есть — ОДИН раз за страницу просим бокс крупнее: перезапуск
      # джобы апгрейдит слот до экранного качества.
      # ТОЛЬКО по :ready-боксу (иначе двойная джоба на открытие);
      # бокс перезапускается ТОЛЬКО строго большей ПЛОЩАДЮ
      # (submit_box / box_larger? — меньший спрос молча глотается):
      # записанный в слоте спрос холодного открытия — бокс ВСЕЙ
      # СТРАНИЦЫ (аспект был неизвестен), и аспект-корректный bw+64
      # его МЕЛЬЧЕ — джоба не стартует, upg_id=1 запирает повтор
      # навсегда. Страница всегда ≥ любого спроса этой лестницы →
      # страница+64 строго крупнее каждого.
      if (bsz = ctx.async_image_size(path, bw, bh)) &&
         (bsz.x < bw.to_f || bsz.y < bh.to_f) &&
         data.get_int(upg_id) == 0 &&
         ctx.async_image_state(path, bw, bh) == :ready &&
         Egui::Widgets::PreviewCache.cached?(path)
        data.set_int(upg_id, 1)
        box_tex = ctx.load_image_async(path, page_w + 64, page_h + 64)
      end

      # Полный кадр — только по зуму (zoom_t > 1, цель жеста): на
      # вписанном показе экранного качества бокса достаточно (как
      # нативные галереи: полный кадр декодируется к зуму, не к
      # открытию). Зум — реальный сигнал «нужны пиксели»: submit по
      # жесту; к дожатию щипка кадр готов, пан идёт по боксу.
      # Вышли из зума — кадр остаётся; выгрузка — app-стороной.
      full_tex = 0_u64
      if (zoom_t > 1.0 || data.get_int(full_id) > 0) &&
         (ctx.async_image_state(path, bw, bh) != :loading ||
          data.get_int(full_id) > 0)
        if data.get_int(full_id) == 0
          Egui::Log.yellow("photo full submit: #{File.basename(path)}")
        end
        full_tex = ctx.load_image_async(path)
        data.set_int(full_id, 1)
      end
      tex = full_tex
      tex = box_tex if tex.zero?
      tex = tile if tex.zero?
      # ловец моргания: текстура была → исчезла (кадр без текстуры)
      Egui::Widgets::ImgProf.track_blank("photo", path, tex,
        ctx.async_image_state(path, bw, bh))
      sz = ctx.async_image_size(path)

      # смена показанной ступени — строка в лог: видно, когда
      # прилетел бокс, когда полный кадр — тайминги первой отрисовки
      # каждого качества. Состояние — Memory-ячейки (страница
      # пересоздаётся каждый кадр, инстанс-поля не живут)
      if tex > 0 && tex.to_f64 != data.get_f64(shown_id)
        data.set_f64(shown_id, tex.to_f64)
        t0 = data.get_f64(t0_id)
        now = (Time.instant - NOW0).total_nanoseconds.to_f64
        if t0 <= 0.0
          t0 = now
          data.set_f64(t0_id, t0)
        end
        el = (now - t0) / 1_000_000.0
        tier = tex == full_tex ? "полный кадр" :
               tex == box_tex ? "экранный бокс" : "плитка 256"
        Egui::Log.yellow("photo ladder: #{File.basename(path)} #{tier} " \
             "#{sz ? "#{sz.x.to_i}x#{sz.y.to_i}" : "?"} +#{el.round(1)}ms")
        # бокс приземлился — фотку смотрят: греем экранный превью в
        # дисковый LRU хоста (один раз на фото, офреймово; соседние
        # страницы пейджера — тем же путём, свайп потом летает из кэша)
        Egui::Widgets::PreviewCache.generate(path) if tex == box_tex
      end

      # показ по умолчанию — цель (нет аспекта / EGUI_NOANIMATIONS)
      zoom = zoom_t
      pan = pan_t

      # ── жесты: пан, щипок/колесо, двойной тап — меняют ЦЕЛЬ ─────────
      # Всем нужен аспект (пан-зажим/фокальная математика) — пока кадр
      # летит, жесты пропускаются; приземлится — применятся с нуля.
      if sz && sz.x > 0.0 && sz.y > 0.0
        anim_t = 0.0 # жест = палец: показ снапится к цели

        # предел зума этим кадром (см. zoom_limit): «пиксель-в-пиксель
        # × max_zoom», но не ниже MAX_ZOOM
        zmax = zoom_limit(rect, sz, ctx.pixels_per_point)

        # пан: палец/мышь по зумнутому кадру
        if zoomed && response.dragged?
          pan_t = clamp_pan(pan_t + response.drag_delta, zoom_t, rect, sz)
        end

        # зум: щипок (Event.zoom) вокруг центроида; десктоп-колесо —
        # тот же зум у курсора (ImageView). На Android input.scroll —
        # двухпальцевый пан, НЕ зум (обработан ниже).
        factor = input.zoom_delta
        {% unless flag?(:android) || flag?(:ios) %}
          factor *= 1.1 ** (-input.scroll.y) unless input.scroll.y.zero?
        {% end %}
        focal = {% if flag?(:android) || flag?(:ios) %}
          input.zoom_pos
        {% else %}
          input.zoom_pos || input.pointer_pos
        {% end %}
        if factor != 1.0 && (f = focal) && rect.contains?(f)
          zoom_t, pan_t = zoom_at(zoom_t, pan_t, factor, f, rect, sz, zmax)
        end

        # Android: двухпальцевый пан зумнутого кадра (центроид щипка
        # движок переизлучает как scroll, в точках)
        {% if flag?(:android) %}
          if zoomed && input.scroll != Egui::Vec2.zero &&
             (p = input.pointer_pos) && rect.contains?(p)
            pan_t = clamp_pan(pan_t + input.scroll, zoom_t, rect, sz)
          end
        {% end %}

        # двойной тап/клик: 1x → 2,5x вокруг точки, из зума — сброс.
        # Тап — не палец: переход к цели мягкий (ANIM_T)
        if response.double_clicked? || response.triple_clicked?
          if zoomed
            zoom_t = 1.0
            pan_t = Egui::Vec2.zero
          elsif (f = input.pointer_pos) && rect.contains?(f)
            zoom_t, pan_t = zoom_at(zoom_t, pan_t, DOUBLE_TAP_ZOOM, f,
                                    rect, sz, zmax)
          end
          anim_t = ANIM_T
        end

        ctx.request_repaint if response.dragged? || factor != 1.0 ||
                                response.double_clicked? ||
                                response.triple_clicked?
        data.set_f64(zoom_id, zoom_t)
        data.set_f64(panx_id, pan_t.x)
        data.set_f64(pany_id, pan_t.y)

        # показ: анимация к цели. Ретаргет с anim_t=0 снапит (палец),
        # с ANIM_T — ease от текущего значения; покой (цель та же)
        # продолжает лететь. running? сам качает кадры до приземления
        # (animate_value_with_time).
        zoom = ctx.animate_value_with_time(zanim_id, zoom_t, anim_t)
        pan = clamp_pan(
          Egui::Vec2.new(
            ctx.animate_value_with_time(xanim_id, pan_t.x, anim_t),
            ctx.animate_value_with_time(yanim_id, pan_t.y, anim_t)),
          zoom, rect, sz)
      end

      if tex > 0 && sz
        # вписать с сохранением пропорций, по центру (как плитка);
        # зум растит квад вокруг центра+пана. Клип — ПЕРЕСЕЧЕНИЕ рамки
        # страницы с ambient-клипом (вьюпорт пейджера): во время свайпа
        # страница транслируется за вьюпорт, и клип «только rect» пустил
        # бы кадр поверх шапки/скраб-полосы; пересечение держит его в
        # кинозале
        k = {rect.width / sz.x, rect.height / sz.y}.min
        w = sz.x * k * zoom
        h = sz.y * k * zoom
        img = Egui::Rect.from_min_size(
          Egui::Pos2.new(rect.center.x - w / 2.0 + pan.x,
                         rect.center.y - h / 2.0 + pan.y),
          Egui::Vec2.new(w, h))
        painter = ui.painter
        saved = painter.clip
        painter.clip = saved.intersect(rect)
        painter.image(img, tex,
          tint: Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xFF))
        # бейдж «в кэше»: заказывается конструктором (cache_badge:),
        # спрашивает стандартный кэш PreviewCache; привязан к углу
        # квада при
        # 1x (зум растит квад вокруг центра — угол уплывает; при зуме
        # бейдж скрываем, чтобы не ехал по фото)
        if @cache_badge && zoom <= 1.01 &&
           Egui::Widgets::PreviewCache.cached?(path)
          badge = Egui::Rect.from_min_size(
            Egui::Pos2.new(img.min.x + 10.0, img.max.y - 34.0),
            Egui::Vec2.new(24.0, 24.0))
          ui.painter.rect(Egui::Rect.from_min_size(
            Egui::Pos2.new(badge.min.x - 4.0, badge.min.y - 4.0),
            Egui::Vec2.new(32.0, 32.0)), 7.0,
            Egui::Color32.new(0x00, 0x00, 0x00, 0x66))
          Icons.draw(ui, :cache, badge,
            Egui::Color32.new(0xFF, 0xFF, 0xFF, 0xE6))
        end
        painter.clip = saved
      elsif ctx.async_image_state(path) == :loading
        # декод летит в пуле: дуга-спиннер 3 об/с, пока летят джобы —
        # кадры качает repaint
        tau = 2.0 * Math::PI
        angle = (ctx.input.time * tau / 3.0) % tau
        ui.painter.arc(rect.center, 22.0, angle, angle + tau * 0.3, 3.0,
          Egui::Color32.rgb(0xEE, 0xF2, 0xFF))
        ctx.request_repaint
      else
        Icons.draw(ui, :image,
          Egui::Rect.from_min_size(
            Egui::Pos2.new(rect.center.x - 16.0, rect.center.y - 16.0),
            Egui::Vec2.new(32.0, 32.0)),
          Egui::Color32.rgb(0x9C, 0xA3, 0xAF))
      end
    end
    # пустой путь (строка без path): пассивный ответ, как фолбэк AppBar
    response || Egui::Response.new(ui.ctx, id, rect, Egui::Sense.none,
      false, false, 0, false, false, false, false, false, Egui::Vec2.zero)
  end

  # Зум вокруг фокальной точки: точка под пальцем остаётся на месте
  # (математика ImageView: rel — фокус в координатах вписанного кадра).
  # 1x — нижняя граница: щипок наружу прижимает кадр обратно в центр.
  # Верхняя — limit (zoom_limit).
  private def zoom_at(zoom : Float64, pan : Egui::Vec2, factor : Float64,
                      f : Egui::Pos2, rect : Egui::Rect,
                      sz : Egui::Vec2, limit : Float64) : {Float64, Egui::Vec2}
    new_zoom = (zoom * factor).clamp(1.0, limit)
    applied = new_zoom / zoom
    rel = (f - rect.center) - pan
    new_pan = (f - rect.center) - rel * applied
    {new_zoom, clamp_pan(new_pan, new_zoom, rect, sz)}
  end

  # Предел зума для конкретного кадра: «пиксель-в-пиксель × max_zoom» —
  # во столько device-пикселей растягивается тексель в пределе. Вписанный
  # кадр имеет масштаб k точек на тексель (×ppp — device-px), зум
  # отсчитывается от вписывания, значит пиксель-в-пиксель — zoom, при
  # котором k*zoom*ppp = 1. Дальше — max_zoom; ниже MAX_ZOOM не
  # опускаемся: настройка расширяет прежний предел, но не ужимает.
  private def zoom_limit(rect : Egui::Rect, sz : Egui::Vec2,
                         ppp : Float64) : Float64
    k = {rect.width / sz.x, rect.height / sz.y}.min
    pixel_perfect = 1.0 / (k * ppp)
    {pixel_perfect * @max_zoom, MAX_ZOOM}.max
  end

  # Пан-зажим: зумнутый кадр не отрывается от рамки — пока кадр больше
  # окна по оси, центр гуляет не дальше (кадр-окно)/2; меньше — ось
  # центрирована (0).
  private def clamp_pan(pan : Egui::Vec2, zoom : Float64,
                        rect : Egui::Rect, sz : Egui::Vec2) : Egui::Vec2
    return Egui::Vec2.zero if zoom <= 1.0
    k = {rect.width / sz.x, rect.height / sz.y}.min
    lim_x = (sz.x * k * zoom - rect.width) / 2.0
    lim_y = (sz.y * k * zoom - rect.height) / 2.0
    Egui::Vec2.new(
      lim_x <= 0.0 ? 0.0 : pan.x.clamp(-lim_x, lim_x),
      lim_y <= 0.0 ? 0.0 : pan.y.clamp(-lim_y, lim_y))
  end
end

# Egui::Widgets::VideoStub — заглушка видео-страницы ленты просмотра:
# тёмный кинозал + глиф-плёнка. Рисуется, пока видео-слой (M4-T10) не
# назначил фабрику Egui::Widgets.add_video_page; набор без FFmpeg
# честно показывает «видео есть, плеер не подключён».
class Egui::Widgets::VideoStub
  include Egui::Widget

  def initialize(@path : String, id : String? = nil)
    @id_name = id
  end

  def style_class : String?
    "photo_view"
  end

  def inspector_label : String?
    @path
  end

  def ui(ui : Egui::Ui) : Egui::Response
    id = resolve_id(ui)
    rect = ui.allocate_at_least(Egui::Vec2.new(ui.available_width,
      {ui.available_height, 1.0}.max))
    ui.painter.rect(rect, 0.0, Egui::Color32.new(0x0B, 0x0F, 0x1A, 0xFF))
    Icons.draw(ui, :film,
      Egui::Rect.from_min_size(
        Egui::Pos2.new(rect.center.x - 16.0, rect.center.y - 16.0),
        Egui::Vec2.new(32.0, 32.0)),
      Egui::Color32.rgb(0x9C, 0xA3, 0xAF))
    ui.interact(rect, id, Egui::Sense.none)
  end
end
