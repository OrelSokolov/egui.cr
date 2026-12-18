# Egui::Widgets::PreviewCache — дисковый LRU экранных превью, стандартная
# часть gallery-набора (порт ~/gallery/src/preview_cache.cr, репо заморожен;
# прежде набор знал кэш только швом с дефолтом «кэша нет» — M4-T11).
# Подключается вместе с набором (`require "egui-cr/src/egui/exml_gallery"`)
# — приложения ничего не назначают, кэш работает из коробки:
#
#  * Codec (порт) — как превью пакуется на диск. Адаптер v2 —
#    JpegCodec (Images.encode_jpeg: baseline 4:2:0 q85; images-decode —
#    уже зависимость egui, ноль новых). v1 оракула был PngCodec
#    (stdlib zlib): JPEG быстрее в ~3 раза и плотнее в ~2.4 раза;
#    для полупрозрачных кадров JPEG композитит над чёрным — превью
#    фотографий всегда непрозрачны;
#  * DiskLru (хранилище) — папка UserDirs.cache/previews, лимит
#    limit_mb, выселение старейших по mtime (touch на get).
#
# Ключ — sha256(путь|mtime|MAX_SIDE): mtime валлидирует фото,
# отредактированные поверх; MAX_SIDE — класс экрана (кламп бокса,
# не сам бокс — его аспект-корректный размер свойство ЗАПИСИ, берётся
# из заголовка при генерации).
#
# Потребление — reopen Storage.thumbnail_bytes? (файл низ): его зовёт
# лоадер движка для КАЖДОГО бокс-джоба до чтения полного файла —
# боксы экранного класса наш кэш обслуживает ПЕРВЫМ, системная
# миниатюра MIUI MediaProvider capped на ~512px и экранного качества
# не даёт. Генерация — #generate: офреймово (Isolated, идиома скана),
# один раз на фото; зовёт просмотрщик (PhotoView), когда бокс
# приземлился — соседние страницы пейджера тем же путём, свайп потом
# летает из кэша.
require "digest/sha256"
require "images-decode"

