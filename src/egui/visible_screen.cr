# VisibleScreen — промежуточный слой между реальным системным экраном
# и приложением. Реальный экран (RawInput#screen_rect) — это вся
# поверхность окна, но поверх приложения могут лежать чужие зоны:
#
#   * системные панели (Android): внизу — панель навигационных кнопок,
#     сверху — статус-бар и вырез дисплея; их сообщает бэкенд
#     (RawInput#safe_area, инсеты #insets). На десктопе вырезы нулевые;
#   * debug-хром движка — открытые панели runtime-инспектора (правая
#     колонка / нижняя полоса, BaseInspector). Как и Chrome DevTools, они
#     стоят РЯДОМ со страницей, а не поверх неё: экран, в котором живёт
#     приложение, — окно минус панель (#chrome, синхронизирует
#     Context#pump_inspectors по факту выкушенного #available_rect).
#
# Класс трансформирует оригинальный экран в ДВЕ зоны:
#
#   * #window_rect — окно минус системные вырезы: зона, из которой
#     панели инспектора кусают своё место и в которой ограничиваются
#     их собственные попапы/меню (Context#with_chrome_screen);
#   * #rect — ВИДИМЫЙ экран приложения: #window_rect минус #chrome.
#     Всё, что приложение делает с экраном — раскладка корневых панелей
#     (Context#available_rect / #app_screen_rect), CSS-единицы vw/vh/
#     vmin/vmax, база position:fixed/absolute, ограничение попапов,
#     меню и тултипов, жесты навигации по кромкам — идёт через эту
#     абстракцию, а не через сырой screen_rect. Поэтому попап, открытый
#     из приложения при открытом инспекторе, раскрывается ВНУТРИ зоны
#     приложения и не уезжает под панель.
#
# Координаты указателя и рисования остаются в системе оригинального
# экрана (инсеты — те же координаты, область просто меньше). На
# десктопе без инспектора и вырезы, и хром нулевые — #rect равен
# screen_rect, трансформация ничего не меняет.

class Egui::VisibleScreen
  # Оригинальный системный экран (в точках) — как его сообщил бэкенд.
  getter screen_rect : Rect

  # Системные панели, закрывающие экран (нулевые на десктопе):
  # навбар/статус-бар/вырез. Сообщает бэкенд через RawInput#safe_area.
  getter insets : SafeArea

  # Панели runtime-инспектора вдоль кромок окна (нулевые без
  # инспектора): right — ширина правой колонки, bottom — высота нижней
  # полосы. Не часть RawInput — это хром самого движка.
  getter chrome : SafeArea

  def initialize(@screen_rect : Rect, @insets : SafeArea,
                 @chrome : SafeArea = SafeArea.zero)
  end

  # ОКНО минус системные вырезы — зона целиком, включая панели
  # инспектора. Нулевые insets возвращают экран как есть.
  def window_rect : Rect
    return screen_rect if insets.zero?
    Rect.new(
      Pos2.new(screen_rect.min.x + insets.left,
        screen_rect.min.y + insets.top),
      Pos2.new(screen_rect.max.x - insets.right,
        screen_rect.max.y - insets.bottom))
  end

  # ВИДИМЫЙ экран приложения — #window_rect минус панели инспектора.
  # Сравнивай с #window_rect, чтобы узнать, открыт ли хром (#chrome?).
  def rect : Rect
    r = window_rect
    return r if chrome.zero?
    Rect.new(
      Pos2.new(r.min.x + chrome.left, r.min.y + chrome.top),
      Pos2.new(r.max.x - chrome.right, r.max.y - chrome.bottom))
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

  # Открыта ли панель инспектора (приложение видит не всё окно).
  def chrome? : Bool
    !chrome.zero?
  end

  # Та же трансформация с другим хромом (self, если он не менялся).
  def with_chrome(chrome : SafeArea) : VisibleScreen
    return self if chrome == @chrome
    VisibleScreen.new(screen_rect, insets, chrome)
  end

  def to_s(io : IO) : Nil
    io << "#<VisibleScreen screen=" << screen_rect
    io << " insets=" << insets << " chrome=" << chrome << ">"
  end
end
