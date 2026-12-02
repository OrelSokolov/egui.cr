# FULL_DETACHED.md, фаза 0 — «фрейм-гард»: механический запрет
# блокирующего Crystal-IO на файбере, который крутит C-петлю ОС
# (легаси-режимы: Android всегда, iOS, macOS/Linux/Win32 fallback).
#
# Механизм бага (ANR 2026-12-01 на Vivo V2320): петлевой файбер
# блокируется в IO → шедулер 1.21+ отдаёт поток пулу
# (Crystal::Scheduler#syscall → detach) → файбер возобновляется на
# другом воркере, а вся потоколокальная C-механика (ALooper,
# input-очередь, EGL, очередь сообщений окна) остаётся на старом
# потоке. На Android это ANR «Input dispatching timed out».
#
# Гард — детектор, не лечение (лечит detached, фазы 1/2): точка
# прохода всех сырых блокирующих сисколлов stdlib — Fiber.syscall
# (маркер миграции шедулера) — кидает исключение, если её вызвал
# файбер, помеченный как петлевой. Помечает Sokol.run брекетом вокруг
# init/frame/event/cleanup-проков, которые C зовёт на потоке петли.
# Шрифты уже грузятся мимо этой точки (Fonts.raw_read — см.
# driver/freetype.cr), так что бут не простреливает гард; любой новый
# залёт ловится сразу, а не ANR-ом на устройстве.
#
# Релиз (--release) компилится без гарда вовсе: ноль накладных и ноль
# рисков превратить случайный IO в краш у клиента. Debug-сборку можно
# погасить на лету: EGUI_LOOP_GUARD=0 (бисекты, delivery из debug).

module Egui
  module LoopGuard
    class BlockingIOError < Exception
      def initialize
        super("blocking IO on loop fiber: the OS event loop's C state " \
              "(ALooper / AppKit / EGL / the window's message queue) is " \
              "thread-local — a blocking syscall hands this thread to the " \
              "scheduler pool and the fiber may resume on another worker " \
              "(FULL_DETACHED.md, phase 0). Move the IO to a spawn'd fiber " \
              "/ AsyncJob and request a repaint when it lands.")
      end
    end

    # EGUI_LOOP_GUARD=0 — kill-switch для debug-сборок.
    DISABLED = ENV["EGUI_LOOP_GUARD"]? == "0"

    # Петлевой файбер, пока колбэк C в него входит. Пишет/читает сам
    # этот файбер (брекет на входе/выходе колбэка), поэтому гонки нет:
    # сравнение с Fiber.current отсекает остальных, а «рваный» read из
    # чужого файбера способен дать разве что ложноотрицательный
    # (не-Torn-указатель-равный-текущему-файберу) — детектору-трипвайру
    # достаточно.
    @@fiber : Fiber?
    @@depth = 0

    # Вызывается из переоткрытого Fiber.syscall (ниже) — ДО входа в
    # маркер миграции, чтобы исключение поднималось чисто, без
    # полуразобранного состояния шедулера.
    def self.blocking! : Nil
      return if DISABLED
      if (f = @@fiber) && f.same?(Fiber.current)
        raise BlockingIOError.new
      end
    end

    # Брекет вокруг C-колбэка петли: пометить текущий файбер как
    # петлевой на время выполнения блока.
    def self.bracket(&) : Nil
      if @@depth.zero?
        @@fiber = Fiber.current
      end
      @@depth += 1
      begin
        yield
      ensure
        @@depth -= 1
        if @@depth.zero?
          @@fiber = nil
        end
      end
    end
  end
end

{% if !flag?(:release) %}
# Точка прохода IO: каждый сырой блокирующий сисколл stdlib
# (open/getaddrinfo/accept/event-loop poll) заворачивается в
# Fiber.syscall — маркер, по которому монитор шедулера 1.21+ мигрирует
# поток. previous_def сохраняет исходное поведение (в т.ч. пустой yield
# под -Dwithout_mt); в --release файл компилируется без переоткрытия.
class Fiber
  def self.syscall(&)
    Egui::LoopGuard.blocking!
    previous_def { yield }
  end
end
{% end %}
