#!/usr/bin/env ruby
# frozen_string_literal: true

# Конфиг мокапов ЭТОГО проекта для генератора egui.cr/tools/screens/gen.rb
# (`octo screens gen`). Здесь только данные — машинерия во фреймворке.
#
#   APP_NAME        имя приложения в оформлении витрины (templates/*.erb)
#   APP_ABOUT       абзац-описание проекта на витрине (index.html.erb)
#   ROOT_SCREEN_ID  корневой экран (плитка на витрине подсвечена рамкой)
#   SCREENS         метаданные экранов: id ↔ partials/<id>.html.erb
#                   (states ↔ partials/<id>.<state>.html.erb)
#   ICONS           набор инлайновых SVG-иконок: icon('back') в партиалах
#   APP_LOGO        SVG-логотип: app_logo(64) в партиалах
#
# Опционально можно перекрыть STATE_LABELS (подписи состояний витрины)
# и DEVICE_TYPES (типы устройств витрины) — дефолты в gen.rb фреймворка.

APP_NAME = 'App'
APP_ABOUT = 'Пример экрана: шапка и appbody из виджетов — ' \
            'скелет octo screens init, допишите свои экраны в SCREENS.'

# Экран-пример: appbar + appbody из виджетов. appbody обязан состоять
# ТОЛЬКО из виджетов (контракт конвертеров в exml), виджеты — в
# partials/home/widget_*.
ROOT_SCREEN_ID = 'home'

SCREENS = [
  {
    id: 'home', num: 1, title: 'Главная',
    states: [
      # ['empty', 'нет записей — экран целиком в другом состоянии']
    ],
    purpose: 'Пример экрана: шапка и appbody из виджетов. ' \
             'Виджет list — со стейтом empty (галерея состояний конвертера).',
    elements: [
      ['Виджет list', 'карточки-строки; state-вариант widget_list_empty.html.erb — та же позиция в пустом состоянии']
    ],
    flow: []
  }
].freeze

ICONS = {
  'back'    => '<path d="m15 18-6-6 6-6" />',
  'chevron' => '<path d="m9 18 6-6-6-6" />'
}.freeze

APP_LOGO = <<~SVG.freeze
  <svg width="H" height="H" viewBox="0 0 64 64" fill="none" xmlns="http://www.w3.org/2000/svg">
    <rect x="2" y="2" width="60" height="60" rx="15" fill="#4f46e5"/>
  </svg>
SVG
