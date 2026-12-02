# screens/html2exml.cr — УНИВЕРСАЛЬНЫЙ конвертер HTML+CSS → exml/ecss.
#
# В отличие от проектного DSL-конвертера (словарь дизайн-классов
# приложения → дизайн-виджеты, живёт в проекте — quick-sync:
# screens/to_exml.cr),
# этот конвертер НЕ знает дизайн-систему: дерево виджетов строится
# по HTML-тегам (div → box, h1/p → label, button → button, input → input),
# а стили — механической трансляцией CSS-каскада в сгенерированные
# классы ecss (g1, g2, …). Работает на любом HTML в пределах
# поддерживаемого CSS-подмножества; что не перевелось — в отчёт,
# генерация падает ГРОМКО, а не молча.
#
# Подмножество CSS: селекторы тег/.класс/#id (в т..ч. составные и
# цепочки потомков), группировка; инлайн style; свойства padding /
# background / color / font-size / font-weight / font-family /
# border-radius / border (в т..ч. по сторонам) / min-height / width /
# height / margin (в т..ч. по сторонам) / box-shadow / overflow /
# z-index / position; display:flex + flex-direction / align-items /
# justify-content / flex-wrap / gap; flex:1 у детей (→ flex-item);
# margin auto на главной оси (→ ecss `margin.<side>: auto`, движок
# распределяет свободное место — sticky-футер .bottombar);
# margin: 0 auto поперёк (блочное центрирование) и наследуемый
# text-align (центрование текстов потомков, `text-align:center`
# карточки; justify-content текст-онли строки) — см. Inh.text_align,
# cross_margin_auto?, flush_run.
# @media/@font-face/псевдо(:hover, ::after) — игнорируются с пометкой
# в отчёте; @keyframes переносятся в ecss один к одному (анимации
# движка, plans/NativeHTML.md §7).
#
# Виджеты страниц (генератор tools/screens/gen.rb): фрагменты
# NN-<id>.<pos>-<widget>.html
# (present) и NN-<id>.<pos>-<widget>.<state>.html — виджет = кусок html
# (partials/<id>/widget_<name>[_<state>].html.erb), включённый в appbody
# экрана. Перенос: включённый вариант вырезается из фрагмента страницы
# (appbody остаётся пустым), контент виджета возвращается в бокс appbody
# state-ветками <state-… in="<id>_<widget>"> (гейт egui.cr читает слот
# "<id>_<widget>_state", слот сеется в slots.tsv значением present);
# stateless виджет — просто дети бокса appbody.
#
# Вход:  screens/html/fragments/*.html + screens/templates/styles.css
# Выход: assets/mock2/pages/NN-<id>.exml, assets/mock2/pages/00-index.exml
#        (витрина — дизайн-виджеты mock_app, как у assets/mock),
#        assets/mock2/mock2.ecss
# Запуск: octo mock gen (из корня проекта; напрямую:
#   crystal run <egui.cr>/tools/screens/html2exml.cr — env:
#   HTML2E_HTML/HTML2E_CSS/HTML2E_OUT/HTML2E_APP)

require "xml"
require "set"

# отладочный вывод attr-вызовов должен быть небуферизованным:
# при редиректе в файл STDERR блочно-буферизуется и теряет хвост на сегфолте
STDERR.sync = true if ENV["H2E_DBG"]?

HTML_DIR = ENV["HTML2E_HTML"]? || "screens/html/fragments"
CSS_PATH = ENV["HTML2E_CSS"]? || "screens/templates/styles.css"
OUT_DIR  = ENV["HTML2E_OUT"]? || "assets/mock2"

# ── CSS: парсинг ──────────────────────────────────────────────────

record Decl, prop : String, value : String

record Compound, tag : String?, id : String?, classes : Array(String),
  # `:first-child` / `:last-child` (структурные — вычисляются по
  # позиции среди element-детей родителя), `:hover`/`:active`
  # (интерактивные — в статическом рендере не матчатся)
  pseudos : Array(String) = [] of String

struct CSel
  getter chain : Array(Compound) # [внешний … внутренний]

  def initialize(@chain); end

  def specificity : {Int32, Int32, Int32}
    ids = classes = tags = 0
    @chain.each do |c|
      ids += c.id ? 1 : 0
      classes += c.classes.size
      tags += c.tag ? 1 : 0
    end
    {ids, classes, tags}
  end
end

record CRule, sel : CSel, decls : Array(Decl), order : Int32

