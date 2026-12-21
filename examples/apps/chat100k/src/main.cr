# chat100k — the chat/100k scroll-stress app as a standalone octo
# project (examples/apps/chat100k; build with `octo build desktop`,
# deploy with `octo build android` + `octo run android`).
# ChatApp pre-seeded
# with 100k agent replies over a realistic role mix, so the two-zone
# model can be checked by hand on a phone: scrolling, stick-to-bottom
# log, the active zone building itself over the input.
#
# Perf HUD (EGUI_BENCH=1): the FrameBench overlay — per-phase frame
# cost (begin_frame / update / end_frame / paint) — on by default.

ENV["EGUI_BENCH"] = "1"

# gogc (сборка форк-компилятором ~/gogc/crystal с -Dgogc
# -Dgc_none -Dgcry_block_headers -Dgc_write_barrier и CRYSTAL_PATH
# "<egui.cr>/src:<stdlib>lib:…", как у octo-билдеров): gcry-рантайм
# вместо bdwgc + компиляторный write barrier + дедлайн-планировщик.
# Требуется ДО всего остального — gcry открывает GC/LibGC. gogc —
# симлинк lib/gogc → ~/gogc.
{% if flag?(:gogc) %}
  require "gogc/gcry/src/gcry"
  require "gogc/src/gogc"
{% end %}

require "egui/driver_selector"
require "./chat_components/chat_app"
require "./chat_components/pick_font"

N = (ENV["N"]? || "100000").to_i

class SeededChatApp < ChatApp
  # Fill the LOG with a realistic role mix (user / assistant / tool
  # headers+results / think / CI), like a long working session.
  def seed(entries : Int32) : Nil
    entries.times do |i|
      role = case i % 7
             when 0 then :user
             when 1 then :assistant
             when 2 then :tool_run
             when 3 then :tool_result
             when 4 then :think
             when 5 then :ci
             else        :user
             end
      text = case role
             when :user
               "добавь поле поиска в таблицу и почини валидацию формы ##{i}"
             when :assistant
               "Готово: индекс перестроен, тесты зелёные, счётчик ##{i}"
             when :tool_run
               "Выполнена команда: bash — crystal spec spec/chat_spec.cr ##{i}"
             when :tool_result
               "→ 24 examples, 0 failures, 1.2s ##{i}"
             when :think
               "Обдумано · 0.9 с ##{i}"
             else
               "CI passed ✓ · 2.5 с ##{i}"
             end
      append(role, text)
    end
  end
end

pick_terminal_font

app = SeededChatApp.new
app.seed(N)

# gogc: долгоживущие данные (лог чата) построены — уводим в old,
# включаем nursery + барьер, авто-сборки под планировщик
# (step в конце каждого кадра — врезка sokol.cr, idle_major по долгу).
# GOGC_OFF=1 — диагностика: барьер скомпилирован, но окно/планировщик
# не включаются (пасс инертен — изоляция его кодогена).
{% if flag?(:gogc) %}
  unless ENV["GOGC_OFF"]? == "1"
    GC.collect
    Gogc::Scheduler.default.setup
    GC.collect
    {% if flag?(:gc_write_barrier) %}
      STDERR.puts "gogc: gcry + compiler write-barrier armed " \
                  "(live=#{GC.stats.heap_size // 1_048_576} MiB)"
    {% end %}
  end
{% end %}

Egui.run(app, title: "h2code — chat · #{N} ответов (двухзонная модель)",
  width: 760, height: 580, inspector: :hidden)
