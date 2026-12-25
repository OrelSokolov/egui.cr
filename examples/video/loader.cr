# VideoLoader — открытие видеосессий VideoPlayer по контракту
# Egui::Deferred (egui.cr/src/egui/deferred.cr — выделенный общий
# паттерн «тяжёлое вне кадра, приём следующим кадром», общий с
# ImageLoader): тяжёлая половина VideoPlayer#open раньше жила на
# кадровом потоке (150-600 мс на реальных телефонах: fd-мост +
# две пробы демуксеров через FUSE + декодер + аудио-устройство +
# первый кадр) и прилетала ровно в анимацию дослайда пейджера.
#
# Специфика видео поверх контракта:
#   * prepare: resolve-хук (Android content:// → /proc/self/fd/N —
#     binder), open_prepare (пробы/декодер/аудио/потоки/первый кадр
#     CPU-стороной; крошки стадий — player.stage_log), ОДИН повтор
#     при таймауте первого кадра (замер на устройстве: повтор того
#     же файла работает, первая попытка иногда голодает);
#   * Res — Session: player + path + play_path + ready. ready=false
#     несёт ошибку (страница показывает её, ретрая нет до close);
#   * finish: open_attach — GPU-половина (stream-текстура / video id
#     / заливка первого кадра): реестр текстур и пакеты шима —
#     состояние кадрового потока;
#   * discard: close плеера (застрявший — без join'ов, см.
#     VideoPlayer#close_abandoned) + возврат fd (release-хук);
#   * fd-мост (play_path) принадлежит сессии: приложение отпускает
#     его через release при закрытии ПРИНЯТОГО плеера, лоадер — при
#     discard непринятого. Два живых VideoPlayer при видео→видео НЕ
#     делят только CPU-состояния — hw-декодер чипа РАЗДЕЛЯЕМЫЙ:
#     измерено на Xiaomi Pad 6 (pipa), HEVC 5952×3968 — пока старый
#     плеер держал OMX.qcom, выделение второго сеанса падало
#     («Allocating component failed», подмена на OMX.google, ERROR
#     0x80001019) и первый кадр нового не приходил вовсе; приложение
#     галереи отставляет старый плеер ДО submit — рекомендация и
#     другим потребителям лоадера.

require "./player"

class VideoLoader
  # Готовая сессия. `ready` — prepare AND attach succeeded. FAILED
  # сессия доставляется всё равно: её player несёт #error / open? —
  # это и есть состояние страницы, а повторный submit того же пути
  # обязан оставаться no-op, пока приложение не закрыло плеер
  # (неудачный open не ретраится каждым кадром).
  record Session, player : VideoPlayer, path : String, play_path : String?,
                   ready : Bool

  # ctx — чью петлю будит результат (и чей VideoPlayer достанется
  # сессиим — @ctx плеера нужен только на attach); resolve — handle →
  # путь воспроизведения (nil = провайдер отказал; зовётся на воркере,
  # держите его подальше от кадрового); release — возврат fd
  # выброшенной сессии; log — крошки (glog галереи: построчные шаги
  # для локализации нативных зависаний).
  def initialize(ctx : Egui::Context,
                 @resolve : Proc(String, String | Nil)? = nil,
                 @release : Proc(String, Nil)? = nil,
                 @log : Proc(String, Nil)? = nil)
    @ctx = ctx
    log = @log
    @deferred = Egui::Deferred(String, Session).new(ctx,
      name: "egui-video-open",
      prepare: ->(path : String) { try_prepare(path) },
      finish: ->(s : Session) {
        Session.new(s.player, s.path, s.play_path, s.player.open_attach)
      },
      discard: ->(s : Session) { discard_session(s) },
      log: log)
  end

  @ctx : Egui::Context
  @deferred : Egui::Deferred(String, Session)

  # Запрос на открытие: неблокирующе, супередирует полётное
  def submit(path : String) : Nil
    @deferred.submit(path)
  end

  # Приём на кадре: GPU-половина (open_attach) дорабатывается здесь
  def poll : Session?
    @deferred.poll
  end

  # Сброс запроса и непринятой сессии (уход со страницы)
  def cancel : Nil
    @deferred.cancel
  end

  private def log_line(msg : String) : Nil
    @log.try &.call(msg)
  end

  # Непринятая сессия: закрыть плеер (застрявший — close без join'ов,
  # потокобезопасно и для кадрового) и вернуть fd-мост
  private def discard_session(s : Session) : Nil
    s.player.close
    if (pp = s.play_path) && (r = @release)
      r.call(pp)
    end
  end

  # Подготовка с однократным повтором: первый кадр не пришёл за
  # FIRST_FRAME_TIMEOUT (нативное голодание декодера/ридера — замер
  # на устройстве: сессия висит, а ПОВТОРНОЕ открытие того же файла
  # работает за доли секунды) — свежая сессия: новый fd-мост и новый
  # декодер. Застрявший плеер уходит в discard (close без join'ов);
  # устаревший результат (пользователь ушёл) Deferred выбросит по seq
  private def try_prepare(path : String) : Session
    player, play, ok = attempt(path)
    if !ok && play && player.dec_stuck?
      log_line("video: retry #{File.basename(path)} (первый кадр не пришёл)")
      discard_session(Session.new(player, path, play, false))
      player, play, ok = attempt(path)
    end
    log_line("video: worker prepared ok=#{ok} err=#{player.error.inspect}")
    Session.new(player, path, play, ok)
  end

  # Одна попытка: свежий плеер + resolve + open_prepare. Исключение
  # не убивает контекст запроса (молчаливая смерть = видео больше не
  # открываются) — сессия приходит нерабочей с текстом ошибки
  private def attempt(path : String) : Tuple(VideoPlayer, String | Nil, Bool)
    player = VideoPlayer.new(@ctx)
    player.stage_log = ->(msg : String) { log_line(msg) }
    begin
      play = @resolve.try &.call(path)
      return {player, nil, false} unless play
      ok = player.open_prepare(play.not_nil!)
      {player, play, ok}
    rescue ex
      log_line("video: worker EX #{ex.class}: #{ex.message.inspect}")
      player.close rescue nil
      player.error = "open crashed: #{ex.class}"
      {player, nil, false}
    end
  end
end
