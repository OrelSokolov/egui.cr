# System port Storage: the ONLY door through which an app may turn a
# folder-picker result (or any user-chosen location) into a root it then
# reads and writes.
#
# The handle model: a root/location is one opaque String — either a real
# filesystem path (desktop, and on Android the app's own dirs, the only
# places scoped storage guarantees POSIX access) or an Android SAF tree
# document uri (`content://…`, picked with ACTION_OPEN_DOCUMENT_TREE and
# kept alive by a persistable grant taken by the bridge). Every node
# carries its own handle (children are listed, not path-joined: SAF
# document ids are provider-specific), so navigation is provider-agnostic.
#
# On Android a content uri routes through the sysport JNI bridge
# (system_ports/android.cr → EguiCrActivity tree* → ContentResolver/
# DocumentsContract); a real path must sit inside the app-owned dirs —
# `resolve_pick` refuses everything else, because POSIX writes anywhere
# else hit EROFS/EACCES (the "Unable to create directory '/content:'"
# class of crashes). Desktop handles are plain paths and the ops
# delegate to File/Dir — same contract, no behavior change.
#
# Chunked IO: `read_chunk`/`each_chunk` read a handle in bounded pieces
# so large files never sit whole in memory (hashing, RETR streaming).
# `write`/`append` send one bounded piece at a time — STOR/APPE-style
# callers accumulate chunks themselves. Chunked reads and tree walks
# (`walk`) are cooperative: a Fiber.yield per piece/directory keeps
# long jobs from starving the single-threaded scheduler. All ops fail
# soft (nil/false): a refused location is data, not an exception.

require "file_utils"