module Egui::Widgets
  module PreviewCache
    # порог «экранного» бокса: выше — экранная семья (наш LRU первым),
    # ≤ TILE_MAX — плиточная (TileCache), между ними — системный путь
    # (guard шва потребления ниже)
    SCREEN_MIN = 600

    # кламп бокса: на плотном десктопе fit-бокс бывает 2500+ — кадры
    # такого размера съедают кэш; экранного качества хватает ≤1440
    MAX_SIDE = 1440

    # потолок чтения файла для генерации превью: как READ_CAP лоадера
    # движка (64 МБ) — больше лоадер всё равно не декодирует; дефолт
    # Storage.read_bytes (16 МБ) резал 48-Мп снимки
    READ_CAP = 64 * 1024 * 1024

    @@codec : Codec = JpegCodec.new
    @@mx = Mutex.new
    @@dir : String? = nil
    @@total = -1_i64 # объём записей; -1 — каталог ещё не сканировали
    @@inflight = Set(String).new

    # пробуждение кадрового цикла: put приземляет превью на диск из
    # офрейм-нити генератора — без звонка цикл спит (бокс :ready,
    # анимаций нет), и upg-самолечение просмотрщика (photo_view.cr)
    # не оценивается до произвольного события: «превью в кэше, бейдж
    # по тапу появится, а кадр так и не подменился». Звонок ставит
    # PhotoView (wake_from, раз на процесс); request_repaint
    # потокобезопасен — тем же путём зовут воркеры лоадера
    # (image_loader.cr)
    @@wake : Proc(Nil)? = nil

    def self.wake=(proc : Proc(Nil)) : Nil
      @@mx.synchronize { @@wake = proc }
    end

    # ставит звонок из кадровой нити (PhotoView#ui зовёт каждый кадр):
    # первый вызов побеждает, дальше — копеечный nil-чек под мьютексом
    def self.wake_from(ctx : Egui::Context) : Nil
      @@mx.synchronize { @@wake ||= ->{ ctx.request_repaint } }
    end

    private def self.ring_wake : Nil
      @@mx.synchronize { @@wake }.try(&.call)
    end

    # ── порт кодека ───────────────────────────────────────────────────

    abstract class Codec
      abstract def ext : String
      abstract def encode(rgba : Bytes, w : Int32, h : Int32) : Bytes
    end

    class JpegCodec < Codec
      QUALITY = 85

      def ext : String
        "jpg"
      end

      def encode(rgba : Bytes, w : Int32, h : Int32) : Bytes
        Images.encode_jpeg(rgba, w, h, QUALITY)
      end
    end

    # ── хранилище ─────────────────────────────────────────────────────

    # каталог кэша: UserDirs.cache/previews. Ошибка mkdir НЕ выключает
    # кэш навсегда — каждый вызов ретраит (mkdir_p на готовом каталоге
    # дёшев): мост может быть не готов при первом обращении из воркера
    # (например, getCacheDir вернул пустой путь). Лог — один раз, ретраи
    # дальше молчат
    @@dir_failed = false

    def self.dir : String
      if d = @@dir
        d
      else
        d = File.join(Egui::SystemPorts::UserDirs.cache, "previews")
        begin
          Dir.mkdir_p(d)
          @@dir = d
          Egui::Log.yellow("preview cache dir: #{d}")
          d
        rescue ex
          unless @@dir_failed
            @@dir_failed = true
            Egui::Log.yellow("preview cache dir failed: #{d.inspect} — #{ex}")
          end
          ""
        end
      end
    end

    def self.disabled? : Bool
      dir.empty?
    end

    # ключ — ТОЛЬКО путь|mtime, БЕЗ бокса: бокс просмотрщика плавает
    # (аспект фото не всегда известен на момент запроса — тогда шлётся
    # бокс «во всю страницу», и ключ с размером давал промахи «то
    # попадём, то нет»). Аспект-корректный размер превью — свойство
    # самой ЗАПИСИ (берётся из заголовка при генерации), а не запроса
    def self.key(path : String, mtime : Int64) : String
      Digest::SHA256.hexdigest("#{path}|#{mtime}|#{MAX_SIDE}")
    end

    def self.entry_file(k : String) : String
      File.join(dir, "#{k}.#{@@codec.ext}")
    end

    # HIT: байты превью + LRU-touch; nil — мимо (нет записи / нет
    # stat / кэш выключен). mtime берётся из stat ЗДЕСЬ — ключи
    # get/generate совпадают по построению. box_w/box_h — только
    # порог экранности (guard у шва), в ключ НЕ входят. Вызывается
    # воркером лоадера (не кадровой нитью) — stat и чтение сотен
    # килобайт JPEG здесь легальны; БЕЗ мьютекса: общих данных не
    # трогает (File.read под @@mx в прежней версии подвешивал кадр —
    # cached? бейджа ждёт этот же мьютекс)
    def self.get(path : String, box_w : Int32,
                 box_h : Int32) : Bytes?
      return nil if disabled? || path.empty?
      stat = Egui::SystemPorts::Storage.stat(path)
      return nil unless stat && !stat.dir
      f = entry_file(key(path, stat.mtime))
      return nil unless File.file?(f)
      bytes = File.read(f).to_slice
      now = Time.local
      begin
        File.utime(now, now, f)
      rescue
      end
      Egui::Log.yellow("preview hit: #{File.basename(path)} " \
                       "#{bytes.size // 1024}КБ")
      bytes
    rescue
      nil
    end

    # MISS: записать превью и выселить старейших за лимит. encode —
    # вне мьютекса (десятки мс DCT+Huffman), запись атомарная (tmp+rename)
    def self.put(path : String, mtime : Int64, rgba : Bytes,
                 frame_w : Int32, frame_h : Int32) : Nil
      return if disabled?
      t0 = Time.instant
      bytes = @@codec.encode(rgba, frame_w, frame_h)
      k = key(path, mtime)
      f = entry_file(k)
      @@mx.synchronize do
        tmp = "#{f}.tmp"
        File.write(tmp, bytes)
        File.rename(tmp, f)
        scan_total
        @@total += bytes.size
        @@entries += 1 if @@entries >= 0
        evict
        # мемо бейджа — точечно (не сбросом: сброс гнал бы волну
        # статов по всем плиткам): фотка теперь точно в кэше
        @@owner[k] = path
        @@cached[path] = true
      end
      Egui::Log.yellow("preview put: #{File.basename(path)} " \
                       "#{frame_w}x#{frame_h} #{bytes.size // 1024}КБ, " \
                       "encode #{(Time.instant - t0).total_milliseconds.round(1)}ms")
      # превью на диске — разбудить цикл: ближайший кадр переоценит
      # upg-самолечение и перезапустит бокс-джобу уже из кэша
      ring_wake
    rescue ex
      Egui::Log.yellow("preview put failed: #{ex}")
    end

    # объём записей (лениво, один раз) + счётчик записей для статистики
    @@entries = -1

    private def self.scan_total : Nil
      return if @@total >= 0
      @@total = 0_i64
      @@entries = 0
      Dir.each_child(dir) do |n|
        next if n.ends_with?(".tmp")
        if (info = File.info?(File.join(dir, n)))
          @@total += info.size.to_i64
          @@entries += 1
        end
      end
    rescue
    end

    # LRU: старейшие по mtime — вон, пока не влезли в лимит
    private def self.evict : Nil
      lim = limit
      return if @@total <= lim
      files = [] of {String, Int64, Time}
      Dir.each_child(dir) do |n|
        next if n.ends_with?(".tmp")
        if (info = File.info?(File.join(dir, n)))
          files << {n, info.size.to_i64, info.modification_time}
        end
      end
      files.sort_by!(&.[2])
      deleted = 0
      files.each do |n, sz, _|
        break if @@total <= lim
        next unless File.delete?(File.join(dir, n))
        @@total -= sz
        deleted += 1
        # факты «в кэше» чистим ТОЧЕЧНО — только выселенная запись.
        # Прежний сброс @@cached целиком гнал волну статов по всем
        # плиткам и мигание бейджей: put будит кадр сразу после evict,
        # и кадр рисовал оверлей «выкл» до перерешения стат-воркером.
        # key→путь знает @@owner (put/стат-воркер); записи прошлого
        # запуска без овнера просто не имеют и мемо — синхронно чистить
        # нечего
        k = n.rchop(".#{@@codec.ext}")
        if (p = @@owner.delete(k))
          @@cached.delete(p)
        end
      end
      if deleted > 0
        @@entries = {@@entries - deleted, 0}.max
      end
    end

    # ── статистика/лимит (хост строит свою страницу настроек) ────────

    # лимит кэша, МБ: настройка хоста (дефолт — LIMIT_MIN оракула).
    # Читается на каждом put/evict — мемо копеечный
    class_property limit_mb : Int32 = 100

    # динамический лимит (байты)
    def self.limit : Int64
      limit_mb.to_i64 * 1024 * 1024
    end

    # применить лимит немедленно (настройка уменьшила): выселить
    # старейших
    def self.apply_limit! : Nil
      return if disabled?
      @@mx.synchronize do
        scan_total
        evict
      end
    end

    # очистить кэш: снести все записи, сбросить статистику и мемо
    # бейджа. Имена собираются ДО удаления (мутировать каталог во
    # время each_child нельзя)
    def self.clear! : Int32
      return 0 if disabled?
      n = 0
      @@mx.synchronize do
        names = [] of String
        Dir.each_child(dir) do |name|
          names << name unless name.ends_with?(".tmp")
        end
        names.each do |name|
          n += 1 if File.delete?(File.join(dir, name))
        end
        # tmp-обломки прошлых прерванных записей — тоже
        Dir.each_child(dir) { |name| File.delete?(File.join(dir, name)) }
        @@total = 0_i64
        @@entries = 0
        @@cached.clear
        @@owner.clear
      end
      Egui::Log.yellow("preview clear: #{n} записей")
      n
    rescue
      0
    end

    # снимок для страницы статистики: записи, байты, лимит (мемо
    # тот же, что у evict — дёшево звать каждым кадром)
    def self.stats : NamedTuple(files: Int32, bytes: Int64, limit: Int64)
      return {files: 0, bytes: 0_i64, limit: limit} if disabled?
      @@mx.synchronize do
        scan_total
        {files: {@@entries, 0}.max, bytes: @@total, limit: limit}
      end
    end

    # ── генерация ─────────────────────────────────────────────────────

    # Закэшировано ли фото (бейдж «в кэше» просмотрщика). Кадровая
    # нить читает ТОЛЬКО мемо-словарь — stat content-uri на Android
    # это IPC (десятки мс), на кадровой нити он просаживал FPS до ~5
    # при скролле. Промах мемо — путь уходит в ОЧЕРЕДЬ офрейм-воркера
    # (один на процесс, Isolated), который статает и застолбит ответ;
    # бейдж появляется кадром-двумя позже — незаметно. put обновляет
    # мемо точечно (без сброса — иначе волна статов), evict чистит
    # точечно по @@owner — см. там
    @@cached = {} of String => Bool
    # key записи → исходный путь: evict чистит мемо бейджей точечно,
    # по выселенным записям (имя файла = key.ext), а не сбросом целиком
    @@owner = {} of String => String
    @@pending = Set(String).new
    @@queue = Deque(String).new
    @@stat_worker = false

    def self.cached?(path : String) : Bool
      return false if disabled? || path.empty?
      @@mx.synchronize do
        if (v = @@cached[path]?)
          return v
        end
        return false if @@pending.includes?(path)
        @@pending << path
        @@queue << path
        ensure_stat_worker
        false
      end
    end

    # один офрейм-воркер на процесс: поллит очередь (50мс), статает,
    # memoит ответ; исключение одного пути воркера не убивает
    private def self.ensure_stat_worker : Nil
      return if @@stat_worker
      @@stat_worker = true
      run = -> do
        loop do
          path = @@mx.synchronize { @@queue.shift? }
          if path
            k : String? = nil
            v = begin
              stat = Egui::SystemPorts::Storage.stat(path)
              if stat && !stat.dir
                k = key(path, stat.mtime)
                File.file?(entry_file(k))
              else
                false
              end
            rescue
              false
            end
            v = !!v
            @@mx.synchronize do
              @@cached[path] = v
              # овнер для evict: точечная чистка мемо по выселенной
              # записи (имя файла = key)
              @@owner[k] = path if k
              @@pending.delete(path)
            end
          else
            sleep 50.milliseconds
          end
        end
      end
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
        Fiber::ExecutionContext::Isolated.new("preview-stat", &run)
      {% else %}
        spawn { run.call }
      {% end %}
    end

    # Экранное превью, один раз на фото, офреймово (Isolated — идиома
    # скана). Повторные вызовы, пока генерация в полёте, — игнор.
    # Соседние страницы пейджера тоже зовут — превью соседей греем тем
    # же путём. Бокс НЕ параметр: аспект берём из заголовка файла
    # (Images.probe по уже прочитанным байтам) — превью аспект-корректно
    # и не зависит от того, знал ли просмотрщик аспект в момент вызова
    def self.generate(path : String) : Nil
      return if disabled? || path.empty?
      @@mx.synchronize do
        return if @@inflight.includes?(path)
        @@inflight << path
      end
      run = -> { generate_body(path) }
      {% if compare_versions(Crystal::VERSION, "1.21.0") >= 0 && !flag?(:without_mt) %}
        Fiber::ExecutionContext::Isolated.new("preview-gen", &run)
      {% else %}
        run.call
      {% end %}
    end

    private def self.generate_body(path : String) : Nil
      t0 = Time.instant
      begin
        stat = Egui::SystemPorts::Storage.stat(path)
        unless stat && !stat.dir
          Egui::Log.yellow("preview gen skip: нет stat #{File.basename(path)}")
          return
        end
        return if File.file?(entry_file(key(path, stat.mtime)))
        # cap = лимит чтения движка (READ_CAP ImageLoader, 64 МБ):
        # дефолтные 16 МБ Storage.read_bytes — защита старого медленного
        # SAF-моста; с fd-чтением крупный кадр читается за ~30 мс, но
        # файлы 16-64 МБ (48 Мп JPEG) дефолтом отбрасывались — «кэш не
        # сохраняется» (замер Huawei: IMG 21,4 МБ, «не читается»)
        bytes = Egui::SystemPorts::Storage.read_bytes(path, READ_CAP)
        unless bytes
          Egui::Log.yellow("preview gen skip: не читается #{File.basename(path)}")
          return
        end
        t_read = Time.instant
        # аспект из заголовка → аспект-корректный бокс под MAX_SIDE
        # (cover-семантика decode_at_least тогда даёт ближайший шаг
        # сверху, ~экран, без кратного перелёта)
        probe = Images.probe(bytes)
        unless probe
          Egui::Log.yellow("preview gen skip: не пробится #{File.basename(path)}")
          return
        end
        s = {probe.width, probe.height}.max
        bw = {probe.width * MAX_SIDE // s, 1}.max
        bh = {probe.height * MAX_SIDE // s, 1}.max
        frame = Images.decode_at_least(bytes, bw, bh)
        unless frame
          Egui::Log.yellow("preview gen skip: не декодируется #{File.basename(path)}")
          return
        end
        rgba = frame.rgba
        w = frame.width
        h = frame.height
        # шаг cover'а бывает до ~2× бокса — усредним до <2× (плотность
        # JPEG важнее честности ступени: ≥бокса качества хватает)
        while w >= bw * 2 && h >= bh * 2
          rgba, w, h = Images::Scale.box_average(rgba, w, h, 2)
        end
        put(path, stat.mtime, rgba, w, h)
        Egui::Log.yellow("preview gen: #{File.basename(path)} → #{w}x#{h}, " \
                         "read #{(t_read - t0).total_milliseconds.round(1)}ms, " \
                         "всего #{(Time.instant - t0).total_milliseconds.round(1)}ms")
      ensure
        @@mx.synchronize { @@inflight.delete(path) }
      end
    end
  end
end

# Шов потребления — ОБЕ семьи кэша (экранная PreviewCache + плиточная
# TileCache): лоадер движка зовёт Storage.thumbnail_bytes? для каждого
# бокс-джоба ДО чтения полного файла (image_loader.cr):
#   * экранный класс (>SCREEN_MIN) — нашим LRU ПЕРВЫМ, системная
#     миниатюра (capped ~512px на MIUI) — фолбек;
#   * плиточный класс (≤TILE_MAX) — системой ПЕРВОЙ (приоритет
#     Android: loadThumbnail MediaProvider), нашим tile-LRU — второй
#     (на десктопе система возвращает nil — плитки летят из LRU);
#   * между ними (256 < бокс ≤ SCREEN_MIN) — прежний путь.
# Мимо обеих — полный read+decode, лоадер кладёт плитку через шов
# Storage.store_tile (tile_cache.cr): следующий раз — хит.
module Egui
  module SystemPorts
    module Storage
      def self.thumbnail_bytes?(handle : String, box_w : Int32,
                                box_h : Int32) : Bytes?
        if {box_w, box_h}.max > Egui::Widgets::PreviewCache::SCREEN_MIN
          if (prev = Egui::Widgets::PreviewCache.get(handle, box_w, box_h))
            return prev
          end
          previous_def(handle, box_w, box_h)
        elsif {box_w, box_h}.max <= Egui::Widgets::TileCache::TILE_MAX
          sys = previous_def(handle, box_w, box_h)
          return sys if sys
          Egui::Widgets::TileCache.get(handle)
        else
          previous_def(handle, box_w, box_h)
        end
      end
    end
  end
end
