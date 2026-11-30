#!/usr/bin/env ruby
# frozen_string_literal: true

# Генератор HTML-мокапов экранов — МАШИНЕРИЯ фреймворка egui.cr.
# Живёт здесь, а не в проекте: конвенции (словарь состояний, фрагменты
# для конвертеров, контракт «appbody = только виджеты») обязаны
# эволюционировать вместе с egui.cr. Запуск — из КОРНЯ ПРОЕКТА:
#   octo screens gen      (ruby tools/screens/gen.rb; cwd = проект)
#
# Данные проекта — в <project>/screens/:
#   screens.rb        — КОНФИГ: APP_NAME, ROOT_SCREEN_ID, SCREENS
#                       (метаданные экранов), ICONS, APP_LOGO.
#                       Опционально перекрывает STATE_LABELS / DEVICE_TYPES.
#   partials/         — контент экранов и виджетов:
#     <id>.html.erb             экран (appbar + tabs + appbody + bottombar)
#     <id>.<state>.html.erb     состояние ЭКРАНА целиком
#     <id>/widget_<name>[_<state>].html.erb   виджеты страницы
#   templates/        — оформление витрины (_device/page/index/styles.css),
#                       принадлежит проекту (octo screens init копирует
#                       базу из tools/screens/templates/)
# Выход (руками не править): screens/html/ — витрина (index.html,
# <type>/NN-<id>[.<state>].html) + fragments/ — вход конвертеров в exml
# (octo mock gen / проектный DSL-конвертер).

require 'erb'
require 'fileutils'

ROOT = ENV['SCREENS_DIR'] ? File.expand_path(ENV['SCREENS_DIR']) : File.expand_path('screens', Dir.pwd)
OUT  = File.join(ROOT, 'html')

# Конфиг проекта: SCREENS/ROOT_SCREEN_ID обязателен, ICONS/APP_LOGO/
# APP_NAME — данные проекта, STATE_LABELS/DEVICE_TYPES имеют дефолты.
SCREENS_RB = File.join(ROOT, 'screens.rb')
raise "нет #{SCREENS_RB} — скелет командой `octo screens init`" unless File.exist?(SCREENS_RB)
load SCREENS_RB

raise 'screens.rb должен определять SCREENS' unless defined?(SCREENS)
raise 'screens.rb должен определять ROOT_SCREEN_ID' unless defined?(ROOT_SCREEN_ID)
APP_NAME  = 'App'   unless defined?(APP_NAME)
APP_ABOUT = 'Мокапы экранов приложения: разделы по типам устройств, ' \
            'тап по превью — страница «экран + подпись» с элементами, ' \
            'поведением и переходами.'.freeze unless defined?(APP_ABOUT)
ICONS     = {}.freeze unless defined?(ICONS)
APP_LOGO  = ''.freeze unless defined?(APP_LOGO)

# Дефолты (screens.rb может перекрыть своими значениями — загрузка
# конфига выше, поэтому присваиваем только при отсутствии).
STATE_LABELS = {
  'idle' => 'Idle', 'loading' => 'Loading', 'present' => 'Present',
  'empty' => 'Пусто', 'error' => 'Ошибка'
}.freeze unless defined?(STATE_LABELS)

DEVICE_TYPES = [
  { id: 'phone',   label: 'Мобильный', note: 'мобильный · Android · 360×760' },
  { id: 'tablet',  label: 'Планшет',   note: 'планшет · 820×1180 · iPad' },
  { id: 'desktop', label: 'Десктоп',   note: 'десктоп · macOS · окно 1160×720' },
  { id: 'tv',      label: 'TV',        note: 'TV · 950×542' }
].freeze unless defined?(DEVICE_TYPES)

# ── ниже — рендер-конвейер, правится вместе с egui.cr ──────────────

raise "unknown ROOT_SCREEN_ID: #{ROOT_SCREEN_ID}" unless SCREENS.any? { |s| s[:id] == ROOT_SCREEN_ID }

# Состояния: декларация в SCREENS[:states] и партиал обязаны совпадать —
# осиротевших и недописанных состояний не бывает (громко, как ROOT_SCREEN_ID).
SCREENS.each do |screen|
  declared = (screen[:states] || []).map(&:first)
  declared.each do |sid|
    partial = File.join(ROOT, 'partials', "#{screen[:id]}.#{sid}.html.erb")
    raise "SCREENS: state #{screen[:id]}.#{sid} has no partial #{partial}" unless File.exist?(partial)
  end
  stray = Dir[File.join(ROOT, 'partials', "#{screen[:id]}.*.html.erb")]
              .map { |f| File.basename(f, '.html.erb').split('.', 2)[1] }
  (stray - declared).each do |sid|
    raise "partials: state #{screen[:id]}.#{sid} not declared in SCREENS[:states]"
  end
