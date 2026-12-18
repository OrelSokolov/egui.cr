# Egui::Widgets::TileCache — дисковый LRU ПЛИТОК сетки (256px),
# вторая семья кэша gallery-набора рядом с экранной (preview_cache.cr,
# MAX_SIDE 1440): плитки и экранные превью разделены сознательно —
# разный класс размера, разный лимит и разный производитель.
#
# ЗАЧЕМ: на Android плитку закрывает системная миниатюра MediaProvider
# (loadThumbnail в Storage.thumbnail_bytes?) — генерить своё не нужно.
# На десктопе thumbnail_bytes? всегда nil: каждая плитка после
# TTL-выселия слота лоадера (idle_ttl) или на холодном старте — это
# полный read+decode мегабайтного кадра ради 256px. Кэш режет его до
# чтения ~15КБ JPEG + декода в пару мс.
#
#   * ПОТРЕБЛЕНИЕ — общий шов Storage.thumbnail_bytes? (reopen в
#     preview_cache.cr): tile-класс (≤TILE_MAX) идёт системой ПЕРВОЙ
#     (приоритет Android), нашим LRU — второй;
#   * ГЕНЕРАЦИЯ — не отдельным путём, а лоадером: полный декод
#     tile-джобы (случился = быстрый путь мимо, ОС-миниатюры не было)
#     кладёт результат в кэш через шов Storage.store_tile (дефолт
#     no-op, подмена — низ файла). Ноль лишних декодов: энкод 256px
#     JPEG (~мс) в воркере лоадера — офреймово by construction.
#     Просмотрщик тоже пингует плитку 256 (photo_view.cr) — открытая
#     фотка греет свою плитку тем же путём.
#
# Ключ — sha256(путь|mtime|TILE_MAX), как у экранной семьи: mtime
# валидирует фото, TILE_MAX — класс. Плитка без бейджа/овнеров:
# мемо-словарей и стат-воркера нет (некому спрашивать «в кэше ли»
# с кадровой нити), wake нет (сетка пингует плитку каждым кадром —
# TTL-ревалид сама поднимет джобу, она попадёт в LRU).
require "digest/sha256"
require "images-decode"

module Egui::Widgets
  module TileCache
    # класс плитки: сторона в px, равна GalleryGrid::THUMB_MAX (сетка
    # просит боксы 256×256 — плиточный класс запросов). Запросы бокса
    # ≤ TILE_MAX — плиточные (потребление и генерация); крупнее —
    # лестнице просмотрщика (экранная семья)
    TILE_MAX = 256

    # плитка ~10-20КБ JPEG: даже большой галерее хватает скромного
    # лимита — тысячи плиток; настраивается хостом на лету
    class_property limit_mb : Int32 = 128

    QUALITY = 85
    EXT     = "jpg"

    @@mx = Mutex.new
    @@dir : String? = nil
    @@total = -1_i64 # объём записей; -1 — каталог ещё не сканировали
    @@entries = -1

    # каталог кэша: UserDirs.cache/tiles (семьи разделены каталогами).
    # Ошибка mkdir НЕ выключает кэш навсегда — ретраит каждый вызов
    # (mkdir_p на готовом дёшев); лог — один раз
    @@dir_failed = false

    def self.dir : String
      if d = @@dir
        d
      else
        d = File.join(Egui::SystemPorts::UserDirs.cache, "tiles")
        begin
          Dir.mkdir_p(d)
          @@dir = d
          Egui::Log.yellow("tile cache dir: #{d}")
          d
        rescue ex
          unless @@dir_failed
            @@dir_failed = true
            Egui::Log.yellow("tile cache dir failed: #{d.inspect} — #{ex}")
          end
          ""
        end
      end
    end

    def self.disabled? : Bool
      dir.empty?
    end

    def self.key(path : String, mtime : Int64) : String
      Digest::SHA256.hexdigest("#{path}|#{mtime}|#{TILE_MAX}")
    end

    def self.entry_file(k : String) : String
      File.join(dir, "#{k}.#{EXT}")
    end

    # HIT: байты плитки + LRU-touch; nil — мимо (нет записи / нет
    # stat / кэш выключен). БЕЗ мьютекса и БЕЗ лога: плиточные хиты
    # сыплются сотнями за скролл (лог остался бы у put — один раз на
    # фото); зовётся воркером лоадера — stat и чтение здесь легальны
    def self.get(path : String) : Bytes?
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
      bytes
    rescue
      nil
    end

    # MISS→запись: положить плитку и выселить старейших за лимит.
    # encode — вне мьютекса (мс DCT+Huffman), запись атомарная
    # (tmp+rename). rgba/w/h — кадр из лоадера, уже уменьшенный до
    # ~бокса: перелёты cover-ступени ≥2× усредняем до TILE_MAX
    # (плотность JPEG важнее честности ступени: ≥256px плитке хватает)
    def self.put(path : String, mtime : Int64, rgba : Bytes,
                 w : Int32, h : Int32) : Nil
      return if disabled? || w <= 0 || h <= 0
      t0 = Time.instant
      while {w, h}.max >= TILE_MAX * 2
        rgba, w, h = Images::Scale.box_average(rgba, w, h, 2)
      end
      bytes = Images.encode_jpeg(rgba, w, h, QUALITY)
      f = entry_file(key(path, mtime))
      @@mx.synchronize do
        tmp = "#{f}.tmp"
        File.write(tmp, bytes)
        File.rename(tmp, f)
        scan_total
        @@total += bytes.size
        @@entries += 1 if @@entries >= 0
        evict
      end
      Egui::Log.yellow("tile put: #{File.basename(path)} #{w}x#{h} " \
                       "#{bytes.size // 1024}КБ, encode " \
                       "#{(Time.instant - t0).total_milliseconds.round(1)}ms")
    rescue ex
      Egui::Log.yellow("tile put failed: #{ex}")
    end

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
      end
      if deleted > 0
        @@entries = {@@entries - deleted, 0}.max
      end
    end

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

    # очистить кэш: снести все записи, сбросить статистику. Имена
    # собираются ДО удаления (мутировать каталог во время each_child
    # нельзя)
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
      end
      Egui::Log.yellow("tile clear: #{n} записей")
      n
    rescue
      0
    end

    # снимок для страницы статистики хоста: записи, байты, лимит
    def self.stats : NamedTuple(files: Int32, bytes: Int64, limit: Int64)
      return {files: 0, bytes: 0_i64, limit: limit} if disabled?
      @@mx.synchronize do
        scan_total
        {files: {@@entries, 0}.max, bytes: @@total, limit: limit}
      end
    end
  end
end

# Генерация плиток: лоадер зовёт Storage.store_tile после ПОЛНОГО
# read+decode успешной бокс-джобы (миниатюра ОС не нашлась — иначе
# decode ушёл по быстрому пути). На Android не генерим: плитки
# закрывает loadThumbnail (потребление шва идёт предыдущим def'ом,
# наш LRU там всегда мимо — пустые записи не пишем). Дефолт ядра —
# no-op: приложения без gallery-набора ничего не замечают.
module Egui
  module SystemPorts
    module Storage
      def self.store_tile(path : String, mtime : Int64, rgba : Bytes,
                          w : Int32, h : Int32, box_w : Int32?,
                          box_h : Int32?) : Nil
        {% unless flag?(:android) %}
          if box_w && box_h &&
             {box_w, box_h}.max <= Egui::Widgets::TileCache::TILE_MAX
            Egui::Widgets::TileCache.put(path, mtime, rgba, w, h)
          end
        {% end %}
      end
    end
  end
end