module Egui
  module SystemPorts
    module Storage
      # One node of a proxied tree: display name, kind, size (files),
      # mtime (unix seconds, 0 unknown) and the handle to address it.
      # `taken` — when the media was SHOT / first appeared (unix
      # seconds), 0 = unknown: a gallery sorts and groups by it where
      # the platform knows it better than mtime (MediaStore DATE_TAKEN;
      # the filesystem's birth time), falling back to mtime — see
      # `taken_time`. mtime alone misplaces a library: an edited photo
      # is "modified" today and jumps to the top.
      record Entry, name : String, dir : Bool, size : Int64, mtime : Int64, handle : String,
             taken : Int64 = 0_i64

      struct Entry
        # The date a gallery sorts and groups by: the capture date
        # where known, else mtime.
        def taken_time : Int64
          taken.zero? ? mtime : taken
        end

        # A copy with the capture date set (records are values; the
        # scanner replaces the listing's entry with it).
        def with_taken(t : Int64) : Entry
          Entry.new(name, dir, size, mtime, handle, t)
        end
      end

      # Default bounded piece for chunked reads.
      CHUNK = 64 * 1024

      # True for SAF handles (a folder/document uri from the pickers).
      def self.content_uri?(handle : String) : Bool
        handle.starts_with?("content:")
      end

      {% if flag?(:android) %}
        # App-owned dirs the platform guarantees writable through POSIX:
        # files/cache (+ the data dir itself) and the per-type external
        # files dirs. Nil elsewhere — desktop has no restriction, the
        # OS enforces its own rules.
        def self.allowed_roots : Array(String)?
          [Android::DIR_HOME, Android::DIR_CACHE, Android::DIR_FILES,
           Android::DIR_DOCUMENTS, Android::DIR_DOWNLOADS,
           Android::DIR_PICTURES, Android::DIR_MUSIC,
           Android::DIR_VIDEOS].map do |which|
            Android.dir(which)
          end.compact.uniq
        end

        def self.allowed?(path : String) : Bool
          expanded = File.expand_path(path)
          allowed_roots.any? do |root|
            expanded == root || expanded.starts_with?(File.join(root, ""))
          end
        end
      {% else %}
        def self.allowed_roots : Array(String)?
          nil
        end

        def self.allowed?(path : String) : Bool
          true
        end
      {% end %}

      # The single door for picker results: a usable root handle, or nil
      # when the pick is unusable (outside the allowed paths on Android,
      # a non-tree content uri, an unreadable grant).
      def self.resolve_pick(pick : String?) : String?
        return nil unless pick && !pick.empty?
        if content_uri?(pick)
          {% if flag?(:android) %}
            # Normalize the tree uri to its root document uri and verify
            # the grant actually answers.
            root = Android.tree_root(pick)
            return nil unless root
            stat(root) ? root : nil
          {% else %}
            nil
          {% end %}
        else
          path = File.expand_path(pick)
          allowed?(path) ? path : nil
        end
      end

      # ── node facts ───────────────────────────────────────────────────

      def self.stat(handle : String) : Entry?
        {% if flag?(:android) %}
          return saf_stat(handle) if content_uri?(handle)
        {% end %}
        info = File.info?(handle)
        return nil unless info
        Entry.new(File.basename(handle), info.directory?,
          info.size.to_i64, info.modification_time.to_unix, handle)
      end

      def self.exists?(handle : String) : Bool
        {% if flag?(:android) %}
          return !saf_stat(handle).nil? if content_uri?(handle)
        {% end %}
        File.exists?(handle)
      end

      def self.entries(dir_handle : String) : Array(Entry)?
        {% if flag?(:android) %}
          return saf_entries(dir_handle) if content_uri?(dir_handle)
        {% end %}
        return nil unless Dir.exists?(dir_handle)
        Dir.children(dir_handle).map do |name|
          path = File.join(dir_handle, name)
          if (info = File.info?(path))
            Entry.new(name, info.directory?, info.size.to_i64,
              info.modification_time.to_unix, path)
          end
        end.compact
      end

      # Direct child by name (nil when absent): SAF lists the parent and
      # matches — document ids cannot be joined like path segments.
      def self.child(dir_handle : String, name : String) : Entry?
        entries(dir_handle).try &.find { |e| e.name == name }
      end

      # Node for a `/`-separated rel path under `root_handle`: a walk on
      # SAF, a join for real paths. `rel` never escapes the root (`..`
      # segments are dropped — FTP-chroot style, callers already
      # normalize).
      def self.resolve(root_handle : String, rel : String) : Entry?
        segs = rel.split('/').reject { |s| s.empty? || s == "." || s == ".." }
        {% if flag?(:android) %}
          if content_uri?(root_handle)
            cur = stat(root_handle)
            return nil unless cur && cur.dir
            segs.each do |seg|
              cur = child(cur.not_nil!.handle, seg)
              return nil unless cur
            end
            return cur
          end
        {% end %}
        stat(segs.empty? ? root_handle : File.join(root_handle, File.join(segs)))
      end

      # ── read ─────────────────────────────────────────────────────────

      # `len` bytes at `offset`: empty Bytes = EOF/short read, nil = error.
      def self.read_chunk(handle : String, offset : Int64, len : Int32) : Bytes?
        return Bytes.empty if len <= 0
        {% if flag?(:android) %}
          return Android.tree_read(handle, offset, len) if content_uri?(handle)
        {% end %}
        File.open(handle, "r") do |f|
          f.seek(offset) if offset > 0
          buf = Bytes.new(len)
          n = f.read(buf)
          n <= 0 ? Bytes.empty : buf[0, n]
        end
      rescue
        nil
      end

      # Whole handle in bounded pieces, lazily; stops on EOF/error.
      # COOPERATIVE: each bounded piece is also a fairness boundary —
      # Fiber.yield per chunk keeps a multi-GB stream from monopolizing
      # the single-threaded Crystal scheduler (app frames keep pumping).
      # NOTE: don't call inside a DB transaction — the yield parks the
      # fiber while it still holds the write lock.
      def self.each_chunk(handle : String, chunk : Int32 = CHUNK, &) : Nil
        {% if flag?(:android) %}
          if content_uri?(handle)
            offset = 0_i64
            while (data = Android.tree_read(handle, offset, chunk))
              break if data.empty?
              yield data
              offset += data.size
              Fiber.yield
            end
            return
          end
        {% end %}
        File.open(handle, "r") do |f|
          buf = Bytes.new(chunk)
          while (n = f.read(buf)) > 0
            yield buf[0, n]
            Fiber.yield
          end
        end
      end

      def self.read_bytes(handle : String, cap : Int32 = 16 * 1024 * 1024) : Bytes?
        io = IO::Memory.new
        total = 0
        each_chunk(handle) do |data|
          return nil if (total += data.size) > cap
          io.write(data)
        end
        io.to_slice
      end

      # The whole handle read INTO a caller-owned buffer (the
      # reusable-read half of the decode buffer pool — see egui.cr
      # ImageLoader): no IO::Memory, no to_slice copy; the answer is a
      # PREFIX VIEW of `buf`, valid until the buffer goes back to its
      # pool. nil = error; a short read (file grew past buf.size)
      # truncates — callers size buf by stat. SAF content URIs read
      # chunk-by-chunk through the same bridge as each_chunk.
      def self.read_bytes_into(handle : String, buf : Bytes) : Bytes?
        {% if flag?(:android) %}
          if content_uri?(handle)
            off = 0_i64
            while off < buf.size
              len = {CHUNK, buf.size - off}.min
              data = Android.tree_read(handle, off, len)
              return nil unless data
              break if data.empty?
              data.copy_to(buf + off)
              off += data.size
            end
            return buf[0, off]
          end
        {% end %}
        File.open(handle, "r") do |f|
          off = 0
          while off < buf.size
            n = f.read(buf + off) # read fills at most the view's size
            break if n <= 0
            off += n
          end
          buf[0, off]
        end
      rescue
        nil
      end

      def self.read_text(handle : String) : String?
        read_bytes(handle).try { |b| String.new(b) }
      end

      # ── write / mutate ───────────────────────────────────────────────

      def self.write(handle : String, bytes : Bytes, append : Bool = false) : Bool
        {% if flag?(:android) %}
          return Android.tree_write(handle, bytes, append) if content_uri?(handle)
        {% end %}
        begin
          File.open(handle, append ? "a" : "w") { |f| f.write(bytes) }
          true
        rescue
          false
        end
      end

      # Create a document/file in `parent`: its new handle, or nil
      # (exists → use its handle instead; providers would "(1)"-rename).
      def self.create(parent_handle : String, name : String, dir : Bool) : String?
        {% if flag?(:android) %}
          return Android.tree_create(parent_handle, name, dir) if content_uri?(parent_handle)
        {% end %}
        path = File.join(parent_handle, name)
        return nil if File.exists?(path)
        if dir
          begin
            Dir.mkdir(path)
            path
          rescue
            nil
          end
        else
          begin
            File.touch(path)
            path
          rescue
            nil
          end
        end
      end

      def self.delete(handle : String) : Bool
        {% if flag?(:android) %}
          return Android.tree_delete(handle) if content_uri?(handle)
        {% end %}
        begin
          if File.directory?(handle)
            Dir.delete(handle)
          else
            File.delete(handle) if File.exists?(handle)
          end
          !File.exists?(handle)
        rescue
          false
        end
      end

      # Rename in place: the new handle, or nil when unsupported/failed
      # (SAF providers may refuse renameDocument).
      def self.rename(handle : String, new_name : String) : String?
        {% if flag?(:android) %}
          return Android.tree_rename(handle, new_name) if content_uri?(handle)
        {% end %}
        target = File.join(File.dirname(handle), new_name)
        return nil if File.exists?(target)
        begin
          File.rename(handle, target)
          target
        rescue
          nil
        end
      end

      # ── composites over the primitives ──────────────────────────────

      # Recursive walk of the tree under `root_handle` (real path or SAF
      # tree — both route through `entries`): yields (rel_path, Entry)
      # for FILES, descending into directories; dot-entries skipped
      # (indexing convention). COOPERATIVE: one Fiber.yield per
      # directory — a deep walk never monopolizes the single-threaded
      # Crystal scheduler (app frames keep pumping). Unreadable root is
      # a no-op, not an exception (fail-soft contract of the module).
      def self.walk(root_handle : String, & : String, Entry -> Nil) : Nil
        root = stat(root_handle)
        return unless root && root.dir
        stack = Deque(Tuple(Entry, String)).new
        stack.push({root, ""})
        while cur = stack.pop?
          entries(cur[0].handle).try &.each do |e|
            next if e.name.starts_with?('.')
            child_rel = cur[1].empty? ? e.name : "#{cur[1]}/#{e.name}"
            if e.dir
              stack.push({e, child_rel})
            else
              yield child_rel, e
            end
          end
          Fiber.yield
        end
      end

      # ── media library: globally sorted pages ────────────────────────

      # Порядок медиа-ленты. Глобальный — по всему источнику, а не по
      # загруженной странице: адаптер отдаёт страницы уже в этом порядке.
      enum MediaSort
        Newest   # свежие сверху (taken_time убыв.: дата съёмки, иначе mtime)
        Largest  # большие сверху (size убыв.)
        Smallest # маленькие сверху (size возр.)
      end

      # Адаптер держит индекс системной медиатеки, и #media_page листает
      # его независимо от handle источника (Android: MediaStore при
      # выданных правах — галерея показывает «всё медиа» устройства).
      def self.media_library? : Bool
        {% if flag?(:android) %}
          Android.media_images_perm?
        {% else %}
          false
        {% end %}
      end

      # Страница медиа источника: `limit` записей с `offset` в порядке
      # `sort`, только прошедшие предикат `media` (адаптеры с индексом ОС
      # предикат не применяют — индекс уже отобрал медиа). nil — адаптер
      # не даёт глобально отсортированный список (Android без прав:
      # остаётся постраничный walk приложения). `rescan` — первая
      # страница нового скана: файловый адаптер пересобирает индекс,
      # страницы дозагрузки идут из кэша.
      #
      # Android: порядок задаёт SQL индекса MediaStore (ORDER BY); курсор
      # течёт с начала, поэтому запрашиваем offset + limit и берём хвост
      # (лишние строки курсор прокручивает, поля не читая).
      # Файловая система: полный обход источника — скрытые записи и
      # пакеты медиатек (`.photoslibrary` — сотни тысяч файлов)
      # пропускаются, глубина ограничена (обход всегда конечен); один
      # раз на источник до rescan, сортировка в памяти, страница — срез.
      def self.media_page(root_handle : String, sort : MediaSort,
                          offset : Int32, limit : Int32, rescan : Bool = false,
                          &media : Entry -> Bool) : Array(Entry)?
        # захват ДО макро-ветки: внутри {% if %} блочный параметр не виден
        predicate = media
        {% if flag?(:android) %}
          return nil unless Android.media_images_perm?
          media = Android.media_images(offset + limit, sort)
          return nil unless media
          media_sort!(media, sort)
          media[offset..]? || [] of Entry
        {% else %}
          media_fs_page(root_handle, sort, offset, limit, rescan, predicate)
        {% end %}
      end

      # Общее число медиа источника — знаменатель «показано X/Y»; отбор
      # тот же, что у #media_page. nil — адаптер не знает (Android без
      # прав). Android: счётчик индекса MediaStore, отдельный запрос.
      # Файловая система: размер индекса #media_page (если его ещё не
      # было — обход источника, в следующий раз из кэша).
      def self.media_count(root_handle : String, &media : Entry -> Bool) : Int32?
        predicate = media
        {% if flag?(:android) %}
          Android.media_count
        {% else %}
          @@media_index_mx.synchronize { media_fs_index(root_handle, false, predicate).size }
        {% end %}
      end

      # Общий порядок ленты: ключ сортировки, при равенстве — handle
      # (детерминированно: страницы по offset не должны «плыть»).
      # «Свежие» — по Entry#taken_time (индекс медиатеки знает дату
      # съёмки; файловый адаптер — более ранняя из даты создания и mtime),
      # не по одному mtime: отредактированное фото иначе прыгает наверх.
      # Сортирует список в памяти — страницы адаптеров без полного
      # индекса (постраничный walk) выравнивают им тем же порядком.
      def self.media_sort!(items : Array(Entry), sort : MediaSort) : Nil
        items.sort! { |a, b| media_cmp(a, b, sort) }
      end

      private def self.media_cmp(a : Entry, b : Entry, sort : MediaSort) : Int32
        key = if sort.newest?
                b.taken_time <=> a.taken_time
              elsif sort.largest?
                b.size <=> a.size
              else
                a.size <=> b.size
              end
        key.zero? ? (a.handle <=> b.handle) : key
      end

      {% unless flag?(:android) %}
        # Индекс файлового адаптера: полный обход источника → медиа-
        # записи (ключ — handle корня). Пересобирается только по rescan.
        @@media_index = {} of String => Array(Entry)
        @@media_index_mx = Mutex.new

        # Глубина обхода от корня (0 — дети корня): скан всегда конечен.
        MEDIA_WALK_DEPTH = 16

        private def self.media_fs_page(root_handle : String, sort : MediaSort,
                                       offset : Int32, limit : Int32, rescan : Bool,
                                       predicate : Entry -> Bool) : Array(Entry)
          @@media_index_mx.synchronize do
            sorted = media_fs_index(root_handle, rescan, predicate).dup
            media_sort!(sorted, sort)
            sorted[offset, limit]? || [] of Entry
          end
        end

        # Индекс источника — из кэша, по rescan — полный обход заново.
        # Только под @@media_index_mx.
        private def self.media_fs_index(root_handle : String, rescan : Bool,
                                        predicate : Entry -> Bool) : Array(Entry)
          @@media_index.delete(root_handle) if rescan
          list = @@media_index[root_handle]?
          unless list
            list = media_fs_walk(root_handle, predicate)
            @@media_index[root_handle] = list
          end
          list
        end

        private def self.media_fs_walk(root_handle : String,
                                       predicate : Entry -> Bool) : Array(Entry)
          items = [] of Entry
          root = stat(root_handle)
          return items unless root && root.dir
          stack = Deque({Entry, Int32}).new
          stack.push({root, 0})
          while cur = stack.pop?
            entries(cur[0].handle).try &.each do |e|
              next if e.name.starts_with?('.')
              if e.dir
                next if e.name.ends_with?(".photoslibrary")
                stack.push({e, cur[1] + 1}) if cur[1] < MEDIA_WALK_DEPTH
              elsif predicate.call(e)
                items << media_dated(e)
              end
            end
          end
          items
        end

        # Дата записи файловой системы — только то, что уже знает stat,
        # без чтения файла: более ранняя из даты СОЗДАНИЯ (birth time,
        # macOS; в File::Info её нет — LibC.stat) и mtime. Правило
        # закрывает оба типичных сбоя mtime: отредактированное фото
        # (mtime сегодня, создано раньше) и копию без сохранения
        # времени (birth time — время копии, mtime — оригинал). birth
        # time недоступна или не раньше mtime — taken = 0 → mtime.
        private def self.media_dated(e : Entry) : Entry
          {% if flag?(:darwin) %}
            birth = media_birth(e.handle)
            return e unless birth && birth > 0 && birth < e.mtime
            e.with_taken(birth)
          {% else %}
            e
          {% end %}
        end

        {% if flag?(:darwin) %}
          private def self.media_birth(handle : String) : Int64?
            st = LibC::Stat.new
            return nil unless LibC.stat(handle, pointerof(st)) == 0
            st.st_birthtimespec.tv_sec.to_i64
          end
        {% end %}
      {% end %}

      # Ensure `/a/b` exists under the root (mkdir_p semantics): the
      # deepest dir's handle, or nil.
      def self.mkdir_rel(root_handle : String, rel : String) : String?
        segs = rel.split('/').reject { |s| s.empty? || s == "." || s == ".." }
        {% if flag?(:android) %}
          if content_uri?(root_handle)
            cur = stat(root_handle)
            return nil unless cur && cur.dir
            segs.each do |seg|
              nxt = child(cur.not_nil!.handle, seg)
              unless nxt
                handle = create(cur.not_nil!.handle, seg, true)
                nxt = handle ? Entry.new(seg, true, 0_i64, 0_i64, handle) : nil
              end
              return nil unless nxt && nxt.dir
              cur = nxt
            end
            return cur.not_nil!.handle
          end
        {% end %}
        path = File.expand_path(File.join(root_handle, File.join(segs)))
        begin
          FileUtils.mkdir_p(path)
          path
        rescue
          nil
        end
      end

      # Write (overwrite) a file by rel path, creating dirs and the
      # document as needed.
      def self.write_rel(root_handle : String, rel : String, bytes : Bytes) : Bool
        append_rel(root_handle, rel, bytes, create_only: true)
      end

      # Append a piece; the first piece of a fresh file creates it
      # (`create_only` rewrites semantics for the very first write).
      def self.append_rel(root_handle : String, rel : String, bytes : Bytes,
                          create_only : Bool = false) : Bool
        name = rel.split('/').reject(&.empty?).last? || return false
        parent_rel = rel.rindex('/') || 0
        parent = mkdir_rel(root_handle, parent_rel.positive? ? rel[0, parent_rel] : "")
        return false unless parent
        existing = child(parent, name)
        if existing
          write(existing.handle, bytes, append: !create_only)
        elsif (handle = create(parent, name, false))
          write(handle, bytes, append: false)
        else
          false
        end
      end

      # Human name for UI: the document's display name / path basename.
      def self.display_name(handle : String) : String
        {% if flag?(:android) %}
          return (stat(handle).try(&.name) || handle) if content_uri?(handle)
        {% end %}
        File.basename(handle)
      end

      # Миниатюра-байты для handle под известный бокс (движковый
      # ImageLoader зовёт ДО полного чтения): на Android — кэш
      # MediaProvider через loadThumbnail (JPEG под запрошенный
      # размер), прочее — nil, полный путь чтения+декода. Смысл:
      # плитка сетки не тянет мегабайты полного файла через SAF и не
      # декодирует весь кадр.
      def self.thumbnail_bytes?(handle : String, box_w : Int32,
                                box_h : Int32) : Bytes?
        {% if flag?(:android) %}
          if handle.starts_with?("content://media/")
            Android.media_thumbnail(handle, box_w, box_h)
          end
        {% else %}
          nil
        {% end %}
      end

      # Шов генерации дисковых плиток: ImageLoader зовёт ПОСЛЕ полного
      # read+decode УСПЕШНОЙ бокс-джобы (миниатюра ОС не нашлась —
      # иначе decode ушёл бы по быстрому пути #thumbnail_bytes?):
      # хост может сохранить уменьшенную плитку, чтобы следующий
      # холодный старт / TTL-ревалид слота прочитал килобайты вместо
      # полного кадра. box_w/box_h — бокс джобы (хост сам решает,
      # какой класс класть; nil — полный кадр). Дефолт — no-op:
      # gallery-набор виджетов подменяет его дисковым LRU плиток
      # (widgets/tile_cache.cr), приложения без набора ничего не
      # замечают
      def self.store_tile(path : String, mtime : Int64, rgba : Bytes,
                          w : Int32, h : Int32, box_w : Int32?,
                          box_h : Int32?) : Nil
        nil
      end

      # Desktop leg of #video_thumbnail_bytes?: the sokol driver wires
      # its shim's egui_cr_desktop_media_thumbnail here (macOS QuickLook /
      # Windows thumbcache → JPEG bytes, copied out of the shim's malloc).
      # nil — the headless core (specs) links Storage without native
      # code: no desktop thumbnails there.
      class_property desktop_thumbnail : Proc(String, Int32, Int32, Bytes?)? = nil

      # Миниатюра ОС для ВИДЕО-файла под известный бокс (JPEG-байты) —
      # единственный способ получить кадр без декода видео, поэтому
      # сетки галерей отдают видео-плитки лоадеру с thumb_only
      # (image_loader.cr). Android — loadThumbnail (как
      # #thumbnail_bytes?); macOS — QuickLook (кэш Finder, на промахе
      # quicklookd генерирует и кэширует), Windows — кэш Explorer
      # (IThumbnailCache, промах экспортирует сам shell). Фото десктопа
      # сюда не ходят: их собственный путь (EXIF-миниатюра / scaled-декод)
      # быстрее холодного QuickLook (~1 мс против ~15 мс). nil — ОС не
      # дала: лоадер роняет thumb_only-джоб, файл не читает.
      def self.video_thumbnail_bytes?(handle : String, box_w : Int32,
                                      box_h : Int32) : Bytes?
        {% if flag?(:android) %}
          if handle.starts_with?("content://media/")
            Android.media_thumbnail(handle, box_w, box_h)
          end
        {% else %}
          desktop_thumbnail.try &.call(handle, box_w, box_h)
        {% end %}
      end

      # Путь для плеера, открывающего ФАЙЛОВЫЙ путь (FFmpeg file:
      # protocol умеет только пути), из handle, который путём не
      # является: Android content:// → "/proc/self/fd/<n>" (порт
      # Android.media_fd — openFileDescriptor; ядро даёт путь
      # открываться и seek-аться, пока fd жив, а плеер открывает его
      # несколько раз: видео, аудио, hw-probe). Файловые пути и прочие
      # платформы — сам handle. nil — провайдер отказал.
      def self.playback_path?(handle : String) : String?
        {% if flag?(:android) %}
          if content_uri?(handle)
            Android.media_fd(handle).try { |fd| "/proc/self/fd/#{fd}" }
          else
            handle
          end
        {% else %}
          handle
        {% end %}
      end

      # Освободить путь из #playback_path? — закрыть fd за
      # "/proc/self/fd/<n>" (после закрытия плеером). Файловые пути —
      # no-op.
      def self.release_playback_path(path : String) : Nil
        {% if flag?(:android) %}
          if path.starts_with?("/proc/self/fd/")
            LibC.close(path.rchop("/proc/self/fd/").to_i? || -1)
          end
        {% end %}
      end

      # ── android: SAF wire parsing ────────────────────────────────────

      {% if flag?(:android) %}
        # "D|F\tsize\tmtime\tname" for a document uri, or nil.
        private def self.saf_stat(handle : String) : Entry?
          raw = Android.tree_stat(handle)
          return nil unless raw
          parts = raw.split('\t')
          return nil unless parts.size >= 4 && (parts[0] == "D" || parts[0] == "F")
          Entry.new(parts[3], parts[0] == "D",
            parts[1].to_i64? || 0_i64, parts[2].to_i64? || 0_i64, handle)
        end

        # Child listing wire: "name\tD|F\tsize\tmtime\turi" per line
        # ("" = empty dir, nil = query failed).
        private def self.saf_entries(dir_handle : String) : Array(Entry)?
          raw = Android.tree_list(dir_handle)
          return nil unless raw # query failed / not a dir
          return [] of Entry if raw.empty?
          raw.split('\n').map do |line|
            parts = line.split('\t')
            next nil unless parts.size >= 5 && (parts[1] == "D" || parts[1] == "F")
            Entry.new(parts[0], parts[1] == "D",
              parts[2].to_i64? || 0_i64, parts[3].to_i64? || 0_i64, parts[4])
          end.compact
        end
      {% end %}
    end
  end
end
