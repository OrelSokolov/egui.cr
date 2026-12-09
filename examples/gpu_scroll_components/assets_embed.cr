# Compile-time embed разметки/стилей демо GPU-прокрутки (фолбэк для
# Android и desktop-release — файлового дерева рядом с бинарем нет,
# Exml::Document.load / Ecss::Session резолвят через Egui::Assets.read?).
# Живёт в отдельном файле (паттерн music_components): {{ read_file }}
# на top-level ГЛАВНОГО файла примера ломает парсер при кросс-компиляции
# под android (noheap.cr:53 misattribution), в требуемом файле — чисто.
# Desktop-debug читает живые файлы — хот-релоад без пересборки.

require "../../src/egui/assets"

Egui::Assets.embed "gpu_scroll.exml", {{ read_file("#{__DIR__}/../../assets/gpu_scroll.exml") }}
Egui::Assets.embed "gpu_scroll.ecss", {{ read_file("#{__DIR__}/../../assets/gpu_scroll.ecss") }}
