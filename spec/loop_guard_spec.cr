# FULL_DETACHED.md, фаза 0 — фрейм-гард: блокирующее IO на петлевом
# файбере кидает исключение немедленно, вместо молчаливой миграции
# C-петли на другой поток (ANR «Input dispatching timed out» на
# Android). Спека гоняет гард точно так, как его использует легаси-петля
# Sokol.run: брекет вокруг C-колбэка (init/frame/event), внутри — кадр
# с update-кодом.

require "spec"
require "../src/egui"
require "../src/egui/driver/loop_guard"

GUARD_SCREEN = Egui::Rect.from_min_size(Egui::Pos2.zero,
  Egui::Vec2.new(400.0, 300.0))

describe Egui::LoopGuard do
  it "raises when update's code blocks in IO on the loop fiber" do
    ctx = Egui::Context.new
    Egui::LoopGuard.bracket do
      ctx.begin_frame(Egui::RawInput.new(GUARD_SCREEN, [] of Egui::Event, 0.0))
      # update-код колбэка кадра: чтение файла с петлевого файбера —
      # ровно тот паттерн, что мигрировал петлю на Vivo (File/sqlite
      # при буте). Гард должен поднять исключение ДО маркера миграции
      # (Fiber.syscall), а не после.
      expect_raises(Egui::LoopGuard::BlockingIOError) do
        File.read(__FILE__)
      end
      ctx.end_frame
    end
  end

  it "lets a spawned fiber do the same IO (A-loop contract)" do
    # Внутри брекета петли другой файбер блокироваться МОЖЕТ — на этом
    # построен весь detached-контракт (MVC/AsyncJob/Http в спавнах).
    done = Channel(Nil).new
    Egui::LoopGuard.bracket do
      spawn { File.read(__FILE__); done.send(nil) }
      done.receive
    end
  end

  it "clears the flag when the callback returns" do
    Egui::LoopGuard.bracket { }
    File.read(__FILE__).size.should be > 0
  end
end
