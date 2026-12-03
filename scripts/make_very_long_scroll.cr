# make_very_long_scroll.cr — генератор статической разметки для
# examples/very_long_scroll.cr: та же витрина, что
# assets/appicon_gallery.exml, но БЕЗ rt.rows — каждая плитка запечена
# в exml с данными из src/octo/gradients.cr (один источник с
# приложением), каждая группа повторена N раз.
#
# Динамический вариант (rows-слот ×N) ловил баг конвейера; статический
# исключает стор из уравнения — чистый стресс рендера длинной страницы.
#
# Запуск из корня:
#   crystal run scripts/make_very_long_scroll.cr -- [--n 5] [--out path]
# (перегенерация при правке набора палитр — как у
#  scripts/make_appicon_oracle.cr)

require "../src/octo/gradients"

n = 5
out_path = File.join(__DIR__, "..", "assets", "very_long_scroll.exml")
argv = ARGV.dup
if (i = argv.index("--n"))
  v = argv[i + 1]?.try(&.to_i?) || argv[i].split("=", 2)[1]?.try(&.to_i?)
  n = v if v && v > 0
end
if (i = argv.index("--out"))
  out_path = argv[i + 1] if argv[i + 1]?
end

GROUP_ORDER = {
  "Фиолетовые"         => "Фиолетовые",
  "Синие"              => "Синие",
  "Тёмные"             => "Тёмные",
  "Бирюзовые"          => "Бирюзовые",
  "Зелёные"            => "Зелёные",
  "Жёлтые и оранжевые" => "Жёлтые и оранжевые",
  "Красные и розовые"  => "Красные и розовые",
  "Многоцветные"       => "Многоцветные",
}

# XML-экранирование текстовых атрибутов/тел.
def esc(s : String) : String
  s.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;")
    .gsub('"', "&quot;")
end

# Одна плитка с запечёнными данными (разметка 1:1 с tile-шаблоном
# appicon_gallery.exml, letter — только непустой вариант).
def tile(pal, idx) : String
  dark = pal.fg == Octo::Gradients::FG_DARK
  letter_box = dark ? %(<box class="letter-dark"><label text="#{esc(pal.letter.to_s)}"/></box>) : %(<box class="letter-light"><label text="#{esc(pal.letter.to_s)}"/></box>)
  <<-TILE
    <box class="tile" width="168" position="relative">
      <box class="idx" position="absolute" top="4" right="8">
        <label text="#{idx}"/>
      </box>
      <box class="icon-wrap" flex="true" direction="row" justify="center">
        <box class="icon" flex="true" width="92" height="92" rounding="22"
             fill="#{esc(Octo::Gradients.css(pal))}" justify="center" align="center">
          #{letter_box}
        </box>
      </box>
      <box class="name"><label text="#{esc(pal.name)}"/></box>
      <box class="hex"><label text="#{esc(pal.stops.join(" "))}"/></box>
    </box>
  TILE
end

total = 0
sections = String.build do |io|
  Octo::Gradients.groups.each do |group, palettes|
    title = GROUP_ORDER.fetch(group, group)
    count = palettes.size * n
    total += count
    io << "          <box class=\"section\">\n"
    io << "            <box class=\"group-title\"><label text=\"#{esc(title)} — #{count}\"/></box>\n"
    io << "            <box class=\"grid\" direction=\"row\">\n"
    n.times do
      palettes.each do |pal|
        idx = ((Octo::Gradients::PALETTES.index(pal) || -1) + 1).to_s
        io << tile(pal, idx).gsub(/^/, "              ")
      end
    end
    io << "            </box>\n"
    io << "          </box>\n"
  end
end

File.write(out_path, String.build do |io|
  io << "<!-- very_long_scroll.exml — статический стресс-длинный близнец\n"
  io << "     appicon_gallery.exml: те же секции/плитки, но данные запечены\n"
  io << "     (без rt.rows), каждая группа повторена #{n} раз — всего #{total}\n"
  io << "     плиток. Генератор: crystal run scripts/make_very_long_scroll.cr\n"
  io << "     (данные — src/octo/gradients.cr, один источник). Стили —\n"
  io << "     assets/appicon_gallery.ecss. Слот: view_h (высота вьюпорта,\n"
  io << "     публикует examples/very_long_scroll.cr). -->\n"
  io << "<exml>\n"
  io << "  <page id=\"root/root\">\n"
  io << "    <central>\n"
  io << "      <vscroll id=\"appicon_grid\" height=\"{view_h}\">\n"
  io << "        <box class=\"body\">\n"
  io << "          <heading text=\"Иконки-буквы на градиентах · #{total}\"/>\n"
  io << "          <box class=\"sub\">\n"
  io << "            <label text=\"Статический стресс-бенчмарк длинной прокрутки: контент appicon_gallery ×#{n}, данные запечены в разметку.\"/>\n"
  io << "            <label text=\"Цвет буквы — авто по яркости, направление — 135°.\"/>\n"
  io << "          </box>\n"
  io << sections
  io << "          <box class=\"foot\">\n"
  io << "            <label text=\"#{total} плиток (69 × #{n}). Пересчёт: crystal run scripts/make_very_long_scroll.cr -- --n #{n}\"/>\n"
  io << "          </box>\n"
  io << "        </box>\n"
  io << "      </vscroll>\n"
  io << "    </central>\n"
  io << "  </page>\n"
  io << "</exml>\n"
end)

tiles = File.read(out_path).scan("<box class=\"tile\"").size
puts "written #{out_path}: #{tiles} плиток, #{File.size(out_path)} байт, группы ×#{n}"
