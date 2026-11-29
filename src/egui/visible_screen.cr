# VisibleScreen — промежуточный слой между реальным системным экраном
# и приложением. Реальный экран (RawInput#screen_rect) — это вся
# поверхность окна, но на Android поверх приложения лежат системные
# панели: внизу — панель навигационных кнопок, сверху — статус-бар и
# вырез дисплея; они закрывают часть интерфейса. На десктопе поверх
# окна ничего не лежит — весь экран виден целиком и отрисовке ничего
# не мешает. Класс трансформирует оригинальный экран: вычитает
# системные вырезы (SafeArea, их сообщает бэкенд) и отдаёт приложению
# ВИДИМУЮ область (#rect). Всё, что приложение делает с экраном —
# раскладка корневых панелей (Context#available_rect /
# #app_screen_rect), CSS-единицы vw/vh/vmin/vmax, база
# position:fixed, жесты навигации по кромкам — идёт через эту
# абстракцию, а не через сырой screen_rect. Координаты указателя и
# рисования остаются в системе оригинального экрана (инсеты — те же
# координаты, область просто меньше). На десктопе вырезы нулевые и
# #rect равен screen_rect — трансформация ничего не меняет.

class Egui::VisibleScreen
  # Оригинальный системный экран (в точках) — как его сообщил бэкенд.
  getter screen_rect : Rect

  # Системные панели, закрывающие экран (нулевые на десктопе):
  # навбар/статус-бар/вырез. Сообщает бэкенд через RawInput#safe_area.
  getter insets : SafeArea

  def initialize(@screen_rect : Rect, @insets : SafeArea)
  end

  # ВИДИМАЯ область — оригинальный экран минус вырезы. Нулевые
  # insets возвращают экран как есть (десктоп), поэтому отдельного
  # флага «ничего не закрыто» нет: сравнивай #rect с #screen_rect.
  def rect : Rect
    return screen_rect if insets.zero?
    Rect.new(
      Pos2.new(screen_rect.min.x + insets.left,
        screen_rect.min.y + insets.top),
      Pos2.new(screen_rect.max.x - insets.right,
        screen_rect.max.y - insets.bottom))
  end

  def size : Vec2
    rect.size
  end

  def width : Float64
    rect.width
  end

  def height : Float64
    rect.height
  end

  # Есть ли поверх экрана системные панели (Android), или он виден
  # целиком (десктоп).
  def covered? : Bool
    !insets.zero?
  end

  def to_s(io : IO) : Nil
    io << "#<VisibleScreen screen=" << screen_rect
    io << " insets=" << insets << ">"
  end
end