end

# ── виджеты страниц ────────────────────────────────────────────────
#
# Виджет — тупо partial: кусок html, без реестра и хелперов. Живёт
# в каталоге своей страницы, файл:
#   partials/<id>/widget_<name>.html.erb          — present (дефолт)
#   partials/<id>/widget_<name>_<state>.html.erb  — та же позиция
#     в другом состоянии (state — закрытый словарь STATE_LABELS,
#     как state-ветки exml).
# Страницу разбивает на виджеты автор мокапа (нейронка): экранный
# партиал подключает их обычным render_partial — по дефолту present;
# показать конкретный стейт конкретного виджета = подключить его
# state-партиал на том же месте.
#
# Контракт (проверяется громко при генерации): appbody страницы =
# ТОЛЬКО виджеты, каждый включён ровно один раз (какой-то один
# вариант — base или state). Шапка/табы/bottombar — в экранном
# партиале, как раньше. Конвертеры собирают из этого exml 1:1:
# виджет со стейтами → state-ветки in="<id>_<widget>" внутри дерева
# страницы (гейт egui.cr читает слот "<id>_<widget>_state").

# скан partials/<id>/widget_*.html.erb → { name => [state, …] }
def scan_widgets(screen_id)
  dir = File.join(ROOT, 'partials', screen_id)
  return {} unless File.directory?(dir)
  widgets = {}
  Dir[File.join(dir, 'widget_*.html.erb')].sort.each do |f|
    name = File.basename(f, '.html.erb').sub(/\Awidget_/, '')
    if (m = name.match(/\A(.+)_(#{STATE_LABELS.keys.join('|')})\z/))
      widgets[m[1]] ||= []
      widgets[m[1]] << m[2]
    else
      widgets[name] ||= []
    end
  end
  widgets
end

# внутренности <div class="appbody">…</div> (глубина вложенных div;
# html машинно-генерируемый, <div в значениях атрибутов не бывает)
def appbody_inner(html)
  m = html.match(/<div class="appbody[^"]*"[^>]*>/)
  return nil unless m
  rest = html[m.end(0)..]
  depth = 1
  pos = 0
  while (t = rest.index(/<div\b|<\/div>/, pos))
    if rest[t, 6] == '</div>'
      depth -= 1
      return rest[0...t] if depth.zero?
    else
      depth += 1
    end
    pos = t + 1
  end
  nil
end

# Проверка контракта + рендер фрагментов виджетов страницы.
# Возвращает упорядоченный по включению список:
#   [{ name:, states:, pos: }] — pos = порядковый номер включения.
# Побочно пишет фрагменты NN-<id>.<pos>-<widget>[.<state>].html —
# вход конвертеров (экранные фрагменты — как раньше, рядом).
def render_widget_fragments(screen, content)
  ws = scan_widgets(screen[:id])
  return [] if ws.empty?

  inner = appbody_inner(content)
  raise "виджеты #{screen[:id]}: не найден .appbody в партиале" if inner.nil?

  included = []
  ws.each do |name, states|
    dir = File.join(ROOT, 'partials', screen[:id].to_s)
    base = File.join(dir, "widget_#{name}.html.erb")
    unless File.exist?(base)
      raise "виджет #{screen[:id]}/#{name}: нет базового партиала #{base} " \
            "(state-партиал осиротел или имя заканчивается на слово состояния)"
    end
    variants = [nil] + states
    found = variants.map do |sid|
      html_v = render("partials/#{screen[:id]}/widget_#{name}#{sid ? "_#{sid}" : ''}.html.erb", {})
      [sid, html_v, inner.scan(html_v).size]
    end
    match = found.select { |_sid, _h, cnt| cnt == 1 }
    if match.size != 1
      raise "виджет #{screen[:id]}/#{name}: включён не ровно один раз " \
            "(варианты: #{found.map { |sid, _h, cnt| "#{sid || 'base'}×#{cnt}" }.join(', ')}) — appbody = только виджеты"
    end
    sid, html_v, = match.first
    included << { name: name, states: states, state: sid,
                  html: html_v, pos: inner.index(html_v) }
  end

  # чистота: appbody минус включённые виджеты = только пробелы/комментарии
  residue = inner.dup
  included.each { |w| residue = residue.gsub(w[:html], '') }
  residue = residue.gsub(%r{<!--.*?-->}m, '').gsub(/\s+/, '')
  unless residue.empty?
    raise "appbody #{screen[:id]}: контент вне виджетов (#{residue[0, 100]}…) — оберните в partials/#{screen[:id]}/widget_*.html.erb"
  end

  included.sort_by! { |w| w[:pos] }
  included.each_with_index do |w, i|
    File.write(File.join(FRAGMENTS,
                format('%02d-%s.%02d-%s.html', screen[:num], screen[:id], i + 1, w[:name])),
                w[:html])
    w[:states].each do |sid|
      content_s = render("partials/#{screen[:id]}/widget_#{w[:name]}_#{sid}.html.erb", {})
      File.write(File.join(FRAGMENTS,
                  format('%02d-%s.%02d-%s.%s.html', screen[:num], screen[:id], i + 1, w[:name], sid)),
                  content_s)
    end
  end
  included
end


# Инспектор состояний виджетов (браузерная витрина, аналог панели
# States/F11 нативного каркаса): каждый найденный на странице виджет
# оборачивается в .wg (display:contents — раскладку не меняет), рядом
# с включённым вариантом прячутся остальные (.wg-alt). Сайдбар
# страницы (templates/page.html.erb + templates/inspector.js) меняет
# их кликом по чипу — тупо подмена html state-партиалом, как слот
# <id>_<widget>_state в каркасе. ФРАГМЕНТЫ для конвертеров обёрток
# НЕ содержат: инъекция только в рендер страницы витрины.
# Возвращает [content, widgets] для сайдбара: фактические на этой
# странице [{ name:, states:, state: }] (state — включённый вариант).
def inject_widget_inspector(screen, content)
  ws = scan_widgets(screen[:id])
  return [content, []] if ws.empty?

  found = []
  ws.each do |name, states|
    included = nil
    ([nil] + states).each do |sid|
      html_v = render("partials/#{screen[:id]}/widget_#{name}#{sid ? "_#{sid}" : ''}.html.erb", {})
      next if html_v.strip.empty?
      included = [sid, html_v] if content.scan(html_v).size == 1
      break if included
    end
    next unless included

    sid, html_v = included
    repl = +%(<div class="wg" data-wg="#{name}"><div class="wg-cur" data-wg-state="#{sid || ''}">#{html_v}</div>)
    ([nil] + states - [sid]).each do |s|
      html_s = render("partials/#{screen[:id]}/widget_#{name}#{s ? "_#{s}" : ''}.html.erb", {})
      repl << %(<div class="wg-alt" data-wg="#{name}" data-wg-state="#{s || ''}">#{html_s}</div>)
    end
    repl << '</div>'
    content = content.sub(html_v) { repl }
    found << { name: name, states: states, state: sid }
  end
  [content, found]
end


# Контекст рендера шаблонов: локалы -> ivars + хелперы (иконки, ссылки).
class Context

  # ICONS / APP_LOGO / APP_NAME — константы конфига screens.rb
  # (top-level, см. load выше): иконки и логотип — данные проекта.

  def initialize(locals)
    locals.each { |k, v| instance_variable_set("@#{k}", v) }
  end

  # Локалы доступны в ERB как голые имена (content, screen, …).
  def method_missing(name, *args, &block)
    ivar = "@#{name}"
    if args.empty? && !block && instance_variable_defined?(ivar)
      instance_variable_get(ivar)
    else
      super
    end
  end

  def respond_to_missing?(name, include_private = false)
    instance_variable_defined?("@#{name}") || super
  end

  def h(text)
    ERB::Util.html_escape(text)
  end

  # Инлайновая иконка (стиль lucide: stroke 2, round). data-icon — маркер
  # имени для конвертера мокапов в exml (screens/to_exml.cr); в браузере
  # атрибут безвреден.
  def icon(name, size = 20)
    body = ICONS.fetch(name) { raise "unknown icon: #{name}" }
    %(<svg class="ic" data-icon="#{name}" width="#{size}" height="#{size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">#{body}</svg>)
  end

  # Логотип приложения заданного размера (inline SVG).
  def app_logo(size = 64)
    APP_LOGO.gsub('width="H" height="H"', %(width="#{size}" height="#{size}"))
  end

  # Статус устройства: кружок + подпись online/offline.
  def status(online)
    cls = online ? 'on' : 'off'
    label = online ? 'online' : 'offline'
    %(<span class="status"><span class="dot #{cls}"></span><span class="st #{cls}">#{label}</span></span>)
  end

  # Человекочитаемая метка состояния (STATE_LABELS, неканонический id — как есть).
  def state_label(sid)
    STATE_LABELS.fetch(sid, sid)
  end

  # Ссылка на экран; state задаёт страницу состояния, если целевой экран
  # его объявил (прогон сценария «в пустом мире» не прыгает в дефолт),
  # иначе — дефолтную страницу.
  def screen_href(id, state = nil)
    s = @screens.find { |x| x[:id] == id }
    raise "unknown screen: #{id}" unless s
    suffix = if state && (s[:states] || []).any? { |st| st[0] == state }
               ".#{state}.html"
             else
               '.html'
             end
    format("%02d-%s#{suffix}", s[:num], s[:id])
  end

  def screen_title(id)
    s = @screens.find { |x| x[:id] == id }
    raise "unknown screen: #{id}" unless s
    format('%02d · %s', s[:num], s[:title])
  end

  def render_partial(rel_path, locals = {})
    ERB.new(File.read(File.join(ROOT, rel_path)), trim_mode: '-').result(Context.new(locals).get_binding)
  end

  def get_binding
    binding
  end
end

def render(rel_path, locals)
  # trim mode '-': парные «-%>» съедают перевод строки — условные блоки
  # шаблонов (if state …) не оставляют пустых строк в сгенерированном HTML
  ERB.new(File.read(File.join(ROOT, rel_path)), trim_mode: '-').result(Context.new(locals).get_binding)
end

# html/ не копит осиротевшие файлы: полная очистка перед генерацией
# (перенумерация экранов меняет имена NN-<id>.html).
FileUtils.rm_rf(OUT)
FileUtils.mkdir_p(OUT)

# Чистые фрагменты мокапов: отрендеренный контент партиала без рамки
# телефона и подписи — вход конвертера в exml (screens/to_exml.cr).
# Состояния — отдельные фрагменты NN-<id>.<state>.html: контент
# state-ветки (дизайн empty/error/…-блоков).
# Виджеты — фрагменты NN-<id>.<pos>-<widget>[.<state>].html: страница
# с виджетами дополнительно проверяется контрактом «appbody = только
# виджеты» (render_widget_fragments выше).
FRAGMENTS = File.join(OUT, 'fragments')
FileUtils.mkdir_p(FRAGMENTS)
SCREENS.each do |screen|
  content = render("partials/#{screen[:id]}.html.erb", screen: screen)
  File.write(File.join(FRAGMENTS, format('%02d-%s.html', screen[:num], screen[:id])), content)
  render_widget_fragments(screen, content)
  (screen[:states] || []).each do |sid, _note|
    content = render("partials/#{screen[:id]}.#{sid}.html.erb", screen: screen, state: sid)
    File.write(File.join(FRAGMENTS,
                format('%02d-%s.%s.html', screen[:num], screen[:id], sid)), content)
  end
end

# Общий CSS: один файл на все страницы, страницы ссылаются на него через <link>.
FileUtils.cp(File.join(ROOT, 'templates', 'styles.css'), File.join(OUT, 'styles.css'))

# JS инспектора состояний виджетов (сайдбар страницы) — если проект
# его принёс в своих templates/.
insp_src = File.join(ROOT, 'templates', 'inspector.js')
FileUtils.cp(insp_src, File.join(OUT, 'inspector.js')) if File.exist?(insp_src)

# Страницы экранов для каждого типа устройства; экраны с состояниями
# получают по странице на состояние (NN-<id>.<state>.html) с тем же
# оформлением и переключателем в подписи. Инспектор виджетов: обёртки
# .wg/.wg-alt и сайдбар — только здесь, фрагменты остаются чистыми.
DEVICE_TYPES.each do |dt|
  dir = File.join(OUT, dt[:id])
  FileUtils.mkdir_p(dir)
  SCREENS.each_with_index do |screen, i|
    prev    = SCREENS[i - 1] if i.positive?
    nxt     = SCREENS[i + 1]
    ([nil] + (screen[:states] || []).map(&:first)).each do |sid|
      partial = sid ? "partials/#{screen[:id]}.#{sid}.html.erb" : "partials/#{screen[:id]}.html.erb"
      content = render(partial, screen: screen, state: sid)
      content, widgets = inject_widget_inspector(screen, content)
      device  = render('templates/_device.html.erb', content: content, type: dt[:id])
      page    = render('templates/page.html.erb',
                       screen: screen, phone: device, screens: SCREENS, prev: prev, nxt: nxt,
                       state: sid, stylesheet: '../styles.css', device_note: dt[:note],
                       widgets: widgets, inspector_js: File.exist?(insp_src))
      name = sid ? format('%02d-%s.%s', screen[:num], screen[:id], sid)
                 : format('%02d-%s', screen[:num], screen[:id])
      File.write(File.join(dir, "#{name}.html"), page)
    end
  end
end

# Витрина: секция на каждый тип устройства, мини-превью тех же partials.
sections = DEVICE_TYPES.map do |dt|
  tiles = SCREENS.map do |screen|
    content = render("partials/#{screen[:id]}.html.erb", screen: screen)
    device  = render('templates/_device.html.erb', content: content, type: dt[:id])
    { screen: screen, device: device }
  end
  { type: dt[:id], label: dt[:label], tiles: tiles }
end
File.write(File.join(OUT, 'index.html'),
            render('templates/index.html.erb', sections: sections, screens: SCREENS,
                   root_id: ROOT_SCREEN_ID, stylesheet: 'styles.css'))

puts "OK: #{SCREENS.size} экранов × #{DEVICE_TYPES.size} типа + index → #{OUT}"
