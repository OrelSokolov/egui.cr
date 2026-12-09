# egui-cr ping-pong — A/B/C демо частоты кадров, «на глаз» без HUD.
#
# Три одинаковых поля друг под другом, в каждом отскакивает от
# стенок один и тот же мяч. Физика ОБЩАЯ и идёт фиксированным
# мастер-шагом 180 Гц (НОК частот 90/60/30): поля сэмплят один и
# тот же поток состояний через 2, 3 и 6 тиков — верхнее поле
# анимация 90 Гц, среднее 60 Гц, нижнее 30 Гц. Замороженная между
# сэмплами позиция — ровно то, что видит глаз от Nfps-анимации,
# вкомпозированной в более быстрое представление. Траектории
# идентичны по построению (поля — прореживание одной и той же
# последовательности состояний), разница только в частоте.
#
# Верхнее поле рисует СВЕЖЕЕ состояние каждый кадр дисплея: на
# 90Гц-экране это честные 90fps, на 60Гц оно упирается в физический
# 60fps (показать 90 на 60Гц-экране нельзя — только на телефоне с
# выставленной высокой развёрткой). Шлейф мяча — история позиций
# (~250 мс у каждого поля): точки реже = кадров меньше; дроп кадров
# виден и как judder мяча у стенок, и как «рваные» промежутки.
#
# Чистый Crystal, без exml: прямой painter — осознанное исключение
# из AGENTS.md (демо — точка опоры для глазомерной оценки
# плавности, по прямому запросу). Мобильный портрет: на телефоне
# окно полноэкранное, на десктопе открывается 390×844.
#
# Запуск:  rake build:dev[pingpong] && ./bin/apps/pingpong
# Телефон: octo deploy example pingpong <device>

require "../src/egui/driver_selector"