def parse_selector(one : String) : CSel?
  chain = [] of Compound
  one.split.each do |token|
    # `:pseudo` / `::pseudo` суффиксы — в отдельный карман (снимаем
    # ДО скана классов, иначе :last-child распадается на классы).
    # `:{1,2}` — минимум одно двоеточие: без него регулярка съедала
    # и голые слова (классы уезжали в pseudos, цепочка пустела).
    pseudos = [] of String
    token = token.gsub(/:{1,2}([\w-]+)/) do
      pseudos << $1.downcase
      ""
    end
    tag = nil
    id = nil
    classes = [] of String
    token.scan(/([.#]?)([\w-]+)/) do |m|
      case m[1]
    when "." then classes << m[2]
    when "#" then id = m[2]
    else          tag = m[2]
      end
    end
    next if classes.empty? && tag.nil? && id.nil?
    chain << Compound.new(tag, id, classes, pseudos)
  end
  return nil if chain.empty?
  CSel.new(chain)
end

def parse_decls(body : String) : Array(Decl)
  out = [] of Decl
  body.split(';').each do |pair|
    next if pair.strip.empty?
    if (colon = pair.index(':'))
      prop = pair[0...colon].strip.downcase
      val = pair[(colon + 1)..].strip
      out << Decl.new(prop, val) unless prop.empty? || val.empty?
    end
  end
  out
end

def parse_css(text : String) : {Array(CRule), Array(KfTrack), Array(String), Array(CRule), Array(CRule)}
  rules = [] of CRule
  # qualified-правила: псевдо-СОСТОЯНИЯ (:first-child/:last-child) и
  # псевдо-ЭЛЕМЕНТЫ (::before/::after) — в статический каскад не
  # сворачиваются, эмитятся как `.gN:<state>`-правила ecss
  qualified = [] of CRule
  # hover-правила ПРЕДКА (`.tile:hover .tile-name`): :hover на
  # НЕ-последнем компаунде — движок поддерживает их напрямую (бокс с
  # `:hover`-правилом сенсит указатель, стейт-слей каскада применяется
  # к потомкам на любой глубине), эмитятся как `.gN:hover`
  hovers = [] of CRule
  keyframes = [] of KfTrack
  skipped = [] of String
  s = text.gsub(/\/\*.*?\*\//m, " ")
  i = 0
  order = 0
  while (b = s.index('{', i))
    sel_text = s[i...b].strip
    depth = 0
    j = b
    while j < s.size
      depth += 1 if s[j] == '{'
      depth -= 1 if s[j] == '}'
      break if depth == 0
      j += 1
    end
    body = s[(b + 1)...j]? || ""
    if sel_text.starts_with?('@')
      if sel_text.downcase.starts_with?("@keyframes") &&
         (name = sel_text.split[1]?)
        if (track = parse_keyframes_block(name, body))
          keyframes << track
        end
      else
        skipped << sel_text.split.first # @media / @font-face
      end
    else
      decls = parse_decls(body)
      sel_text.split(',').each do |one|
        one = one.strip
        next if one.empty?
        sel = parse_selector(one)
        if sel.nil?
          # `*` — универсальный резет (box-sizing и пр.), видимого
          # эффекта в рендере нет: в скип-лист не пишем
          skipped << one unless one == "*"
          next
        end
        pseudos = sel.chain.flat_map(&.pseudos)
        if pseudos.any? { |p| {"hover", "active", "focus", "visited",
                               "focus-visible", "focus-within"}.includes?(p) }
          # hover на компаунде-ПРЕДКЕ — словарь движка (attach_hover);
          # hover на самом элементе / :active / :focus — живые
          # интерактивные состояния виджетов, статический рендер не
          # матчит — скип
          if sel.chain.each_with_index.any? { |c, ci| ci < sel.chain.size - 1 && c.pseudos.includes?("hover") }
            hovers << CRule.new(sel, decls, order)
            order += 1
          else
            skipped << one
          end
        else
          (pseudos.empty? ? rules : qualified) << CRule.new(sel, decls, order)
          order += 1
        end
      end
    end
    i = j + 1
  end
  {rules, keyframes, skipped, qualified, hovers}
end

# ── CSS: @keyframes ────────────────────────────────────────────────
# Один трек: имя → кадры (метка "from"/"to"/"N%" → декларации).
# Декларации кадра маппятся на движковые ключи ecss (margin-left →
# margin.left с процентами как есть — движок анимирует StyleLength).

record KfFrame, label : String, decls : Array(Decl)

record KfTrack, name : String, frames : Array(KfFrame)

def frame_vars(d : Decl) : Decl?
  case d.prop
  when "margin-left"   then Decl.new("margin.left", d.value)
  when "margin-right"  then Decl.new("margin.right", d.value)
  when "margin-top"    then Decl.new("margin.top", d.value)
  when "margin-bottom" then Decl.new("margin.bottom", d.value)
  when "background"    then d
  # transform: rotate/translate/scale… — движковый ключ `transform`
  # (ecss парсит в CssTransform, кейфреймы интерполируют entry-wise)
  when "transform"     then d
  # opacity кадра → движковый ключ `opacity` (Float64 lerp, Ui#box
  # paint-only alpha: keyframe-оверлей мержится в size_vars ДО чтения
  # box_opacity — затухание ripple и пр.)
  when "opacity"       then d
  # color кадра → text_color: текст красится треком (Color32 lerp)
  when "color"         then Decl.new("text_color", d.value)
  else nil
  end
end

def parse_keyframes_block(name : String, body : String) : KfTrack?
  frames = [] of KfFrame
  pos = 0
  while (fb = body.index('{', pos))
    label = body[pos...fb].strip
    depth = 0
    j = fb
    while j < body.size
      depth += 1 if body[j] == '{'
      depth -= 1 if body[j] == '}'
      break if depth == 0
      j += 1
    end
    decls = parse_decls(body[(fb + 1)...j]? || "")
    # N деклараций transform в одном кадре (translateX + translateY —
    # частая авторская вольность): CSS-каскад в блоке — ПОСЛЕДНЯЯ
    # декларация свойства затирает предыдущие (translateY(50px)
    # полностью отменяет translateX(50px) того же кадра) — берём
    # последнюю, как браузер
    tf = decls.select { |d| d.prop == "transform" }
    if tf.size > 1
      decls = decls.reject { |d| d.prop == "transform" } +
              [tf.last]
    end
    decls = decls.map { |d| frame_vars(d) }.compact
    frames << KfFrame.new(label, decls) unless label.empty? || decls.empty?
    break if j >= body.size
    pos = j + 1
  end
  frames.empty? ? nil : KfTrack.new(name, frames)
end

# ── CSS: сопоставление и каскад ───────────────────────────────────

def classes_of(n : XML::Node) : Array(String)
  (n["class"]? || "").split.reject(&.empty?)
end

def match_compound(n : XML::Node, c : Compound) : Bool
  return false unless n.element?
  return false unless c.pseudos.empty? # qualified-правила — не для каскада
  return false if c.tag && n.name != c.tag.not_nil!
  return false if c.id && n["id"]? != c.id
  cls = classes_of(n)
  c.classes.all? { |k| cls.includes?(k) }
end

# матчинг qualified-правила (:last-child, ::after) для элемента:
# цепочка — БЕЗ псевдо-классов (они проверяются по позиции), сам
# псевдо-элемент (::before/::after) на последнем компаунде
def qualified_match?(n : XML::Node, r : CRule) : String?
  plain = CSel.new(r.sel.chain.map { |c| Compound.new(c.tag, c.id, c.classes) })
  return nil unless match_sel(n, plain.chain)
  pseudos = r.sel.chain.last.pseudos
  state = nil
  if pseudos.includes?("after") || pseudos.includes?("before")
    state = pseudos.includes?("after") ? "after" : "before"
  elsif pseudos.includes?("last-child") || pseudos.includes?("first-child")
    parent = n.parent
    if parent
      elems = parent.children.select(&.element?)
      last = elems.last? == n
      first = elems.first? == n
      state = "last-child" if pseudos.includes?("last-child") && last
      state = "first-child" if pseudos.includes?("first-child") && first
    end
  end
  state
end

def match_ancestors(a : XML::Node?, rest : Array(Compound)) : Bool
  return true if rest.empty?
  return false if a.nil? || !a.element?
  if match_compound(a, rest.last) && match_ancestors(a.parent, rest[0...-1])
    true
  else
    match_ancestors(a.parent, rest)
  end
end

def match_sel(n : XML::Node, chain : Array(Compound)) : Bool
  return false unless match_compound(n, chain.last)
  rest = chain[0...-1]
  return true if rest.empty?
  match_ancestors(n.parent, rest)
end

class Cascade
  getter rules : Array(CRule)

  def initialize(@rules); end

  def computed(n : XML::Node) : Array(Decl)
    matched = @rules.select { |r| match_sel(n, r.sel.chain) }
    matched.sort_by! { |r| {r.sel.specificity, r.order} }
    out = {} of String => String
    matched.each { |r| r.decls.each { |d| out[d.prop] = d.value } }
    if (st = n["style"]?)
      parse_decls(st).each { |d| out[d.prop] = d.value }
    end
    out.map { |k, v| Decl.new(k, v) }
  end

  # база наследования от <body> (шрифт мокапов задаётся там)
  def body_base : Hash(String, String)
    out = {} of String => String
    @rules.select { |r| r.sel.chain.size == 1 &&
                         r.sel.chain.first.tag == "body" }.each do |r|
      r.decls.each { |d| out[d.prop] = d.value }
    end
    # font: 15px/1.45 … — вытащить размер и семейство
    if (f = out["font"]?)
      if (m = f.match(/(\d+(?:\.\d+)?)px/))
        out["font-size"] = m[1]
      end
      if (fam = parse_font_family(f))
        out["font-family"] = fam
      end
    end
    out
  end
end

# ── нормализация шорткандов → канонические свойства ───────────────

def expand_shorthands(decls : Array(Decl)) : Array(Decl)
  out = [] of Decl
  decls.each do |d|
    case d.prop
    when "padding"
      out.concat(expand_sides(d))
    when "margin"
      out.concat(expand_sides(d))
    when "font"
      if (m = d.value.match(/(\d+(?:\.\d+)?)px/))
        out << Decl.new("font-size", m[1])
      end
      if (fam = parse_font_family(d.value))
        out << Decl.new("font-family", fam)
      end
    when "font-family"
      if (fam = parse_font_family(d.value))
        out << Decl.new("font-family", fam)
      else
        out << d
      end
    when "border", "border-bottom", "border-top", "border-left", "border-right"
      parts = d.value.split
      # ширина: «1px» ИЛИ голое «0» (border-bottom: 0)
      w = parts.find { |p| p.matches?(/^\d+(\.\d+)?px$/) || p == "0" }
      # цвет: hex/rgb ИЛИ именованный (transparent, red …)
      c = parts.find { |p| p.starts_with?('#') || p.starts_with?("rgb") || parse_color(p) }
      if parts.includes?("none")
        # border: none — рамки НЕТ (CSS border-style: none). Движковый
        # Button рисует stroke всегда (дефолт темы), ключа «нет рамки»
        # нет: явный transparent гасит и дефолт, и каскад тем. Для
        # одной стороны — все ширины в 0 (остальные и так none).
        if d.prop == "border"
          out << Decl.new("stroke-color", "transparent")
        else
          %w[top right bottom left].each do |s|
            out << Decl.new("stroke-width-#{s}", "0")
          end
        end
        next
      end
      if d.prop == "border"
        out << Decl.new("stroke-width", w) if w
        out << Decl.new("stroke-color", c) if c
      else
        side = d.prop.split('-')[1]
        # только одна сторона: остальные явно в 0 (CSS border-style:
        # none), иначе движковый stroke_sides натянет скаляр на все
        %w[top right bottom left].each do |s|
          out << Decl.new("stroke-width-#{s}", s == side ? (w || "1") : "0")
        end
        out << Decl.new("stroke-color", c) if c
      end
    when "border-color"
      # отдельное свойство цвета рамки (`.tab.active { border-color: … }`):
      # перекрывает цвет шорткандов border/border-<side> каскадом —
      # порядок деклараций сохраняется, box_style оставляет последнюю
      parts = d.value.split
      if parts.size == 1
        out << Decl.new("stroke-color", parts[0])
      else
        # per-side border-color (2-4 значения) движком не поддерживается:
        # оставляем как есть — попадёт в отчёт «unknown» через box_style
        out << d
      end
    when "inset"
      # inset: T R B L (1-4 значений) → топ/право/низ/лево — для
      # абсолютных оверлеев (`.thumb.sel::before { inset: 0 }`)
      parts = d.value.split
      vals = case parts.size
             when 1 then {parts[0], parts[0], parts[0], parts[0]}
             when 2 then {parts[0], parts[1], parts[0], parts[1]}
             when 3 then {parts[0], parts[1], parts[2], parts[1]}
             when 4 then {parts[0], parts[1], parts[2], parts[3]}
             else        nil
             end
      if vals
        %w[top right bottom left].each_with_index do |s, i|
          out << Decl.new(s, vals.not_nil![i])
        end
      end
    when "background"
      if d.value.includes?("gradient")
        # градиент: полный спеллинг в движковый ключ background-gradient
        # (ecss-парсер понимает linear/radial-gradient; у бокса градиент
        # сильнее плоского background). Первый стоп — фолбэк, когда
        # движок данный спеллинг не парсит
        out << Decl.new("background-gradient", d.value)
        if (m = d.value.match(/(#[0-9a-fA-F]{3,8}|rgb[a]?\([^)]*\))/))
          out << Decl.new("background", m[1])
        end
      else
        out << d
      end
    when "box-shadow"
      out << d # разбирается в box_style (shadow.* ключи)
    when "gap"
      first = d.value.split.first? || d.value
      out << Decl.new("gap", first)
    when "flex-direction", "align-items", "justify-content",
         "display", "width", "height", "min-height", "color",
         "font-size", "font-weight", "border-radius", "flex"
      out << d
    else
      out << d # неизвестное — в отчёт
    end
  end
  # border-radius: 2 значения → первое
  if (br = out.find { |d| d.prop == "border-radius" }) &&
     br.value.includes?(' ')
    out = out.reject { |d| d.prop == "border-radius" }
    out << Decl.new("border-radius", br.value.split.first)
  end
  out
end

# Стек имён семейств: снять кавычки, по запятым; шортканд `font:`
# отбрасывает префикс размер/межстрочка. nil — семейства нет.
def parse_font_family(v : String) : String?
  fam = v.strip
  if (m = fam.match(/^\s*(?:[a-z-]+\s+)?\d+(?:\.\d+)?(?:px|pt|em|rem)?(?:\s*\/\s*\d+(?:\.\d+)?[a-z%]*)?\s+(.+)$/i))
    fam = m[1]
  end
  names = fam.split(',').map do |n|
    n = n.strip
    n = n[1...-1].strip if (n.starts_with?('"') && n.ends_with?('"')) ||
                           (n.starts_with?('\'') && n.ends_with?('\''))
    n
  end.reject(&.empty?)
  return nil if names.empty? || names.any?(&.matches?(/^(inherit|initial|unset)$/))
  names.join(", ")
end

def expand_sides(d : Decl) : Array(Decl)
  parts = d.value.split
  case parts.size
  when 1 then ["top", "right", "bottom", "left"].map { |s| Decl.new("#{d.prop}-#{s}", parts[0]) }
  when 2 then [Decl.new("#{d.prop}-top", parts[0]), Decl.new("#{d.prop}-bottom", parts[0]),
               Decl.new("#{d.prop}-left", parts[1]), Decl.new("#{d.prop}-right", parts[1])]
  when 3 then [Decl.new("#{d.prop}-top", parts[0]), Decl.new("#{d.prop}-left", parts[1]),
               Decl.new("#{d.prop}-right", parts[1]), Decl.new("#{d.prop}-bottom", parts[2])]
  when 4 then [Decl.new("#{d.prop}-top", parts[0]), Decl.new("#{d.prop}-right", parts[1]),
               Decl.new("#{d.prop}-bottom", parts[2]), Decl.new("#{d.prop}-left", parts[3])]
  else        [] of Decl
  end
end

# ── значения: цвета, длины ─────────────────────────────────────────

NAMED_COLORS = {
  "white" => "#ffffff", "black" => "#000000", "red" => "#ff0000",
  "green" => "#008000", "blue" => "#0000ff", "gray" => "#808080",
  "grey" => "#808080", "silver" => "#c0c0c0", "orange" => "#ffa500",
  "yellow" => "#ffff00", "transparent" => nil, "none" => nil,
  "inherit" => nil, "currentcolor" => nil,
}

# hex-цвет с альфой: "#rrggbb" + opacity (0..1) → "#rrggbbaa"
def apply_color_alpha(hex : String, opacity : Float64) : String
  return hex unless hex.size == 7 && hex.starts_with?('#')
  a = ((opacity * 255).round.clamp(0.0, 255.0)).to_i
  "#{hex}#{a.to_s(16).rjust(2, '0')}"
end

def parse_color(v : String) : String?
  v = v.strip.downcase
  return nil if v.empty? || {"inherit", "currentcolor"}.includes?(v)
  if v == "transparent"
    return "#00000000"
  end
  if v.starts_with?('#')
    hex = v[1..]
    case hex.size
    when 3, 4
      hex = hex.chars.map { |c| "#{c}#{c}" }.join
    when 6, 8
      # ок
    else
      return nil
    end
    "##{hex.downcase}"
  elsif v.starts_with?("rgb")
    nums = v.scan(/[\d.]+/).map(&.[0].to_f)
    if nums.size >= 3
      alpha = nums[3]?
      a = alpha ? (alpha * 255).round.to_i : 255
      sprintf("#%02x%02x%02x%02x", nums[0].to_i, nums[1].to_i, nums[2].to_i, a)
    end
  else
    NAMED_COLORS[v]?
  end
end

def parse_len(v : String) : String?
  v = v.strip
  return nil if v.empty? || v == "auto" || v == "inherit"
  if v.ends_with?("px")
    v.sub("px", "")
  elsif v.ends_with?("%")
    v # процентную длину оставляем строкой (ecss StyleLength)
  elsif v == "0"
    "0"
  else
    v.to_f?.try(&.to_s) || nil
  end
end

def parse_weight(v : String) : Int32?
  case v.strip
  when "bold", "bolder" then 700
  when "normal"          then 400
  else                        v.to_i?
  end
end

# ── генерация ecss-классов ─────────────────────────────────────────

class ClassGen
  getter rules = [] of String
  @by_key = {} of String => Int32
  @registered = {} of String => Bool
  @registered_state = {} of String => Bool
  @registered_parts = {} of String => Bool
  @seq = 0
  @pending = [] of String

  def class_for(vars : Array({String, String})) : String
    key = vars.map { |k, v| "#{k}:#{v}" }.sort.join(";")
    if (n = @by_key[key]?)
      "g#{n}"
    else
      @seq += 1
      @by_key[key] = @seq
      "g#{@seq}"
    end
  end

  def count : Int32
    @pending.size
  end

  def dump : String
    String.build { |io| @pending.each { |r| io << r << "\n" } }
  end

  def register(name : String, box_vars, label_vars, button_vars) : Nil
    return if @registered[name]?
    @registered[name] = true
    io = String.build do |s|
      unless box_vars.empty?
        s << "." << name << " {\n"
        box_vars.each { |k, v| s << "  " << k << ": " << v << ";\n" }
        s << "}\n"
      end
      unless label_vars.empty?
        s << "." << name << ".label {\n"
        label_vars.each { |k, v| s << "  " << k << ": " << v << ";\n" }
        s << "}\n"
      end
      unless button_vars.empty?
        s << "." << name << ".button {\n"
        button_vars.each { |k, v| s << "  " << k << ": " << v << ";\n" }
        s << "}\n"
      end
    end
    @pending << io unless io.empty?
  end

  # Виджет-часть на классе: `.gN.<part>` — хром инпута (part —
  # движковый style_class виджета: text_edit / textarea / combo).
  # Отдельно от label/button: обёртка-бокс несёт то же ИМЯ класса
  # (для скоп-пейринга виджета), но само правило `.gN` остаётся
  # раскладкой — иначе префикс-мерж резолва продублирует хром.
  def register_part(name : String, part : String,
                    vars : Array({String, String})) : Nil
    return if vars.empty?
    key = "#{name}.#{part}"
    return if @registered_parts[key]?
    @registered_parts[key] = true
    io = String.build do |s|
      s << "." << key << " {\n"
      vars.each { |k, v| s << "  " << k << ": " << v << ";\n" }
      s << "}\n"
    end
    @pending << io
  end

  # Псевдо-правило на классе: `.gN:last-child { … }` (структурное
  # состояние) или `.gN::after { … }` (псевдо-элемент — движок
  # рисует синтетический бокс, см. Ui#paint_pseudo_element).
  def register_state(name : String, state : String,
                     vars : Array({String, String})) : Nil
    return if vars.empty?
    sep = {"before", "after"}.includes?(state) ? "::" : ":"
    key = "#{name}#{sep}#{state}"
    return if @registered_state[key]?
    @registered_state[key] = true
    io = String.build do |s|
      s << "." << name << sep << state << " {\n"
      vars.each { |k, v| s << "  " << k << ": " << v << ";\n" }
      s << "}\n"
    end
    @pending << io
  end
end

# ── exml-дерево ────────────────────────────────────────────────────

class ENode
  getter tag : String
  getter attrs = [] of {String, String}
  getter children = [] of ENode

  def initialize(@tag); end

  def attr(key : String, val : String?) : self
    STDERR.puts "attr #{key.inspect} #{val.inspect}" if ENV["H2E_DBG"]?
    @attrs.reject! { |k, _| k == key }
    @attrs << {key, val.not_nil!} unless val.nil? || val.empty?
    self
  end

  def attr?(key : String) : String?
    pair = @attrs.find { |k, _| k == key }
    pair.try(&.[1])
  end

  def add(tag : String, **attrs) : ENode
    child = ENode.new(tag)
    attrs.each { |k, v| child.attr(k.to_s, v.to_s) unless v.nil? }
    @children << child
    child
  end

  def <<(child : ENode) : ENode
    @children << child
    self
  end

  def render(io : IO, indent : String = "") : Nil
    io << indent << "<" << @tag
    @attrs.each { |k, v| io << " " << k << "=\"" << escape(v) << "\"" }
    if @children.empty?
      io << "/>\n"
    else
      io << ">\n"
      @children.each &.render(io, indent + "  ")
      io << indent << "</" << @tag << ">\n"
    end
  end

  def escape(s : String) : String
    s.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;").gsub('"', "&quot;")
  end
end

# ── конвертер ──────────────────────────────────────────────────────

INLINES     = {"span", "a", "b", "strong", "em", "i", "small", "code",
               "u", "sub", "sup", "big", "abbr", "time",
               "s", "del", "strike"}
# словарь состояний виджетов — как egui.cr STATE_WORDS / to_exml.cr
STATE_WORDS = %w[idle loading present empty error]
BLOCK_TEXT  = {"h1", "h2", "h3", "h4", "h5", "h6", "p", "label",
               "dt", "dd", "summary", "legend", "figcaption", "th", "td",
               "caption", "title"}

record Inh, font_size : String?, font_weight : String?, color : String?,
  font_family : String?, background : String?, whitespace : String?,
  # CSS-наследуемые текстовые свойства: letter-spacing (px/em),
  # text-transform (uppercase/…), font-style (italic) — едут тем же
  # каскадом, что font-size, в label_vars → `.gN.label`-правила;
  # text-align — тоже наследуемое: `text-align:center` карточки
  # центрует тексты потомков (каскад ниже его не поднимал);
  # text-decoration (line-through/underline) — наследуемый декор
  # ранов метки (HTML <s>/<del>/<u> той же природой)
  letter_spacing : String? = nil, text_transform : String? = nil,
  font_style : String? = nil, text_align : String? = nil,
  text_decoration : String? = nil do
  def merged(decls : Array(Decl)) : Inh
    fs = @font_size
    fw = @font_weight
    c = @color
    ff = @font_family
    # background в CSS НЕ наследуется: потомок получает фон только
    # СОБСТВЕННОЙ декларацией (родительский .box { background: black }
    # не должен протекать в label-правило текста — чёрный прямоугольник
    # метки на всю ширину карточки перекрывал вращающееся градиентное
    # кольцо по бокам). Наследуемую «подложку» рисует сам бокс-контейнер.
    bg = nil
    ws = @whitespace
    ls = @letter_spacing
    tt = @text_transform
    fst = @font_style
    ta = @text_align
    td = @text_decoration
    decls.each do |d|
      case d.prop
      when "font-size"       then fs = d.value
      when "font-weight"     then fw = d.value
      when "color"           then c = d.value
      when "font-family"     then ff = d.value
      when "background"      then bg = d.value
      when "white-space"     then ws = d.value
      when "letter-spacing"  then ls = d.value
      when "text-transform"  then tt = d.value
      when "font-style"      then fst = d.value
      when "text-align"      then ta = d.value
      when "text-decoration" then td = d.value
      end
    end
    Inh.new(fs, fw, c, ff, bg, ws, ls, tt, fst, ta, td)
  end
end

# CSS white-space, запрещающий перенос: nowrap/pre — метка без wrap
def nowrap_value(v : String?) : Bool
  v && {"nowrap", "pre"}.includes?(v.strip) ? true : false
end

# font-size CSS → точки: "27px"/"13.5px"/"12" → число; nil — не парсится
def parse_font_px(v : String) : Float64?
  v.sub("px", "").strip.to_f?
end

class Conv
  getter report = {} of String => Int32
  # qualified-правила (:last-child / ::after …) — эмитятся как
  # `.gN:<state>`-правила ecss для классов подходящих элементов
  # (см. #attach_qualified)
  property qualified : Array(CRule) = [] of CRule
  # hover-правила ПРЕДКА (`.tile:hover .tile-name`) — эмитятся как
  # `.gN:hover` на классе бокса-предка (см. #attach_hover): движок
  # сенсит указатель по боксу с `:hover`-правилом и применяет
  # стейт-слей к потомкам на любой глубине
  property hover_rules : Array(CRule) = [] of CRule
  # текущая страница (для bind-ключей input-слотов) и накопленные
  # value-слоты: HTML `value="…"` → слот mock2/<page>/inN, виджет
  # показывает его через bind (как slots.tsv в assets/mock)
  property page_key : String = ""
  @input_seq = 0
  getter input_slots = [] of {String, String}
  # слоты состояний виджетов (в=ключи .widget): "s\t<key>_state\tpresent"
  # в slots.tsv — гейт egui.cr читает "<key>_state"; seeded once на ключ
  getter state_slots = [] of String
  @seeded_state_slots = Set(String).new
  def initialize(@cascade : Cascade, @gen : ClassGen); end

  def note(s : String) : Nil
    @report[s] = (@report[s]? || 0) + 1
  end

  # слот состояния виджета (значение present): один раз на ключ —
  # фрагмент экрана конвертируется дважды (страница + галерея)
  def seed_state_slot(key : String) : Nil
    return if @seeded_state_slots.includes?(key)
    @seeded_state_slots << key
    @state_slots << "s\t#{key}_state\tpresent"
  end

  # новая страница: сброс счётчика input'ов (ключи уникальны в её
  # пределах), ключ слотов — от id страницы
  def begin_page(id : String) : Nil
    @page_key = "mock2/#{id}"
    @input_seq = 0
  end

  # bind-ключ для input со значением: nil, когда value нет — поле
  # остаётся без bind (пустое, hint из placeholder), как в HTML
  def input_bind(n : XML::Node) : String?
    value = n["value"]?
    return nil if value.nil? || value.empty?
    @input_seq += 1
    key = "#{@page_key}/in#{@input_seq}"
    @input_slots << {key, value}
    key
  end

  # Псевдо-правила (:last-child, ::after …) подходящие элементу n →
  # `.gN:<state>`-правила ecss на его сгенерированном классе. Несколько
  # правил одного состояния мержатся по (специфичность, порядок) — как
  # каскад; движок применит их сам (state-слой каскада движка).
  def attach_qualified(cls : String?, n : XML::Node) : Nil
    return if cls.nil? || @qualified.empty?
    matched = [] of {String, CRule}
    @qualified.each do |qr|
      if (state = qualified_match?(n, qr))
        matched << {state, qr}
      end
    end
    return if matched.empty?
    matched.sort_by! { |_st, r| {r.sel.specificity, r.order} }
    by_state = {} of String => Array({String, String})
    inh = Inh.new(nil, nil, nil, nil, nil, nil)
    matched.each do |state, r|
      _attrs, vars, _dir, _rest = box_style(r.decls, inh)
      merged = (by_state[state] ||= [] of {String, String})
      vars.each do |k, v|
        merged.reject! { |mk, _| mk == k }
        merged << {k, v}
      end
    end
    by_state.each { |state, vars| @gen.register_state(cls, state, vars) }
  end

  # Hover-правила ПРЕДКА (`.tile:hover .tile-name { … }`) для элемента
  # n, матчащего hover-компаунд (`.tile`): декларации правила
  # адресованы ПОТОМКУ (`.tile-name`) — эмитятся как `.gN:hover` на
  # классе бокса-предка. Движок: бокс с `:hover`-правилом сенсит
  # указатель по своему прямоугольнику (Ui#box), стейт-слей каскада
  # мержится в бэги потомков на любой глубине (resolve_chain_hover) —
  # ровно семантика `.tile:hover .tile-name`. Специфичность при
  # слиянии нескольких правил — как в каскаде (`.tile.tile-root:hover`
  # бьёт `.tile:hover`); вар'ы — текстовые (color → text_color) плюс
  # box-вары box_style.
  def attach_hover(cls : String?, n : XML::Node) : Nil
    return if cls.nil? || @hover_rules.empty?
    matched = [] of CRule
    @hover_rules.each do |hr|
      chain = hr.sel.chain
      hidx = chain.index { |c| c.pseudos.includes?("hover") }
      next unless hidx && hidx < chain.size - 1
      # сам элемент матчит hover-компаунд (псевдоклассы — не для
      # матчинга, они и есть условие)
      next unless match_compound(n,
        Compound.new(chain[hidx].tag, chain[hidx].id, chain[hidx].classes))
      # под элементом есть потомок, матчщий ОСТАТОК цепочки
      # (`.tile-name`) — иначе правило здесь ничего не красит
      rest = chain[(hidx + 1)..]
      next unless has_descendant_match?(n, rest)
      matched << hr
    end
    return if matched.empty?
    matched.sort_by! { |r| {r.sel.specificity, r.order} }
    vars = [] of {String, String}
    matched.each do |r|
      hover_decl_vars(r.decls).each do |k, v|
        vars.reject! { |mk, _| mk == k }
        vars << {k, v}
      end
    end
    @gen.register_state(cls, "hover", vars)
  end

  # Декларации hover-правила предка → вары: цель — текстовый потомк,
  # поэтому color идёт в text_color (label_vars), остальные — как у
  # текстового блока (box_style).
  def hover_decl_vars(decls : Array(Decl)) : Array({String, String})
    inh = Inh.new(nil, nil, nil, nil, nil, nil, nil, nil, nil)
    own = inh.merged(decls)
    vars = label_vars(own)
    _attrs, box_vars, _dir, _rest = box_style(decls, own)
    box_vars.each do |k, v|
      vars.reject! { |mk, _| mk == k }
      vars << {k, v}
    end
    vars
  end

  # Есть ли у n элемент-потомок, матчящий цепочку (последний компаунд
  # на самом потомке, остальные — где угодно выше по дереву)
  def has_descendant_match?(n : XML::Node, chain : Array(Compound)) : Bool
    walk_descendants(n) do |d|
      return true if match_sel(d, chain)
    end
    false
  end

  def walk_descendants(n : XML::Node, & : XML::Node ->) : Nil
    stack = n.children.select(&.element?).reverse
    until stack.empty?
      node = stack.pop
      yield node
      node.children.select(&.element?).reverse_each { |c| stack.push(c) }
    end
  end

  # текстовые переменные → ecss label-правило
  def text_class(inh : Inh,
                 extra : Array({String, String}) = [] of {String, String}) : String?
    vars = label_vars(inh, extra)
    return nil if vars.empty?
    name = @gen.class_for(vars)
    @gen.register(name, [] of {String, String}, vars, [] of {String, String})
    name
  end

  # label-вары текста: шрифт/цвет + extra (overflow:hidden → клип
  # ярлыка по границам бокса — CSS-обрезка длинных nowrap-строк)
  def label_vars(inh : Inh,
                 extra : Array({String, String}) = [] of {String, String}) : Array({String, String})
    vars = [] of {String, String}
    if (fs = inh.font_size) && (n = parse_font_px(fs))
      vars << {"font_size", n.round(1).to_s}
    end
    if (fw = inh.font_weight) && (w = parse_weight(fw))
      vars << {"font_weight", w.to_s}
    end
    if (c = inh.color) && (col = parse_color(c))
      vars << {"text_color", col}
    end
    if (ff = inh.font_family) && !ff.empty?
      # ecss-строка в кавычках: запятые/пробелы стека — один строковый
      # ключ; движок резолвит стек с алиасами (Context#fonts_for)
      vars << {"font_family", %("#{ff}")}
    end
    if (bg = inh.background) && (col = parse_color(bg))
      vars << {"background", col}
    end
    # CSS letter-spacing: px как есть; em — от font-size этого же
    # каскада (нет размера — не эмитим, значения не знаем)
    if (lsv = inh.letter_spacing) && (n = parse_spacing_px(lsv, inh.font_size))
      vars << {"letter_spacing", n.round(3).to_s}
    end
    # text-transform: uppercase/lowercase/capitalize — движок
    # перекодирует текст метки перед лейаутом
    if (tt = inh.text_transform) &&
       {"uppercase", "lowercase", "capitalize"}.includes?(tt.strip.downcase)
      vars << {"text_transform", tt.strip.downcase}
    end
    # font-style: italic — вариант-грифы движка; normal — дефолт, молча
    if (fst = inh.font_style) && fst.strip.downcase == "italic"
      vars << {"font_style", "italic"}
    end
    # text-decoration: line-through/underline (комбинируются) — декор
    # ранов метки (HTML <s>/<del>/<u>); none — дефолт, молча
    if (td = inh.text_decoration) &&
       (d = td.strip.downcase) && !d.empty? && d != "none"
      parts = {"underline", "line-through"}.select { |k| d.includes?(k) }
      vars << {"text_decoration", parts.join(" ")} unless parts.empty?
    end
    vars.concat(extra)
    vars
  end

  # letter-spacing CSS → px: "3px"/"-0.19"/".04em" (em — от font-size
  # каскада); nil — не парсится
  def parse_spacing_px(v : String, font_size : String?) : Float64?
    v = v.strip.downcase
    return nil if v.empty? || v == "normal"
    if v.ends_with?("em")
      return nil unless (fs = font_size.try { |f| parse_font_px(f) })
      mult = v[0...-2].to_f?
      mult ? mult * fs : nil
    else
      v.sub("px", "").to_f?
    end
  end

  # класс текстового БЛОКА (div.input и т.п.): label-вары + box-хром
  # собственного контейнера (рамка/фон/паддинги/скругление) на одном
  # классе — `.gN` рисует рамку бокса, `.gN.label` — шрифт метки.
  # Текст-only div без элементарных детей идёт путём emit_text_block
  # и раньше терял box-хром (поле ввода без рамки — только текст).
  # Ключ дедупа — box+label с префиксом секции: не пересекается с
  # чисто label-классами text_class и box-классами emit_container.
  #
  # Паддинг в label-правиле зануляется ЯВНО: движковый резолв
  # `.gN.label` мержит префикс `.gN` (правило самого бокса), без
  # нуля метка применяла box-паддинг второй раз — поля ввода
  # получали двойные 12+12 по вертикали и +14 слева.
  def block_class(n : XML::Node, own : Inh,
                  strip_cross_autos : Bool = false) : String?
    lvars = label_vars(own, overflow_vars(n))
    _attrs, box_vars, _dir, _rest = box_style(@cascade.computed(n), own,
                                              strip_cross_autos)
    return nil if lvars.empty? && box_vars.empty?
    if box_vars.any? { |k, _| k == "padding" || k.starts_with?("padding.") }
      lvars += [{"padding.top", "0"}, {"padding.right", "0"},
                {"padding.bottom", "0"}, {"padding.left", "0"}]
    end
    # CSS-анимация текстового блока едет и в label-правило: keyframes
    # проигрываются на владельце декларации — сам h2 (label) анимирует
    # цвет/шрифт (Widget#apply_keyframes видит трек только в СОБСТВЕН-
    # ном правиле: resolve_scoped не наследует animation с префикса
    # .gN бокса), а translate/rotate-кадры — бокс-обёртка .gN
    @cascade.computed(n).each do |d|
      if d.prop == "animation" && !d.value.strip.empty?
        lvars << {"animation", %("#{d.value.strip}")}
      end
    end
    key = box_vars.map { |k, v| {"box:#{k}", v} } + lvars
    name = @gen.class_for(key)
    @gen.register(name, box_vars, lvars, [] of {String, String})
    name
  end

  # overflow-часть собственных деклараций текстового блока: браузер
  # обрезает nowrap-текст по overflow:hidden; text-overflow:ellipsis —
  # настоящее усечение с «…» (движок: Fonts#fit по доступной ширине
  # nowrap-метки)
  def overflow_vars(n : XML::Node) : Array({String, String})
    vars = [] of {String, String}
    @cascade.computed(n).each do |d|
      if {"overflow", "overflow-x", "overflow-y"}.includes?(d.prop) &&
         d.value.strip == "hidden"
        vars << {"overflow", "hidden"}
      elsif d.prop == "text-overflow" && d.value.strip == "ellipsis"
        vars << {"text_overflow", "ellipsis"}
      end
    end
    vars
  end

  # стили элемента-контейнера → box-атрибуты + ecss box-правило.
  # strip_cross_autos — не эмитить margin-left/right:auto (кросс-осе-
  # вое центрирование делает обёртка center_wrap; внутри её flex-
  # строки авто-маржины были бы главными и мешали бы justify)
  def box_style(decls : Array(Decl), inh : Inh,
                strip_cross_autos : Bool = false) : {Array({String, String}), Array({String, String}), String?, Array(Decl)}
    attrs = [] of {String, String}
    vars = [] of {String, String}
    direction = nil
    rest = [] of Decl
    decls = expand_shorthands(decls)
    decls.each do |d|
      case d.prop
      when "display"
        if d.value.includes?("flex")
          direction ||= "row"
        end
      when "flex-direction"
        direction = d.value.strip
      when "flex-wrap"
        if direction
          wrap = d.value.strip
          attrs << {"wrap", wrap == "wrap" ? "wrap" : "nowrap"} \
            unless wrap == "nowrap"
        end
      when "align-items"
        if (v = flex_val(d.value)) && direction
          attrs << {"align", v}
        end
      when "justify-content"
        if (v = flex_val(d.value)) && direction
          attrs << {"justify", v}
        end
      when "gap"
        # CSS-значение с суффиксом px («gap: 5px») — как flush_run:
        # голый to_f? суффикс не парсит, гэп молча терялся
        if (n = d.value.sub("px", "").to_f?)
          attrs << {"gap", n.round(1).to_s}
        end
      when "padding-top" then side(vars, "top", d)
      when "padding-bottom" then side(vars, "bottom", d)
      when "padding-left" then side(vars, "left", d)
      when "padding-right" then side(vars, "right", d)
      when "margin-top" then margin_side(vars, "top", d)
      when "margin-bottom" then margin_side(vars, "bottom", d)
      when "margin-left"
        margin_side(vars, "left", d) unless strip_cross_autos &&
                                          d.value.strip == "auto"
      when "margin-right"
        margin_side(vars, "right", d) unless strip_cross_autos &&
                                           d.value.strip == "auto"
      when "font-size", "font-weight", "color", "font-family", "flex",
           "letter-spacing", "text-transform", "font-style",
           "text-overflow", "text-indent"
        # текстовый контекст / flex-факторы — обрабатываются отдельно
        # (background контейнера — ниже, в box-вары): letter-spacing /
        # text-transform / font-style наследуются через Inh → label_vars,
        # text-overflow — через overflow_vars текстового блока
      when "animation"
        # CSS-анимация: имя/длительность/итерации/easing — движок
        # парсит шортканд (Keyframes::Spec.from_vars), трек — в @keyframes
        vars << {"animation", %("#{d.value.strip}")}
      when "background"
        if (col = parse_color(d.value))
          vars << {"background", col}
        end
      when "background-gradient"
        # полный CSS-градиент — движковый ключ, значение как есть
        # (ecss-парсер сам разберёт linear/radial-gradient)
        vars << {"background-gradient", d.value.strip}
      when "box-shadow"
        shadow_vars(d.value, vars)
      when "overflow", "overflow-y", "overflow-x"
        vars << {"overflow", d.value.strip} if d.value.strip == "hidden"
      when "z-index"
        if (n = d.value.to_i?)
          vars << {"z", n.to_s}
        end
      when "position"
        v = d.value.strip
        # `sticky` passes through verbatim: the engine's Ui#box speaks
        # it natively (Ui#sticky_shift — the flow slot kept, the box
        # floating to the scrollport's edge while its natural position
        # crosses it), so the browser's sticky footer/header converts
        # 1:1. The `top`/`bottom` insets ride their own decl handlers.
        if {"fixed", "absolute", "relative", "sticky"}.includes?(v)
          vars << {"position", v}
        end
      when "top", "left", "right", "bottom"
        if (l = parse_len(d.value))
          vars << {d.prop, l}
        end
      when "border-radius"
        if d.value.strip == "50%"
          # круг/эллипс — капсула движка (border-radius: 50%)
          vars << {"rounding", "capsule"}
        elsif (n = d.value.sub("px", "").to_f?)
          vars << {"rounding", n.round(1).to_s}
        end
      when "aspect-ratio"
        # W/H (или одно число) → числовой ratio: известная ось
        # подразумевает вторую (движок, Ui#box aspect_ratio)
        parts = d.value.split('/')
        if (a = parts[0]?.try(&.to_f?)) && a > 0
          b = parts[1]?.try(&.to_f?)
          vars << {"aspect_ratio", b && b > 0 ? (a / b).round(3).to_s : a.round(3).to_s}
        end
      when "opacity"
        # 0..1 → альфа поддерева (движок, paint-only)
        if (n = d.value.to_f?)
          vars << {"opacity", n.round(3).to_s}
        end
      when "transform-origin"
        # точка поворота CSS-трансформа: движковый ключ (ecss парсит
        # TransformOrigin, резолв на боксе против его rect — % и px).
        # Без `transform` (статического или из @keyframes-оверлея)
        # ключ инертен — поэтому переносим всегда: круговой текст
        # (rotate-треки меток вокруг общего центра) без него не собрать
        vars << {"transform-origin", d.value.strip}
      when "grid-template-columns"
        # grid repeat(N, 1fr) → flex-grid движка (N равных треков);
        # прочие grid-выражения не поддерживаются
        if (m = d.value.match(/repeat\(\s*(\d+)\s*,\s*1fr\s*\)/))
          attrs << {"grid", m[1]}
          direction ||= "row"
        end
      when "align-self"
        # per-child выравнивание во flex-контейнере — на flex-item
        # (маркер читается в emit_container, как data-grow)
        if (v = flex_val(d.value))
          attrs << {"data-align", v}
        end
      when "text-decoration"
        # наследуемый декор ранов метки: едет каскадом Inh →
        # label_vars (`.gN.label` text_decoration); на контейнере сам
        # не действует — молча
        nil
      when "content"
        # content: '' — пустой псевдо-бокс (кноб тумблера): сам бокс
        # рисуется из width/height/background; текстовый content
        # в мокапах не встречается — молчим для пустого
        note "approx: content #{d.value.strip}" unless d.value.strip.empty? || d.value.strip == "''" || d.value.strip == %q("")
      when "line-height",
           "transform", "transition", "flex-basis",
           "max-width", "max-height", "min-width",
           "user-select", "vertical-align", "word-break", "visibility",
           "pointer-events", "list-style", "border-style",
           "object-fit", "box-sizing",
           "touch-action", "-webkit-font-smoothing", "scroll-behavior"
        note "ignored: #{d.prop}" unless d.value == "0"
      when "cursor"
        # CSS `cursor` — ОС-курсор при ховере элемента: движок читает
        # вар (`StyleVars#cursor?` → `CursorIcon.parse?`) и ставит
        # иконку, пока указатель над боксом (HTML 1:1: .iconbtn и пр.)
        v = d.value.strip
        vars << {"cursor", v} unless v.empty? || {"auto", "inherit", "unset", "default"}.includes?(v)
      when "outline", "text-align", "white-space"
        # outline: none — движок фокус-рамок и не рисует;
        # text-align/white-space — потребляются текстовым путём
      when "stroke-width"
        if (n = d.value.sub("px", "").to_f?) && n > 0
          vars << {"stroke_width", n.to_i.to_s}
        end
      when "stroke-color"
        # цвет мог прийти из шортканда border-<side>, а здесь перекрыт
        # отдельным border-color (`.tab.active`): последнее объявление
        # выигрывает — как в CSS-каскаде
        if (col = parse_color(d.value))
          vars.reject! { |k, _| k == "stroke" }
          vars << {"stroke", col}
        end
      when "stroke-width-top", "stroke-width-right",
           "stroke-width-bottom", "stroke-width-left"
        side = d.prop.split('-')[2]
        if (n = d.value.sub("px", "").to_f?)
          vars << {"stroke_width.#{side}", n.round(1).to_s}
        end
      when "min-height"
        if (n = d.value.sub("px", "").to_f?)
          vars << {"min_height", n.round(1).to_s}
        end
      when "width", "height"
        if (l = parse_len(d.value)) && l != "0"
          vars << {d.prop, l}
        end
      else
        note "unknown: #{d.prop}"
      end
    end
    # display:none — вырежется выше
    {attrs, vars, direction, rest}
  end

  def side(vars, key : String, d : Decl) : Nil
    if (n = d.value.sub("px", "").to_f?)
      vars << {"padding.#{key}", n.round(1).to_s}
    end
  end

  # margin → ecss margin.<side>: px → число, % остаётся строкой
  # (движковый StyleLength; анимируется keyframes-ами); `auto` —
  # flex auto-margin на главной оси: движок распределяет на него
  # свободное место строки (sticky-футер `.bottombar {
  # margin-top: auto }` прижимается к низу колонки)
  def margin_side(vars, key : String, d : Decl) : Nil
    v = d.value.strip
    if v == "auto"
      vars << {"margin.#{key}", "auto"}
    elsif (l = parse_len(v)) && l != "0"
      vars << {"margin.#{key}", l}
    end
  end

  # кросс-осевые auto-маржины (margin-left И margin-right: auto —
  # блочное `margin: 0 auto`, шортканды уже развёрнуты): CSS
  # центрует элемент поперёк. Движок понимает auto только на
  # главной оси flex — конвертер переносит это в flex-item
  # align=center (маркер data-align, см. emit_children)
  def cross_margin_auto?(decls : Array(Decl)) : Bool
    d = expand_shorthands(decls)
    d.any? { |x| x.prop == "margin-left" && x.value.strip == "auto" } &&
      d.any? { |x| x.prop == "margin-right" && x.value.strip == "auto" }
  end

  # box-shadow: X Y BLUR SPREAD COLOR [inset] → shadow.* ключи.
  # Длины — с px-суффиксом («0 0 0 3px»): голый to_f? их не парсит,
  # и ВСЯ геометрия тени вырождалась в нули. 4-я длина — SPREAD:
  # ореол `0 0 0 3px #d1fae5` у .dot.on (движковый ShadowCmd умеет);
  # без него «двойной» кружок статуса становился одиночным.
  # Многослойные тени (запятая вне rgb()) — первый слой: один
  # ShadowCmd на бокс.
  def shadow_vars(v : String, vars) : Nil
    parts = shadow_first_layer(v).split
    inset = parts.delete("inset") != nil
    color = parts.find { |p| p.starts_with?('#') || p.starts_with?("rgb") }
    nums = parts.reject { |p| p == color }
      .map { |p| parse_len(p).try(&.to_f?) }.compact
    return unless color && (col = parse_color(color))
    vars << {"shadow.color", col}
    vars << {"shadow.x", (nums[0]? || 0.0).to_s}
    vars << {"shadow.y", (nums[1]? || 0.0).to_s}
    vars << {"shadow.blur", (nums[2]? || 0.0).to_s}
    vars << {"shadow.spread", (nums[3]? || 0.0).to_s}
    vars << {"shadow.inset", "true"} if inset
  end

  # первый слой box-shadow: разделитель — запятая ВНЕ rgb()/rgba()
  def shadow_first_layer(v : String) : String
    depth = 0
    v.each_char_with_index do |c, i|
      return v[0...i].strip if c == ',' && depth == 0
      depth += 1 if c == '('
      depth -= 1 if c == ')'
    end
    v.strip
  end

  def flex_val(v : String) : String?
    case v.strip
    when "flex-start", "start" then "start"
    when "center"              then "center"
    when "flex-end", "end"     then "end"
    when "stretch"             then "stretch"
    when "space-between"       then "space-between"
    when "space-around", "space-evenly" then "start" # аппроксимация
    else                            nil
    end
  end

  def hidden?(decls : Array(Decl)) : Bool
    decls.any? { |d| d.prop == "display" && d.value.includes?("none") } ||
      decls.any? { |d| d.prop == "visibility" && d.value.includes?("hidden") }
  end

  def collect_text(n : XML::Node) : String
    String.build do |acc|
      collect_into(n, acc)
    end.strip
  end

  def collect_into(n : XML::Node, acc : IO) : Nil
    n.children.each do |c|
      if c.text?
        acc << c.content
      elsif c.element? && INLINES.includes?(c.name)
        collect_into(c, acc)
      end
    end
  end

  # главный обход: элемент → виджет(ы). stretch_width — родитель
  # flex-column: CSS растягивает детей поперёк (кнопки на всю ширину).
  # strip_cross_autos — кросс-осевые `margin:…auto` снимаются с
  # собственного класса элемента (обёртка center_wrap центрует его
  # justify'ем; во flex-строке авто-маржины стали бы главными)
  def emit_element(n : XML::Node, inh : Inh,
                   stretch_width : Bool = false,
                   strip_cross_autos : Bool = false) : Array(ENode)
    name = n.name.downcase

    decls = @cascade.computed(n)
    return [] of ENode if hidden?(decls)

    own = inh.merged(decls)

    case name
    when "button", "a"
      if name == "a" && !classes_of(n).includes?("btn")
        return emit_inline_run_item(n, own) # обычная ссылка — как inline
      end
      wrap = box_for(decls, own, "buttonish", stretch_width,
                     strip_cross_autos: strip_cross_autos)
      btn = wrap.add("button", text: collect_text(n))
      # svg-дети кнопки — иконки (HTML `<a class="btn"><svg/> Текст</a>`):
      # движок берёт первый <svg> в <button> как ведущую иконку
      # (Button#icon), цвет — currentColor кнопки
      elements(n).each do |c|
        case c.name.downcase
        when "svg"
          cdecls = @cascade.computed(c)
          btn << emit_svg(c, cdecls, own.merged(cdecls))
        when "br"
          note "ignored: <br>"
        else
          # inline-текст уже собран в text (collect_text); прочие
          # дети выпадают из словаря кнопки — в отчёт, не молча
          note "button: дочерний <#{c.name}> вне svg-канала — пропущен" \
            unless INLINES.includes?(c.name.downcase)
        end
      end
      # href="#main/…" → навигация роутера: якорная ссылка HTML
      # конвертируется в on_click (каркас ходит по витрине)
      if (href = n["href"]?) && href.starts_with?('#') && href.size > 1
        btn.attr("on_click", "nav:#{href[1..]}")
      end
      [wrap]
    when "input"
      # part "text_edit" — движковый style_class TextEdit: хром
      # поля живёт в правиле `.gN.text_edit` (см. box_for)
      wrap = box_for(decls, own, "inputish", part: "text_edit")
      inp = ENode.new("input")
      inp.attr("password", "true") if n["type"]? == "password"
      inp.attr("hint", n["placeholder"]?) if n["placeholder"]?
      # HTML value → слот+bind: поле показывает значение, как браузер
      if (bkey = input_bind(n))
        inp.attr("bind", bkey)
      end
      wrap << inp
      [wrap]
    when "textarea"
      wrap = box_for(decls, own, "inputish", part: "textarea")
      ta = wrap.add("textarea", rows: (n["rows"]? || "2"))
      [wrap]
    when "select"
      wrap = box_for(decls, own, "inputish", part: "combo")
      opts = elements(n).map { |o| collect_text(o) }.join("¦")
      wrap.add("combo", options: opts)
      [wrap]
    when "svg"
      # textPath внутри — нативный text-path виджет (до растровой ветки)
      [emit_text_path(n, decls, own) || emit_svg(n, decls, own)]
    when "img"
      [emit_media(n, decls, own)]
    when "br"
      note "ignored: <br>"
      [] of ENode
    when "hr"
      [ENode.new("separator")]
    when "table"
      note "table → вертикальный стек строк"
      emit_children(n, own)
    when "tr", "tbody", "thead", "tfoot"
      row = ENode.new("box")
      row.attr("flex", "true")
      row.attr("direction", "row")
      row.attr("gap", "8")
      elements(n).each { |c| emit_element(c, own).each { |w| row << w } }
      [row]
    when "ul", "ol"
      note "list → стек" if name == "ol"
      emit_children(n, own)
    else
      # контейнер или блочный текст
      if BLOCK_TEXT.includes?(name) || (name == "div" && elements(n).empty? &&
                                         !collect_text(n).empty? &&
                                         n.children.all? { |c|
                                           c.text? || (c.element? && INLINES.includes?(c.name.downcase))
                                         })
        emit_text_block(n, own, strip_cross_autos)
      else
        emit_container(n, own, decls, strip_cross_autos)
      end
    end
  end

  # div/h1/p с текстом → box(class)+label; класс несёт и box-хром
  # блока (рамка/фон div.input), и шрифт метки (.gN / .gN.label)
  def emit_text_block(n : XML::Node, own : Inh,
                      strip_cross_autos : Bool = false) : Array(ENode)
    text = collect_text(n)
    return [] of ENode if text.empty?
    wrap = ENode.new("box")
    wrap.attr("rounding", "0")
    if (cls = block_class(n, own, strip_cross_autos))
      wrap.attr("class", cls)
    end
    lbl = wrap.add("label", text: text)
    lbl.attr("wrap", "false") if nowrap_value(own.whitespace)
    # весь текст блока обёрнут в <s>/<del>/<strike> (HTML-семантика
    # 1:1), либо CSS text-decoration на блоке — метка блока
    # зачёркивается/подчёркивается целиком; смешанные раны внутри
    # одного блока конвертер не делит — это ручная разметка exml
    if (td = own.text_decoration.try(&.strip.downcase)) && !td.empty? && td != "none"
      lbl.attr("strike", "true") if td.includes?("line-through")
      lbl.attr("underline", "true") if td.includes?("underline")
    end
    lbl.attr("strike", "true") if block_struck?(n)
    # align метки: CSS text-align (наследуемый, едет в Inh — own уже
    # смержен с декларациями самого n) либо justify-content
    # текст-онли flex-строки (единственный ребёнок = текст)
    if (a = text_align_value(own.text_align) || justify_text_align(n))
      lbl.attr("align", a)
    end
    [wrap]
  end

  # CSS text-align (значение свойства) → align метки
  def text_align_value(v : String?) : String?
    case v.try(&.strip)
    when "center"        then "center"
    when "right", "end"  then "right"
    when "left", "start" then "left"
    else nil
    end
  end

  # все непустые дети блока — <s>/<del>/<strike> (текст живёт внутри
  # них): метка блока зачёркивается целиком — HTML <p><s>…</s></p>
  # 1:1; смешанные раны («<s>старое</s> новое») — ручная разметка exml
  def block_struck?(n : XML::Node) : Bool
    kids = n.children.reject do |c|
      (c.text? && c.content.strip.empty?) || (c.element? && c.name.downcase == "br")
    end
    return false if kids.empty?
    kids.all? { |c| c.element? && {"s", "del", "strike"}.includes?(c.name.downcase) }
  end

  # display:flex + justify-content у текст-онли элемента: строка
  # позиционирует единственного текстового flex-предмета — для метки
  # это её align (`justify-content:center` ≡ текст по центру).
  # emit_text_block терял это: justify-content обрабатывает только
  # контейнерный путь (box_style)
  def justify_text_align(n : XML::Node) : String?
    decls = @cascade.computed(n)
    return nil unless decls.any? { |d| d.prop == "display" && d.value.includes?("flex") }
    case decls.find { |d| d.prop == "justify-content" }.try(&.value.strip)
    when "center"                  then "center"
    when "flex-end", "end", "right" then "right"
    else nil
    end
  end

  # контейнер: box с направлениями из flex
  def emit_container(n : XML::Node, own : Inh, decls : Array(Decl),
                     strip_cross_autos : Bool = false) : Array(ENode)
    box_attrs, vars, direction, _rest = box_style(decls, own, strip_cross_autos)
    box = ENode.new("box")
    # rounding=0 явно: exml-дефолт 6 у не-flex боксов, а CSS-див без
    # border-radius квадратен (rounding из класса сильнее аргумента)
    box.attr("rounding", "0")
    flex = decls.any? { |d| d.prop == "display" && d.value.includes?("flex") } ||
           box_attrs.any? { |k, _| k == "grid" } # grid → flex-grid движка
    if flex
      box.attr("flex", "true")
      box.attr("direction", (direction == "column" ? "column" : "row"))
    else
      box.attr("direction", "column")
    end
    box_attrs.each { |k, v| box.attr(k, v) }
    cls : String? = nil
    unless vars.empty?
      name = @gen.class_for(vars)
      @gen.register(name, vars, [] of {String, String}, [] of {String, String})
      box.attr("class", name)
      cls = name
    end
    # псевдо-правила (:last-child-дивайдеры, ::after-кноб тумблера) —
    # на тот же класс
    attach_qualified(cls, n) unless ENV["H2E_NO_QUALIFIED"]?
    # hover-правила предка (`.tile:hover .tile-name`) — тоже
    attach_hover(cls, n)

    # дети; flex:1 → обернуть в flex-item (grow + basis из шортханда);
    # align-self → flex-item с align (per-child выравнивание, CSS)
    emit_children(n, own).each do |w|
      # per-child: вычисляем ЗАНОВО обе метки — блочная переменная
      # сохраняется между итерациями, и короткое замыкание || оставляло
      # бы al со значением ПРОШЛОГО ребёнка (use-after-free на строке
      # из его attrs после reject!)
      grows = child_grows?(w)
      al = w.attr?("data-align")
      if grows || al
        fi = ENode.new("flex-item")
        fi.attr("grow", w.attr?("data-grow") || "0")
        if (b = w.attr?("data-basis"))
          # % (или px-строка) — движковый StyleLength-базис
          fi.attr("basis", b)
        end
        fi.attr("align", al) if al
        fi << w
        # служебные data-* маркеры не идут в exml
        w.attrs.reject! { |k, _| k.starts_with?("data-") }
        box << fi
      else
        box << w
      end
    end
    [box]
  end

  def child_grows?(w : ENode) : Bool
    # помечено при обходе (см. emit_element → attr "data-grow")
    w.attrs.any? { |k, _| k == "data-grow" }
  end

  def elements(n : XML::Node) : Array(XML::Node)
    n.children.select(&.element?).to_a
  end

  # дети узла: блочные элементы + inline-раны
  # a.btn — КНОПКА (блочная), не inline-текст: она должна попасть
  # в emit_element (кнопка + href→nav), а не в текстовый ран
  def inlineish?(c : XML::Node) : Bool
    return false unless INLINES.includes?(c.name.downcase)
    return false if c.name.downcase == "a" && classes_of(c).includes?("btn")
    # inline-тег с display:flex — КОНТЕЙНЕР (span.status: кружок .dot +
    # подпись .st), не текстовый ран: ран сплющит детей в одну метку,
    # и визуальные пустышки-дети (кружок) выпадут — пусть идёт
    # обычным путём emit_element → emit_container
    return false if @cascade.computed(c).any? { |d|
      d.prop == "display" && d.value.includes?("flex")
    }
    true
  end

  def emit_children(n : XML::Node, own : Inh) : Array(ENode)
    widgets = [] of ENode
    run = [] of XML::Node # текст и inline-элементы подряд
    # родитель n — flex-column? (CSS align-items: stretch → кнопки
    # на всю ширину). flex без direction — row, там не растягиваем.
    pdecls = @cascade.computed(n)
    pflex = pdecls.any? { |d| d.prop == "display" && d.value.includes?("flex") }
    pdir = pdecls.find { |d| d.prop == "flex-direction" }.try(&.value) || "row"
    # gap flex-родителя-строки: inline-дети рана — его flex-предметы
    # (span.tab в .tabs), между ними в CSS действует его gap; для
    # обычного потока остаётся аппроксимация пробела (3)
    run_gap : Float64? = nil
    # align-items той же строки: в CSS у inline-детей flex-строки
    # обёртки-рана НЕТ — они прямые flex-предметы, выравнивается
    # КАЖДЫЙ. Синтетический run-бокс обязан повторить align, иначе
    # фикс-высотные предметы (кружок .dot 9×9 в .status) прижимаются
    # к верху и уезжают вверх относительно текста
    run_align : String? = nil
    # text-align БЛОЧНОГО родителя центрует inline-контент его строк
    # (`text-align:center` карточки — бейдж-«не добавлено» в ране):
    # run-бокс — это строка блока, justify расставляет предметы в
    # ней. Flex-родителю не даём: его inline-дети — flex-предметы, их
    # позиционирует justify-content, text-align не про это
    run_justify : String? = nil
    # wrap рана: inline-дети flex-строки — её flex-предметы, перено-
    # сятся только при flex-wrap: wrap у САМОГО контейнера (CSS) —
    # захардкоженный wrap рвал строки вида «имя + бейдж» там, где
    # браузер держит их на одной линии (бейдж уезжал под имя);
    # блочный родитель — ран моделирует строку инлайн-потока, текст
    # переносится по природе
    run_wrap = true
    if pflex && !pdir.includes?("column")
      run_wrap = pdecls.any? { |d| d.prop == "flex-wrap" && d.value.strip == "wrap" }
    end
    if pflex && !pdir.includes?("column")
      pdecls.find { |d| d.prop == "gap" }.try do |d|
        run_gap = d.value.split.first?.try(&.sub("px", "").to_f?)
      end
      pdecls.find { |d| d.prop == "align-items" }.try do |d|
        run_align = flex_val(d.value)
      end
    else
      # text-align БЛОЧНОГО родителя центрует inline-контент его строк
      # (`text-align:center` карточки — бейдж «не добавлено» в ране):
      # run-бокс — это строка блока, justify расставляет предметы в
      # ней. Flex-родителю не даём: его inline-дети — flex-предметы, их
      # позиционирует justify-content/align-items, а text-align двигает
      # только текст ВНУТРИ них
      unless pflex
        case own.text_align.try(&.strip)
        when "center"       then run_justify = "center"
        when "right", "end" then run_justify = "end"
        end
      end
    end
    # блок с «margin: 0 auto»-ребёнком не трогаем: центрирование
    # делает обёртка-строка (см. emit_children / center_wrap),
    # контейнер остаётся обычной колонкой — движок применяет
    # ecss-margin только у не-flex детей
    stretch = pflex && pdir.includes?("column")
    n.children.each do |c|
      if c.text?
        run << c if c.content.strip.size > 0
      elsif c.element?
        if inlineish?(c)
          run << c
        else
          flush_run(run, own, widgets, run_gap, run_align, run_justify, run_wrap)
          run = [] of XML::Node
          decls = @cascade.computed(c)
          own_c = own.merged(decls)
          # `flex:1` у ребёнка flex-строки — рост по ГЛАВНОЙ (горизон-
          # тальной) оси: обёртку-слот движок растянет, а хром кнопки
          # живёт на виджете — без min_width:100% пилюля hug-контент
          # в широкой ячейке (узкие «Сохранить»/«Отмена» в модале).
          main_grow = pflex && !pdir.includes?("column") &&
                      decls.any? do |d|
                        next false unless d.prop == "flex"
                        f = d.value.split.first? || ""
                        f == "auto" || f.to_f?.try(&.>(0.0))
                      end
          # `margin: 0 auto` — кросс-осевое центрирование РЕБЁНКА
          # (строки-родителя нет: там это главная ось, движок умеет
          # сам): обёртка-строка justify=center, авто-маржины с
          # ребёнка снимаются (strip_cross_autos — во flex-строке
          # они стали бы главными и двигали бы предмет),
          # вертикальные маржины переезжают на обёртку
          cross_auto = !(pflex && !pdir.includes?("column")) &&
                       cross_margin_auto?(decls)
          ws = emit_element(c, own_c, stretch || main_grow, cross_auto)
          wrapped = cross_auto ? center_wrap(ws, decls) : ws
          wrapped.each { |w| mark_grow(w, decls); widgets << w }
        end
      end
    end
    flush_run(run, own, widgets, run_gap, run_align, run_justify, run_wrap)
    widgets
  end

  # обёртка кросс-осевого центрирования (`margin: 0 auto` у ребёнка
  # блока): строка justify=center на всю ширину родителя. Вертикальные
  # маржины ребёнка переезжают на обёртку — движок применяет
  # ecss-margin только у не-flex детей, внутри строки он бы
  # потерялся; авто-маржины ребёнка уже сняты (emit_element со
  # strip_cross_autos)
  def center_wrap(ws : Array(ENode), decls : Array(Decl)) : Array(ENode)
    return ws if ws.empty?
    row = ENode.new("box")
    row.attr("flex", "true")
    row.attr("direction", "row")
    row.attr("justify", "center")
    mvars = [] of {String, String}
    expand_shorthands(decls).each do |d|
      case d.prop
      when "margin-top"    then margin_side(mvars, "top", d)
      when "margin-bottom" then margin_side(mvars, "bottom", d)
      end
    end
    unless mvars.empty?
      name = @gen.class_for(mvars.map { |k, v| {"box:#{k}", v} })
      @gen.register(name, mvars, [] of {String, String}, [] of {String, String})
      row.attr("class", name)
    end
    ws.each { |w| row << w }
    [row]
  end

  # CSS flex-шортханд → данные для <flex-item>:
  #   flex: 1            → grow 1, shrink 1, basis 0%   (не auto!)
  #   flex: 1 1 0        → то же
  #   flex: 2 1 100px    → grow 2, basis явный
  #   flex: auto         → grow 1, basis auto (натуральный)
  #   flex: none         → без grow
  # `basis: 0%` — ключевая часть семантики: grow-колонка стартует с
  # нуля и растёт в СВОБОДНОЕ место, а не с натурального размера —
  # иначе ряд переполняется и shrink режет соседей (бейдж/проценты
  # переносятся по буквам).
  def mark_grow(w : ENode, decls : Array(Decl)) : Nil
    if (fdecl = decls.find { |d| d.prop == "flex" })
      parts = fdecl.value.split
      first = parts.first? || ""
      if first == "auto"
        w.attr("data-grow", "1")
      elsif (g = first.to_f?) && g > 0
        w.attr("data-grow", g == g.round ? g.to_i.to_s : g.to_s)
        basis = parts[2]?
        w.attr("data-basis", basis ? basis : "0%")
      end
    end
  end

  # CSS flex-шортханд у inline-предмета рана (`.tree-name .badge {
  # flex: 0 0 auto}`, `.tree-cnt`): в CSS такие предметы не сжимаются
  # при переполнении строки — сжимается имя (с эллипсисом). Без
  # переноса шортханда движок резал ВСЕ предметы пропорционально —
  # бейдж ужимался, текст вылезал из плашки.
  def run_flex_item(decls : Array(Decl)) : ENode?
    fdecl = decls.find { |d| d.prop == "flex" } || return nil
    parts = fdecl.value.split
    fi = ENode.new("flex-item")
    case parts.first? || ""
    when "none"     then fi.attr("shrink", "0")
    when "auto"     then fi.attr("grow", "1")
    when "initial"  then return nil # дефолт движка: 0 1 auto
    else
      g = parts[0]?.try(&.to_f?) || return nil
      fi.attr("grow", g == g.round ? g.to_i.to_s : g.to_s)
      fi.attr("basis", parts[2]? || "0%")
      if (s = parts[1]?.try(&.to_f?))
        fi.attr("shrink", s == s.round ? s.to_i.to_s : s.to_s)
      end
    end
    fi
  end

  def flush_run(run : Array(XML::Node), own : Inh, widgets : Array(ENode),
               run_gap : Float64? = nil, run_align : String? = nil,
               run_justify : String? = nil, run_wrap : Bool = true) : Nil
    return if run.empty?
    box = ENode.new("box")
    box.attr("flex", "true")
    box.attr("direction", "row")
    # gap: flex-родителя (между его inline-предметами) или аппроксимация пробела
    box.attr("gap", (run_gap || 3).round(1).to_s)
    box.attr("wrap", "true") if run_wrap
    # выравнивание inline-предметов строки (см. emit_children): без
    # этого кружок .dot в .status прижат к верху рана, а не к центру
    box.attr("align", run_align) if run_align
    # text-align блока-родителя (см. emit_children): justify рана
    box.attr("justify", run_justify) if run_justify
    run.each do |c|
      if c.text?
        text = c.content.strip
        next if text.empty?
        if (cls = text_class(own))
          b = ENode.new("box")
          b.attr("class", cls)
          lbl = b.add("label", text: text)
          lbl.attr("wrap", "false") if nowrap_value(own.whitespace)
          box << b
        else
          lbl = box.add("label", text: text)
          lbl.attr("wrap", "false") if nowrap_value(own.whitespace)
        end
      else
        decls = @cascade.computed(c)
        own_c = own.merged(decls)
        emit_inline_run_item(c, own_c).each do |w|
          if (fi = run_flex_item(decls))
            fi << w
            box << fi
          else
            box << w
          end
        end
      end
    end
    widgets << box if box.children.size > 0
  end

  # inline-элемент (span/a/b) в ране: класс несёт и шрифт метки, и
  # box-хром элемента (подчёркивание вкладки — border-bottom у
  # span.tab, паддинги/фон у span.badge) — иначе inline с рамкой
  # терял прямоугольник, оставляя только текст
  def emit_inline_run_item(n : XML::Node, own : Inh) : Array(ENode)
    text = collect_text(n)
    if text.empty?
      # пустой inline — может быть чисто визуальным элементом (кружок
      # статуса .dot: width/height/background/border-radius, без текста):
      # хром бокса есть — бокс без метки (как пустой div в emit_container),
      # нет — действительно пустой, пропускаем
      _attrs, box_vars, _dir, _rest = box_style(@cascade.computed(n), own)
      visual = box_vars.any? { |k, _| {"background", "background-gradient",
                                        "rounding", "width",
                                        "height", "min_height",
                                        "aspect_ratio"}.includes?(k) ||
                                   k.starts_with?("shadow.") ||
                                   k.starts_with?("stroke") }
      return [] of ENode unless visual
      wrap = ENode.new("box")
      wrap.attr("rounding", "0")
      if (cls = block_class(n, own))
        wrap.attr("class", cls)
      end
      return [wrap]
    end
    wrap = ENode.new("box")
    # exml-движок дефолтит rounding не-flex бокса к 6 — CSS-див без
    # border-radius квадратен; rounding из класса (border-radius)
    # всё равно сильнее аргумента
    wrap.attr("rounding", "0")
    if (cls = block_class(n, own))
      wrap.attr("class", cls)
    end
    lbl = wrap.add("label", text: text)
    lbl.attr("wrap", "false") if nowrap_value(own.whitespace)
    # HTML <s>/<del>/<strike>/<u>: элементная семантика инлайна —
    # флаги декора метки (1:1: <s>name</s> → label strike)
    case n.name.downcase
    when "s", "del", "strike" then lbl.attr("strike", "true")
    when "u"                  then lbl.attr("underline", "true")
    end
    # CSS text-decoration инлайна — тот же декор каскадом
    if (td = own.text_decoration.try(&.strip.downcase)) && td != "none" && !td.empty?
      lbl.attr("strike", "true") if td.includes?("line-through")
      lbl.attr("underline", "true") if td.includes?("underline")
    end
    [wrap]
  end

  # svg → нативный <svg> виджет: сырая разметка 1:1 (NanoSVG),
  # currentColor — из CSS color контейнера; CSS opacity — в альфу
  # цвета (`.thumb svg { opacity: .55 }`)
  def emit_svg(n : XML::Node, decls : Array(Decl), own : Inh) : ENode
    source = n.to_s # полный svg-документ как есть
    # приоритет размеров: HTML-атрибут → CSS width/height → дефолт 24.
    # ВАЖНО: атрибут проверяется ЯВНО — голый parse_len("24") дефолта
    # возвращает "24.0" (не nil) и короткозамыкает || ДО CSS-правила:
    # svg с CSS `width: 50px` рендерился иконкой 24×24
    w = (aw = n["width"]?) ? parse_len(aw) : nil
    w ||= (decls.find { |d| d.prop == "width" }).try { |d| parse_len(d.value) }
    w ||= "24"
    h = (ah = n["height"]?) ? parse_len(ah) : nil
    h ||= (decls.find { |d| d.prop == "height" }).try { |d| parse_len(d.value) }
    h ||= w
    node = ENode.new("svg")
    node.attr("source", source)
    node.attr("width", w)
    node.attr("height", h)
    if (c = own.color) && (col = parse_color(c))
      if (op = decls.find { |d| d.prop == "opacity" }.try(&.value.to_f?)) &&
         op < 1.0
        col = apply_color_alpha(col, op)
      end
      node.attr("color", col)
    end
    node
  end

  # svg с <text><textPath href="#id"> → <box class> > <text-path>:
  # текст вдоль дуги — НЕРЕАСТРОВАЯ функциональность движка (виджет
  # TextPath: глифы по метрикам шрифта вдоль пути, как в браузере).
  # NanoSVG <text> игнорирует — растровый канал svg текст не несёт,
  # поэтому этот случай выделяется ДО emit_svg. Обёртка-box несёт
  # класс элемента: CSS-анимация svg (`.rotating-text svg { animation:
  # rotate 8s linear infinite }`) играет на боксе, глифы вращаются
  # композицией аффин (движковые transform-брекеты поверх пер-глифовых
  # матриц виджета).
  #
  # nil — в svg нет textPath (обычная растровая ветка emit_svg).
  def emit_text_path(n : XML::Node, decls : Array(Decl),
                     own : Inh) : ENode?
    text_el = find_el(n, "text") || return nil
    tp_el = find_el(text_el, "textpath") || return nil
    href = tp_el["href"]? || tp_el["xlink:href"]? || return nil
    path_id = href.lchop('#')
    path_el = find_el(n, "path", ->(el : XML::Node) { el["id"]? == path_id })
    return nil unless path_el && (d = path_el["d"]?)
    text = collect_text(tp_el)
    return nil if text.empty?

    # шрифт/цвет: CSS-правило <text> (каскад по элементу) → атрибуты
    # text_path-виджета; дефолты SVG — 16px, чёрный
    text_decls = @cascade.computed(text_el)
    fs = text_decls.find { |x| x.prop == "font-size" }
      .try { |x| parse_font_px(x.value) } ||
      (text_el["font-size"]?.try { |v| parse_font_px(v) })
    fill = text_decls.find { |x| x.prop == "fill" }.try { |x| parse_color(x.value) } ||
           (text_el["fill"]?.try { |v| parse_color(v) })
    # размеры: viewBox → квадрат источника; CSS width/height тоже
    # уважаем (`.rotating-text svg { width: 100% }` — проценты не
    # парсим, бокс обнимает виджет с его viewBox-размером)
    vb_w = vb_h = nil
    if (vb = n["viewBox"]?) && (parts = vb.split(/[\s,]+/).map(&.to_f?))
      vb_w, vb_h = parts[2]?, parts[3]?
    end
    w = vb_w || parse_len(n["width"]? || "") || "200"
    h = vb_h || parse_len(n["height"]? || "") || w

    node = ENode.new("text-path")
    node.attr("text", text)
    node.attr("path", d)
    node.attr("width", w.to_s)
    node.attr("height", h.to_s)
    node.attr("font-size", (fs || 16.0).to_s)
    node.attr("color", fill || "#36393a")
    if (so = tp_el["startOffset"]?) && (n = so.sub("%", "").to_f?)
      node.attr("start-offset", n.to_s)
    end
    if (tl = tp_el["textLength"]? || text_el["textLength"]?) && (v = tl.to_f?)
      node.attr("text-length", v.to_s)
    end
    if (la = tp_el["lengthAdjust"]? || text_el["lengthAdjust"]?)
      node.attr("length-adjust", la.strip == "spacingAndGlyphs" ? "glyphs" : "spacing")
    end

    # обёртка с классом: animation/transform-origin/position и пр. из
    # CSS самого svg-элемента едут в .gN обёртки (box_style)
    wrap = ENode.new("box")
    _attrs, box_vars, _dir, _rest = box_style(decls, own, false)
    unless box_vars.empty?
      name = @gen.class_for(box_vars.map { |k, v| {"box:#{k}", v} })
      @gen.register(name, box_vars, [] of {String, String},
        [] of {String, String})
      wrap.attr("class", name)
    end
    wrap << node
    note "svg textPath → text-path (#{text.size} символов)"
    wrap
  end

  # Первый элемент с именем `name` (рекурсивный обход), опционально
  # с предикатом. SVG-структуры плоские, порядок — исходный.
  private def find_el(n : XML::Node, name : String,
                      pred : (XML::Node -> Bool)? = nil) : XML::Node?
    elements(n).each do |c|
      if c.name.downcase == name && (pred.nil? || pred.call(c))
        return c
      end
    end
    elements(n).each do |c|
      if (r = find_el(c, name, pred))
        return r
      end
    end
    nil
  end

  # img → box-заглушка (иконка-плейсхолдер)
  def emit_media(n : XML::Node, decls : Array(Decl), own : Inh) : ENode
    w = parse_len(n["width"]? || "18") ||
        (decls.find { |d| d.prop == "width" }).try { |d| parse_len(d.value) } || "18"
    h = parse_len(n["height"]? || w) ||
        (decls.find { |d| d.prop == "height" }).try { |d| parse_len(d.value) } || w
    box = ENode.new("box")
    box.attr("width", w)
    box.attr("height", h)
    vars = [] of {String, String}
    if (c = own.color) && (col = parse_color(c))
      vars << {"background", col}
    end
    vars << {"rounding", "3"}
    name = @gen.class_for(vars)
    @gen.register(name, vars, [] of {String, String}, [] of {String, String})
    box.attr("class", name)
    note "svg/img → box-заглушка #{w}×#{h}"
    box
  end

  # обёртка для кнопок/инпутов (несёт класс, чтобы ecss скопировал их)
  # kind: "buttonish" (a/button) или "inputish" (input/select/textarea).
  # part — движковый style_class виджета для inputish (text_edit /
  # textarea / combo): хром инпута живёт в правиле `.gN.<part>`.
  # stretch_width: кнопка в flex-COLUMN контейнере — CSS растягивает
  # детей поперёк (align-items: stretch), а `flex:1` во flex-ROW —
  # по главной оси; в обоих случаях обёртка растянется в слот,
  # хрому кнопки нужен min_width: 100%.
  def box_for(decls : Array(Decl), own : Inh, kind : String,
              stretch_width : Bool = false,
              part : String? = nil,
              strip_cross_autos : Bool = false) : ENode
    wrap = ENode.new("box")
    _attrs, box_vars, _dir, _rest = box_style(decls, own, strip_cross_autos)
    # кнопки: фон/скругление/текст — в .gN.button; shadow.* — тоже на
    # виджет (Button читает StyleProp shadow.*, chrome-фильтр ниже их
    # с box-правила снимает — без этого тень кнопки терялась целиком)
    button_vars = box_vars.select { |k, _| {"background", "background-gradient",
                                             "rounding",
                                             "stroke", "stroke_width"}.includes?(k) ||
                                            k.starts_with?("stroke_width.") ||
                                            k.starts_with?("padding.") ||
                                            k.starts_with?("shadow.") }
    label_vars = [] of {String, String}
    if (fs = own.font_size) && (n = parse_font_px(fs))
      label_vars << {"font_size", n.round(1).to_s}
    end
    if (fw = own.font_weight) && (w = parse_weight(fw))
      label_vars << {"font_weight", w.to_s}
    end
    if (c = own.color) && (col = parse_color(c))
      label_vars << {"text_color", col}
    end
    if (ff = own.font_family) && !ff.empty?
      label_vars << {"font_family", %("#{ff}")}
    end
    if kind == "buttonish"
      # Хром кнопки живёт ТОЛЬКО на виджете (.gN.button): box-уровень —
      # лишь раскладка. Дубль фона на box давал «кнопку на фиолетовой
      # карточке» (двойной слой) и паддинг-рамку.
      chrome = ->(k : String) { {"background", "background-gradient",
                                 "rounding", "stroke",
                                 "stroke_width"}.includes?(k) ||
                                k.starts_with?("stroke_width.") ||
                                k.starts_with?("padding.") ||
                                k.starts_with?("shadow.") }
      box_layout_vars = box_vars.reject { |k, _| chrome.call(k) }
      # Текстовые вары — ТОЖЕ на виджет: Button читает цвет/шрифт
      # своей подписи через цепочку классов "gN.button"
      # (cascade_color("text_color") / effective_style), меток внутри
      # <button text> нет — .gN.label тут мёртвое правило.
      button_vars += label_vars
      label_vars = [] of {String, String}
      # размеры кнопки (.btn.block width:100%) — тоже на виджет
      size_keys = box_vars.select { |k, _| {"width", "min_width",
                                            "height", "min_height"}.includes?(k) }
      button_vars += size_keys
      box_layout_vars = box_layout_vars.reject { |k, _| {"width", "min_width",
                                                "height", "min_height"}.includes?(k) }
      # flex-column контейнер: поперечное растяжение (CSS stretch)
      if stretch_width &&
         !button_vars.any? { |k, _| {"width", "min_width"}.includes?(k) }
        button_vars << {"min_width", "100%"}
      end
      unless button_vars.empty?
        name = @gen.class_for(button_vars)
        @gen.register(name, box_layout_vars, label_vars, button_vars)
        wrap.attr("class", name)
      end
    else
      # Инпуты: хром — на ВИДЖЕТЕ, в правиле `.gN.<part>` (part —
      # движковый style_class: text_edit / textarea / combo), box-
      # уровень — только раскладка (как у кнопок). Фон виджеты ввода
      # читают ключом fill, background движком не читается. Хром на
      # самом `.gN` бокса (старая схема) протекал: резолв `.gN.<part>`
      # мержит префикс `.gN`, виджет красил рамку и паддинг поверх
      # бокса — двойная рамка и двойной паддинг поля.
      chrome = ->(k : String) { {"background", "rounding", "stroke",
                                 "stroke_width"}.includes?(k) ||
                                k.starts_with?("stroke_width.") ||
                                k.starts_with?("padding.") }
      size_keys = ->(k : String) { {"width", "min_width",
                                    "height", "min_height"}.includes?(k) }
      # тень виджеты ввода не читают — остаётся на box-правиле
      widget_vars = box_vars.select { |k, _| chrome.call(k) || size_keys.call(k) }
                            .map { |k, v| k == "background" ? {"fill", v} : {k, v} }
      # текстовые вары — тоже виджету: TextEdit читает шрифт поля
      # через ту же цепочку "gN.<part>"
      widget_vars += label_vars
      label_vars = [] of {String, String}
      box_layout_vars = box_vars.reject { |k, _| chrome.call(k) || size_keys.call(k) }
      # flex-column контейнер: поперечное растяжение (CSS stretch)
      if stretch_width &&
         !widget_vars.any? { |k, _| {"width", "min_width"}.includes?(k) }
        widget_vars << {"min_width", "100%"}
      end
      if part && !(widget_vars.empty? && box_layout_vars.empty?)
        # ключ дедупа с префиксами секций: не пересекается с
        # button- и block-классами того же набора вар
        key = widget_vars.map { |k, v| {"w:#{k}", v} } +
              box_layout_vars.map { |k, v| {"box:#{k}", v} }
        name = @gen.class_for(key)
        @gen.register(name, box_layout_vars,
          [] of {String, String}, [] of {String, String})
        @gen.register_part(name, part.not_nil!, widget_vars)
        wrap.attr("class", name)
      end
    end
    wrap
  end
end

# ── страница ───────────────────────────────────────────────────────

def build_page(id : String, html : String, conv : Conv, cascade : Cascade)
  doc = XML.parse("<root>#{html}</root>")
  root = doc.root.not_nil!

  page = ENode.new("page")
  page.attr("id", id)
  body = page.add("screen-body")
  # корневая колонка — FLEX на всю высоту экрана (как .app мока):
  # top-level flex:1 (напр. .splash) через <flex-item grow=1>
  # растягивается на остаток — justify/align центрируют контент
  col = body.add("box", direction: "column", flex: "true", height: "100%")
  # ФЛЕКС-ЦЕНТРИРОВАНИЕ body переносится на колонку (браузер: body —
  # flex-row c justify/align). Оси повёрнуты: горизонтальный
  # justify-content тела = CROSS колонки (align), вертикальный
  # align-items = MAIN (justify). Высота: `min-height: 100vh` внутри
  # screen-body (scroll) в `100%` не резолвится (неограниченный
  # регион) — эмитим vh от вьюпорта, иначе центрировать не в чем.
  bb = cascade.body_base
  if bb["display"]?.try(&.strip) == "flex"
    if (v = bb["align-items"]?).try(&.strip) == "center"
      col.attr("justify", "center")
    end
    if (v = bb["justify-content"]?).try(&.strip) == "center"
      col.attr("align", "center")
    end
    if /^100(vh|%)$/.matches?((bb["min-height"]? || bb["height"]?).to_s.strip)
      col.attr("height", "100vh")
    end
  end

  appbody = fill_flex_col(root, conv, cascade, col)
  {page, appbody}
end

# Наполняет flex-колонку контентом фрагмента (топ-узлы → виджеты) —
# общий путь дефолтной страницы и state-веток. Возвращает бокс,
# построенный для <div class="appbody"> (nil, если его нет): виджеты
# страницы заполняют именно его, чтобы не потерять паддинги appbody.
def fill_flex_col(root : XML::Node, conv : Conv, cascade : Cascade,
                  col : ENode) : ENode?
  base = cascade.body_base
  inh = Inh.new(base["font-size"]?, base["font-weight"]?, base["color"]?,
    base["font-family"]?, nil, base["white-space"]?)
  appbody : ENode? = nil

  root.children.select(&.element?).each do |top|
    decls = cascade.computed(top)
    own = inh.merged(decls)
    is_appbody = (top["class"]? || "").split.includes?("appbody")
    conv.emit_element(top, own).each do |w|
      appbody = w if is_appbody
      # flex:1 на верхнем уровне (напр. .splash) — растянуть на
      # остаток экрана: без этого центрирование не работает.
      # basis 0% — семантика шортханда (растёт в свободное место)
      fdecl = decls.find { |d| d.prop == "flex" }
      if fdecl && (g = (fdecl.value.split.first? || "").to_f?) && g > 0
        fi = ENode.new("flex-item")
        fi.attr("grow", g == g.round ? g.to_i.to_s : g.to_s)
        parts = fdecl.value.split
        fi.attr("basis", parts[2]? || "0%")
        fi << w
        col << fi
      else
        col << w
      end
    end
  end
  appbody
end

# state-ветка экрана: контент фрагмента состояния внутри
# <state-… in="<id>"> — без page-обёртки, вставляется в
# flex-колонку страницы рядом с present-веткой (state-тег прозрачен:
# дети попадают в колонку как flex-item'ы; гейт egui.cr читает слот
# "<id>_state"). Словарь состояний — как
# egui.cr STATE_WORDS / screens/gen.rb STATE_LABELS.
def build_state_branch(html : String, conv : Conv, cascade : Cascade,
                       state_in : String, sid : String) : ENode
  doc = XML.parse("<root>#{html}</root>")
  node = ENode.new("state-#{sid}")
  node.attr("in", state_in)
  fill_flex_col(doc.root.not_nil!, conv, cascade, node)
  node
end

def write_exml(path : String, page : ENode) : Nil
  File.write(path, String.build { |io|
    io << "<?xml version=\"1.0\"?>\n<exml>\n"
    page.render(io, "  ")
    io << "</exml>\n"
  })
end

# ── запуск ─────────────────────────────────────────────────────────

css_text = File.read(CSS_PATH)
rules, keyframes, skipped, qualified, hovers = parse_css(css_text)
cascade = Cascade.new(rules)
gen = ClassGen.new
conv = Conv.new(cascade, gen)
conv.qualified = qualified
conv.hover_rules = hovers

Dir.mkdir_p(File.join(OUT_DIR, "pages"))
Dir[File.join(OUT_DIR, "pages", "*.exml")].each { |f| File.delete(f) }

frag_files = Dir[File.join(HTML_DIR, "*.html")]
  .sort_by { |p| File.basename(p, ".html") }
abort "нет фрагментов в #{HTML_DIR}" if frag_files.empty?

# Группировка фрагментов по экрану (как to_exml.cr): NN-<id>.html —
# дефолт, NN-<id>.<state>.html — контент state-веток, виджеты страницы:
# NN-<id>.<pos>-<widget>.html / NN-<id>.<pos>-<widget>.<state>.html.
# Два прохода: дефолты первыми (алфавит ставит "14-tasks.01-…" раньше
# "14-tasks"), затем состояния экрана и виджеты к готовым группам.
record Wdg, pos : String, name : String, default : String,
  states : Array(Tuple(String, String)) = [] of Tuple(String, String)
record Frag, num : String, id : String, default : String,
  states : Array(Tuple(String, String)) = [] of Tuple(String, String),
  widgets : Array(Wdg) = [] of Wdg

groups = [] of Frag
by_id = {} of String => Int32
frag_files.each do |path|
  name = File.basename(path, ".html")
  num, rest = name.split("-", 2)
  next if rest.includes?('.')
  by_id[rest] = groups.size
  groups << Frag.new(num: num, id: rest, default: path)
end
frag_files.each do |path|
  name = File.basename(path, ".html")
  num, rest = name.split("-", 2)
  next unless rest.includes?('.')
  parts = rest.split(".")
  i = by_id[parts[0]]?
  abort "фрагмент #{name} без дефолтного фрагмента экрана #{parts[0]}" unless i
  # state-слово вне словаря egui.cr (STATE_WORDS): exml-парсер отвергнет
  # <state-…>-ветку (unknown state branch) — пропускаем фрагмент с
  # warning, сломанную разметку не эмитим. Экранное состояние выглядит
  # как parts.size==2 без дефиза в parts[1] (дефиз — это "pos-имя"
  # дефолтного фрагмента виджета), виджетное — как parts.size==3
  word = if parts.size == 3
           parts[2]
         elsif parts.size == 2 && !parts[1].includes?("-")
           parts[1]
         end
  if word && !STATE_WORDS.includes?(word)
    STDERR.puts "  · #{name}: состояние «#{word}» вне словаря STATE_WORDS " \
                "(#{STATE_WORDS.join('/')}) — фрагмент пропущен"
    next
  end
  if parts.size == 2 && STATE_WORDS.includes?(parts[1])
    groups[i].states << {parts[1], path}
  else
    # виджет: parts = [id, "pos-имя"(, state)]
    pos, wname = parts[1].split("-", 2)
    wid = groups[i].widgets.find { |w| w.name == wname }
    if wid
      abort "фрагмент #{name}: state-фрагмент виджета без дефолтного" if parts.size != 3
      wid.states << {parts[2], path}
    else
      states = parts.size == 3 ? [{parts[2], path}] : [] of Tuple(String, String)
      groups[i].widgets << Wdg.new(pos: pos, name: wname, default: path, states: states)
    end
  end
end

pages = [] of {String, ENode}
groups.each do |g|
  # in= у state-веток несёт ГОЛЫЙ ключ (гейт egui.cr читает "#{in}_state"),
  # слот сеется в slots.tsv полным именем <id>_state
  state_in = g.states.empty? ? nil : g.id

  # страница с виджетами: включённый вариант каждого виджета вырезается
  # из фрагмента (appbody остаётся пустым) — контент вернётся state-ветками
  # ниже, в бокс appbody (паддинги appbody не теряются)
  html = File.read(g.default)
  g.widgets.each do |w|
    included = [{nil.as(String?), w.default}] + w.states
    found = included.find { |_, p| html.includes?(File.read(p)) }
    abort "виджет #{g.id}/#{w.name}: вариант не найден во фрагменте страницы" unless found
    html = html.gsub(File.read(found[1]), "")
  end

  conv.begin_page(g.id)
  page, appbody_box = build_page("main/mock_#{g.id}", html, conv, cascade)
  col = page.children.find { |c| c.tag == "screen-body" }.not_nil!
            .children.find { |c| c.tag == "box" }.not_nil!

  # виджеты на свои места: stateless — дети бокса appbody; stateful —
  # ветки <state-… in="<id>_<widget>"> (гейт читает "<id>_<widget>_state")
  unless g.widgets.empty?
    dest = appbody_box.not_nil!
    g.widgets.sort_by(&.pos).each do |w|
      key = "#{g.id}_#{w.name}"
      if w.states.empty?
        conv.begin_page("#{g.id}.#{w.name}")
        doc = XML.parse("<root>#{File.read(w.default)}</root>")
        fill_flex_col(doc.root.not_nil!, conv, cascade, dest)
      else
        conv.begin_page("#{g.id}.#{w.name}")
        dest << build_state_branch(File.read(w.default), conv, cascade,
                                  key, "present")
        w.states.each do |sid, path|
          conv.begin_page("#{g.id}.#{w.name}.#{sid}")
          dest << build_state_branch(File.read(path), conv, cascade, key, sid)
        end
        # слот состояния: мокап-мир по умолчанию показывает present;
        # переключение — QS_STATES / set:-акция каркаса (mock_app)
        conv.seed_state_slot(key)
      end
    end
  end

  unless state_in.nil?
    # дефолтный контент — в <state-present>, ветки состояний рядом:
    # state-тег прозрачен, дети попадают в flex-колонку как и прежде
    present = ENode.new("state-present")
    present.attr("in", state_in)
    col.children.each { |c| present << c }
    col.children.clear
    col << present
    g.states.each do |sid, path|
      conv.begin_page("#{g.id}.#{sid}")
      col << build_state_branch(File.read(path), conv, cascade,
                                state_in, sid)
    end
  end
  # имя выхода — родное из фрагмента (NN-<id>[.<state>] не сдвигает
  # нумерацию последующих экранов, выравнено с каталогом screens/)
  out_path = File.join(OUT_DIR, "pages", "#{g.num}-#{g.id}.exml")
  write_exml(out_path, page)
  pages << {g.id, page}
  puts "  · #{g.id}#{g.states.empty? ? "" : " (+#{g.states.size} state)"}"
end

# слоты состояний: мокап-мир по умолчанию показывает present;
# переключение — QS_STATES / set:-акция каркаса (mock_app).
# Пишутся ВМЕСТЕ с value-слотами input'ов в конце прогона (один файл).
state_groups = groups.reject(&.states.empty?)

# витрина: как у проектного DSL-конвертера — app-bar + card-list/tile
# с разделителями. mock_app знает дизайн-виджеты (src/ui/widgets.cr)
# независимо от конвертера, классы app_bar/card-list/list_tile
# дописываются в mock2.ecss (VITRINA_ECSS ниже): сессия ecss у mock2
# своя, без дизайн-системы проекта.
# Имя приложения в заголовке — env HTML2E_APP (octo передаёт
# display_name из octo.yml), по умолчанию «App».
APP_TITLE = ENV["HTML2E_APP"]? || "App"
index = ENode.new("page")
index.attr("id", "main/mock_index")
screen = index.add("screen", nav_height: "0")
screen.add("app-bar", title: "#{APP_TITLE} · мокапы",
  subtitle: "универсальный каркас · #{pages.size} страниц")
appbody = screen.add("screen-body").add("appbody")
card = appbody.add("card")
card.attr("class", "card-list")
pages.each_with_index do |(id, _), i|
  tile = card.add("tile", title: "%02d · %s" % {i + 1, id})
  tile.attr("on_click", "nav:main/mock_#{id}")
  tile.attr("divider", "true") unless i == pages.size - 1
end
write_exml(File.join(OUT_DIR, "pages", "00-index.exml"), index)

# Дизайн-классы витрины — значения из assets/quick_sync.ecss (app_bar,
# card-list, list_tile): витрину рисуют дизайн-виджеты mock_app, их
# классы обязаны быть в mock2.ecss.
VITRINA_ECSS = <<-ECSS
  /* витрина (index): дизайн-виджеты mock_app — значения из
     assets/quick_sync.ecss */
  app_bar {
    background: #F4F5F9;
    text_color: #111827;
    subtitle_color: #6B7280;
    subtitle_font_size: 12;
    icon_color: #111827;
    font_size: 19;
    font_weight: 700;
    height: 63;
    icon_size: 20;
    action_background: #EEF1F7;
    action_size: 38;
    action_rounding: 12;
    action_gap: 6;
  }
  card-list {
    background: #FFFFFF;
    rounding: 18;
    padding.top: 6;
    padding.bottom: 6;
    padding.left: 0;
    padding.right: 0;
    stroke: #E8EAF0;
    stroke_width: 1;
    shadow.color: #1118270A;
    shadow.blur: 2;
    shadow.y: 1;
  }
  list_tile {
    title_color: #111827;
    subtitle_color: #6B7280;
    font_size: 14.5;
    subtitle_font_size: 12;
    leading_color: #4B5563;
    icon_size: 20;
    side_padding: 16;
    rounding: 12;
    inner_gap: 12;
    height: 60;
    trailing_gap: 10;
    divider_color: #F0F1F5;
    chip_background: #EEF1F7;
    chip_icon_color: #4B5563;
    chip_size: 38;
    chip_rounding: 11;
  }
  ECSS

# ecss: классы + @keyframes-треки один к одному (движок парсит и
# проигрывает их через animation: <name> … на классе элемента)
def keyframes_dump(tracks : Array(KfTrack)) : String
  String.build do |io|
    tracks.each do |t|
      next if t.frames.empty?
      io << "@keyframes " << t.name << " {\n"
      t.frames.each do |f|
        io << "  " << f.label << " {\n"
        f.decls.each do |d|
          io << "    " << d.prop << ": " << d.value << ";\n"
        end
        io << "  }\n"
      end
      io << "}\n"
    end
  end
end

File.write(File.join(OUT_DIR, "mock2.ecss"),
  gen.dump + keyframes_dump(keyframes) + VITRINA_ECSS)

# value-слоты input'ов (формат slots.tsv каркаса: kind \t key \t value;
# mock_app сеет их в rt.strings, поле с bind показывает значение —
# как value="" в браузере) + слоты состояний экранов (present)
# + слоты состояний виджетов ("<key>_state", present)
File.write(File.join(OUT_DIR, "slots.tsv"),
  (conv.input_slots.map { |k, v| "s\t#{k}\t#{v}" } +
   state_groups.map { |g| "s\t#{g.id}_state\tpresent" } +
   conv.state_slots).join("\n") + "\n") \
  unless conv.input_slots.empty? && state_groups.empty? && conv.state_slots.empty?

# ── отчёт: жёлтая подсветка видимых потерь ─────────────────────────
# SEVERE_SKIPS — skip-селекторы, потеря которых видна на экране (не
# косметика :hover/:last-child): напр. .root-note::before рисует
# квадрат-маркер перед подписью на витрине. Такие строки печатаются
# жёлтым (ANSI 33) в терминале; при пайпе в файл / NO_COLOR — как есть.
SEVERE_SKIPS = {".root-note::before"}

def skip_line(s : String) : String
  return "  skip-селектор: #{s}" unless STDOUT.tty? && !ENV["NO_COLOR"]?
  return "\e[33m  skip-селектор: #{s} (видимая потеря)\e[0m" if SEVERE_SKIPS.includes?(s)
  "  skip-селектор: #{s}"
end

puts "OK: #{pages.size} страниц + index → #{OUT_DIR} (#{gen.count} классов ecss" \
     "#{keyframes.empty? ? "" : ", #{keyframes.size} @keyframes"})"
unless conv.report.empty?
  puts "\nОтчёт (не перенесено / аппроксимировано):"
  conv.report.to_a.sort_by { |_, n| -n }.each { |k, n| puts "  #{n}×  #{k}" }
  skipped.uniq.each { |s| puts skip_line(s) }
end
