# Иконный словарь gallery-виджетов (Egui::Widgets::Icons) — порт
# `Gallery::Icons` приложения-оракула ~/gallery/src/widgets.cr.
# exml-имя → файл Lucide: `Egui::Icon.from_file` встраивает SVG на
# этапе компиляции (в бинарь попадают только реально используемые
# имена). Словарь нужен самим виджетам набора (плитка/просмотр/
# селекторы) и icon-атрибутам тегов exml_gallery (icon="filter" у
# selectboxbutton); приложения могут пользоваться им же. Незнакомое
# имя — фолбэк на базовый набор Egui::Icons (painter-примитивы).
module Egui::Widgets::Icons
  # exml-имя (подчёркивания, как в from_file) → файл Lucide.
  LUCIDE = {
    # базовый словарь exml_mobile (Egui::Icons::NAMES)
    "check" => :check, "close" => :x,
    "left" => :chevron_left, "right" => :chevron_right,
    "up" => :arrow_up, "down" => :arrow_down,
    "plus" => :plus, "minus" => :minus,
    "copy" => :copy, "paste" => :clipboard,
    "trash" => :trash, "download" => :download,
    "bluetooth" => :bluetooth, "wifi" => :wifi,
    "monitor" => :monitor,
    # словарь QS (макеты): refresh, settings, file, folder, image,
    # chart, search, key, wifi_off, send + платформы устройств.
    "refresh" => :refresh_cw, "settings" => :settings,
    "wifi_off" => :wifi_off, "search" => :search,
    "file" => :file, "folder" => :folder,
    "image" => :image, "chart" => :chart_column,
    "key" => :key, "send" => :arrow_up_right,
    "receive" => :arrow_down_left,
    "speedometer" => :gauge,
    "external" => :external_link,
    "smartphone" => :smartphone, "tv" => :tv,
    # «О фото»: кнопка в шапке просмотра и строки свойств
    "info" => :info, "clock" => :clock,
    # направления синхронизации, шеврон строки, сортировка
    "arrow_up" => :arrow_up, "arrow_down" => :arrow_down,
    "arrow_up_down" => :arrow_up_down, "sync" => :arrow_up_down,
    "chevron" => :chevron_right,
    # видео: play/pause панели просмотрщика, глиф плитки/заглушки;
    # громкость (volume-2 — звук есть, volume-x — выключен)
    "play" => :play, "pause" => :pause, "film" => :film,
    "volume" => :volume_2, "volume_off" => :volume_x,
    # selectboxbutton — кнопка-фильтр над сеткой (lucide filter → funnel)
    "filter" => :funnel,
    # кэш-оверлей: бейдж на плитке/просмотре для фото с готовым
    # экранным превью (заказывается колонкой строки, см. GridBadge)
    "cache" => :database_check,
    # типичные бейджи плитки (sync-статусы и пр.) — реестр GridBadge
    "cloud" => :cloud, "cloud_off" => :cloud_off,
    "cloud_check" => :cloud_check, "cloud_sync" => :cloud_sync,
    # «хэш посчитан» (# в левом верхнем углу) — quick-sync
    "hash" => :hash,
  }

  # Symbol словаря → отрисовщик; таблица генерируется на этапе
  # компиляции, каждое имя файла уже проверено макросом from_file.
  DRAW = {} of Symbol => Proc(Egui::Ui, Egui::Rect, Egui::Color32, Nil)
  {% for name, file in LUCIDE %}
    DRAW[:{{ name.id }}] = ->(ui : Egui::Ui, rect : Egui::Rect,
                              color : Egui::Color32) do
      Egui::Icon.from_file(:lucide, {{ file }}, tint: color).paint(ui, rect)
    end
  {% end %}

  # exml-имя → Symbol словаря (для attr-парсеров ниже).
  BY_NAME = {} of String => Symbol
  {% for name, file in LUCIDE %}
    BY_NAME[{{ name }}] = :{{ name.id }}
  {% end %}

  # Symbol имени → тонированный Svg (Egui::Button#icon рисует его
  # слева от текста). from_file — макрос и требует литеральное имя
  # файла на месте вызова, поэтому фабрики генерируются тем же
  # макроциклом, что и DRAW; кэш самих Svg — внутри Icon.cached.
  SVG = {} of Symbol => Proc(Egui::Color32, Egui::Svg)
  {% for name, file in LUCIDE %}
    SVG[:{{ name.id }}] = ->(tint : Egui::Color32) do
      Egui::Icon.from_file(:lucide, {{ file }}, tint: tint)
    end
  {% end %}

  # Svg по имени словаря; nil, когда имени в словаре нет.
  def self.svg(name : Symbol, tint : Egui::Color32) : Egui::Svg?
    SVG[name]?.try(&.call(tint))
  end

  # Отрисовка иконки в rect: Svg#paint вписывает её с сохранением
  # пропорций (stroke-weight масштабируется вместе с размером).
  # Незнакомое имя — фолбэк на базовый набор egui (Egui::Icons).
  def self.draw(ui : Egui::Ui, name : Symbol, rect : Egui::Rect,
                color : Egui::Color32) : Nil
    if fn = DRAW[name]?
      fn.call(ui, rect, color)
    else
      Egui::Icons.draw(ui.painter, name, rect, color)
    end
  end

  # Разбор icon-атрибута exml по словарю — аналог
  # Egui::ExmlMobile.attr_icon (warn-once + фолбэк), валидация по
  # LUCIDE, а не по базовым 15 именам.
  def self.attr(node : Egui::Exml::Node, rt : Egui::Exml::Runtime,
                key : String, fallback : Symbol = :close) : Symbol
    name = Egui::ExmlMobile.attr_s(node, rt, key)
    return fallback unless name
    BY_NAME[name]? || begin
      Egui::ExmlMobile.warn_once("widgets-icon:#{name}",
        "unknown icon \"#{name}\" — Egui::Widgets::Icons::LUCIDE has " \
        "#{BY_NAME.keys.join(", ")}")
      fallback
    end
  end

  # Opt-вариант attr: nil, когда атрибута нет.
  def self.attr?(node : Egui::Exml::Node, rt : Egui::Exml::Runtime,
                key : String) : Symbol?
    Egui::ExmlMobile.attr_s(node, rt, key) ? attr(node, rt, key) : nil
  end
end