class PingPongApp < Egui::App
  BG     = Egui::Color32.rgb(0x10, 0x12, 0x16) # окно
  FIELD  = Egui::Color32.rgb(0x1a, 0x1e, 0x24) # фон поля
  BORDER = Egui::Color32.rgb(0x2b, 0x31, 0x3a) # рамка поля
  BALL   = Egui::Color32.rgb(0xff, 0xcf, 0x5c) # мяч + шлейф

  STEP = 1.0 / 180.0 # мастер-шаг физики (НОК 90/60/30)
  # шлейф каждого поля накрывает ~250 мс реального времени;
  # количество точек пропорционально частоте сэмплов
  TRAIL90 = 22
  TRAIL60 = 15
  TRAIL30 = 7

  @themed = false

  # Общий мяч в координатах поля (0..w × 0..h); инициализация по
  # первому кадру, когда известен размер поля.
  @bx = -1.0
  @by = -1.0
  @vx = 0.0
  @vy = 0.0
  @acc = 0.0    # аккумулятор физики (фиксированный шаг STEP)
  @tick = 0_i64 # счётчик шагов физики

  @hist90 = [] of {Float64, Float64} # каждый 2-й тик (90 Гц)
  @hist60 = [] of {Float64, Float64} # каждый 3-й тик (60 Гц)
  @hist30 = [] of {Float64, Float64} # каждый 6-й тик (30 Гц)
  @pos60 = {0.0, 0.0} # замороженные позиции средн./нижн. полей
  @pos30 = {0.0, 0.0}

  def update(ctx : Egui::Context) : Nil
    theme(ctx) unless @themed
    ctx.request_repaint # анимация живёт без ввода

    ctx.central_panel do |ui|
      ui.painter.clip = ui.clip
      gap = 12.0
      fw = ui.available_width
      fh = {((ui.available_height - 2.0 * gap) / 3.0).floor, 0.0}.max
      rect90 = ui.allocate_space(Egui::Vec2.new(fw, fh))
      rect60 = ui.allocate_space(Egui::Vec2.new(fw, fh))
      rect30 = ui.allocate_space(Egui::Vec2.new(fw, fh))

      r = (fw * 0.045).clamp(8.0, 22.0)
      spawn_ball(fw, fh, r) if @bx < 0.0
      physics(ctx.input.dt, fw, fh, r)

      # верхнее — свежее состояние (упирается в частоту дисплея),
      # среднее и нижнее — замороженные между сэмплами
      draw_field(ui.painter, rect90, @bx, @by, r, @hist90)
      draw_field(ui.painter, rect60, @pos60[0], @pos60[1], r, @hist60)
      draw_field(ui.painter, rect30, @pos30[0], @pos30[1], r, @hist30)
    end
  end

  private def theme(ctx : Egui::Context) : Nil
    Egui::DefaultTheme.build("pingpong", dark: true) do |v|
      v.window_fill = BG
      v.panel_fill = BG
      v.window_stroke = BG
    end.tap { |t| ctx.theme = t }
    @themed = true
  end

  # Старт мяча: скорость ~55% диагонали поля в секунду — быстро
  # настолько, что 30 Гц перестают прощаться глазу, направление
  # фиксированное, чтобы все поля шли по одной траектории.
  private def spawn_ball(w : Float64, h : Float64, r : Float64) : Nil
    return unless w > r * 2.0 && h > r * 2.0
    @bx = w * 0.32
    @by = h * 0.38
    speed = 0.55 * Math.sqrt(w * w + h * h)
    ang = 32.0 * (Math::PI / 180.0)
    @vx = speed * Math.cos(ang)
    @vy = speed * Math.sin(ang)
  end

  # Мастер-шаг STEP с отражением от стенок; после стой-кадра
  # (окно было скрыто) не навёрстывать пропущенное залпом.
  # Тик % 2 == 0 → сэмпл 90Гц-поля, % 3 == 0 → 60Гц, % 6 == 0 → 30Гц
  # (6 делится и на 2, и на 3, так что 30Гц-сэмплы подмножество
  # обоих). Каждый сэмпл пишет позицию в свою историю и обновляет
  # «замороженную» позицию своего поля.
  private def physics(dt : Float64, w : Float64, h : Float64,
                       r : Float64) : Nil
    @acc += dt
    @acc = 0.25 if @acc > 0.25
    while @acc >= STEP
      @acc -= STEP
      @bx += @vx * STEP
      @by += @vy * STEP
      if @bx < r
        @bx = 2.0 * r - @bx
        @vx = @vx.abs
      elsif @bx > w - r
        @bx = 2.0 * (w - r) - @bx
        @vx = -@vx.abs
      end
      if @by < r
        @by = 2.0 * r - @by
        @vy = @vy.abs
      elsif @by > h - r
        @by = 2.0 * (h - r) - @by
        @vy = -@vy.abs
      end
      # страховка после ресайза: отражение могло оставить мяч
      # за пределами сузившегося поля
      @bx = @bx.clamp(r, {w - r, r}.max)
      @by = @by.clamp(r, {h - r, r}.max)

      @tick += 1
      sample(@hist90, 2, TRAIL90, nil)
      sample(@hist60, 3, TRAIL60, ->(p : {Float64, Float64}) { @pos60 = p })
      sample(@hist30, 6, TRAIL30, ->(p : {Float64, Float64}) { @pos30 = p })
    end
  end

  # Записать сэмпл поля: тик кратен `every` → позиция в историю
  # (длина ограничена `cap`) и, для полей с «заморозкой», в их
  # текущую позицию.
  private def sample(hist : Array({Float64, Float64}), every : Int32,
                     cap : Int32,
                     freeze : Proc({Float64, Float64}, Nil)?) : Nil
    return unless @tick % every == 0
    pos = {@bx, @by}
    hist << pos
    hist.shift if hist.size > cap
    freeze.try &.call(pos)
  end

  private def draw_field(p : Egui::Painter, rect : Egui::Rect,
                         x : Float64, y : Float64, r : Float64,
                         hist : Array({Float64, Float64})) : Nil
    p.rect(rect, rounding: 18.0, fill: FIELD,
           stroke_color: BORDER, stroke_width: 1.0)
    ox = rect.min.x
    oy = rect.min.y
    # шлейф: чем старее точка, тем меньше и прозрачнее
    hist.each_with_index do |(hx, hy), i|
      k = (i + 1).to_f64 / hist.size
      alpha = (28 + 140 * k).round.to_u8
      p.circle_filled(Egui::Pos2.new(ox + hx, oy + hy),
        r * (0.35 + 0.55 * k),
        Egui::Color32.new(BALL.r, BALL.g, BALL.b, alpha))
    end
    p.circle_filled(Egui::Pos2.new(ox + x, oy + y), r, BALL)
  end
end

Egui.run(PingPongApp.new,
  title: "egui.cr — ping-pong 90/60/30",
  width: 390, height: 844,
  inspector: :hidden)
