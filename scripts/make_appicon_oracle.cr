#!/usr/bin/env crystal
# make_appicon_oracle.cr — генератор HTML-оракула галереи иконок-букв:
# статичная страница без JS (assets/appicon_gallery.html.ecr), данными
# служит тот же Octo::Gradients, что читает живое приложение и exml —
# один источник истины, браузер против окна сверяются 1:1.
#
#   crystal run scripts/make_appicon_oracle.cr
#
# Выход: appicon_gallery.html (корень репозитория).

require "ecr"
require "../src/octo/gradients"

class AppiconOracle
  getter groups : Array({String, Array(Octo::Gradients::Palette)})
  getter total : Int32

  def initialize
    @groups = Octo::Gradients.groups
    @total = Octo::Gradients::PALETTES.size
  end

  # ECR-шаблон раскрывается в to_s: инстанс-переменные видны тегам.
  # Путь — от КОРНЯ репо (ecr/process резолвит от cwd): запускать
  # скрипт из корня.
  ECR.def_to_s "assets/appicon_gallery.html.ecr"
end

dest = File.join(File.dirname(__DIR__), "appicon_gallery.html")
File.write(dest, AppiconOracle.new.to_s)
puts "written: #{dest}"
