# Android system-ports bridge (ANDROID_SUPPORT_PLAN.md, phase 7): the JNI
# surface behind the ports when the app runs as an Android NativeActivity.
#
# Crystal (sokol's loop thread) calls the egui_cr_android_* functions in
# src/c_extensions/sokol_shim.c, which invoke static helpers on
# com.eguicr.ime.EguiCrActivity. Results the OS delivers asynchronously on
# the Java UI thread (SAF picker via onActivityResult, MessageBox confirm
# buttons, clipboard changes, orientation changes) land in a mutex ring
# that #pump — wired into Sokol#on_frame next to the IME drain —
# translates back into port completions between frames.
#
# Headless/desktop builds compile the constants only: every port file
# reaches this module behind `flag?(:android)` branches.

module Egui
  module SystemPorts
    module Android
      # __system_property_get: app processes see no shell env, so
      # device-only switches (EGUI_BENCH's HUD, the alloc log) read a
      # debug.* property instead — set from adb BEFORE launch:
      #   adb shell setprop debug.egui.bench 1
      # Returns the value's byte length; the buffer gets a NUL.
      lib LibProps
        fun get = __system_property_get(name : UInt8*, value : UInt8*) : Int32
      end

      def self.prop_get(name : String, buf : UInt8*, cap : Int32) : Int32
        LibProps.get(name.to_unsafe, buf)
      end

      # SAF picker kinds (Intent actions, mirrored in the shim).
      SAF_OPEN      = 1
      SAF_SAVE      = 2
      SAF_TREE      = 3
      SAF_OPEN_MULTI = 4

      # sysDir ids: 0 files / 1 cache / 2 home / 3 documents /
      # 4 downloads / 5 pictures / 6 music / 7 videos.
      DIR_FILES      = 0
      DIR_CACHE      = 1
      DIR_HOME       = 2
      DIR_DOCUMENTS  = 3
      DIR_DOWNLOADS  = 4
      DIR_PICTURES   = 5
      DIR_MUSIC      = 6
      DIR_VIDEOS     = 7

      # netState flags (SystemPorts::Network): bit flags of the
      # connectivity report — Wi-Fi association, radio switch, any
      # connection.
      NET_WIFI_CONNECTED = 1
      NET_WIFI_RADIO     = 2
      NET_ONLINE         = 4

      {% if flag?(:android) %}
        lib LibAndroidSys
          struct SysRec
            type : Int32
            seq : Int32
            value : Int32
            path : UInt8[4096]
          end

          fun notify = egui_cr_android_notify(title : UInt8*, body : UInt8*) : Void
          fun open_url = egui_cr_android_open_url(url : UInt8*) : Int32
          fun view_dir = egui_cr_android_view_dir(uri : UInt8*) : Int32
          fun view_file = egui_cr_android_view_file(uri : UInt8*) : Int32
          fun view_downloads = egui_cr_android_view_downloads : Int32
          fun msgbox = egui_cr_android_msgbox(level : Int32, title : UInt8*, msg : UInt8*, confirm : Int32) : Void
          fun clipboard_set = egui_cr_android_clipboard_set(text : UInt8*) : Void
          fun clipboard_get = egui_cr_android_clipboard_get : UInt8*
          fun saf_start = egui_cr_android_saf_start(seq : Int32, kind : Int32, title : UInt8*, mime : UInt8*, default_name : UInt8*) : Int32
          fun net_state = egui_cr_android_net_state : Int32
          fun sys_pop = egui_cr_android_sys_pop(out : SysRec*, cap : Int32) : Int32
          fun sys_pending = egui_cr_android_sys_pending : Int32
          fun dir = egui_cr_android_dir(which : Int32, out : UInt8*, cap : Int32) : Int32
          fun read_uri_text = egui_cr_android_read_uri_text(uri : UInt8*) : UInt8*
          fun mem_free = egui_cr_mem_free(p : Void*) : Void
          fun tree_root = egui_cr_android_tree_root(uri : UInt8*) : UInt8*
          fun tree_stat = egui_cr_android_tree_stat(uri : UInt8*) : UInt8*
          fun tree_list = egui_cr_android_tree_list(uri : UInt8*) : UInt8*
          fun tree_rename = egui_cr_android_tree_rename(uri : UInt8*, name : UInt8*) : UInt8*
          fun tree_create = egui_cr_android_tree_create(parent : UInt8*, name : UInt8*, mime : UInt8*) : UInt8*
          fun tree_delete = egui_cr_android_tree_delete(uri : UInt8*) : Int32
          fun tree_write = egui_cr_android_tree_write(uri : UInt8*, bytes : UInt8*, len : Int32, append : Int32) : Int32
          fun tree_read = egui_cr_android_tree_read(uri : UInt8*, offset : Int64, len : Int32, out_len : Int64*) : UInt8*
          fun media_perm = egui_cr_media_perm : Int32
          fun media_perm_request = egui_cr_media_perm_request : Void
          fun media_video_perm = egui_cr_media_video_perm : Int32
          fun media_video_perm_request = egui_cr_media_video_perm_request : Void
          fun media_images = egui_cr_android_media_images(limit : Int32, sort : Int32) : UInt8*
          fun media_count = egui_cr_android_media_count : Int32
          fun media_fd = egui_cr_android_media_fd(uri : UInt8*) : Int32
          fun media_thumbnail = egui_cr_android_media_thumbnail(uri : UInt8*, w : Int32, h : Int32, out_len : Int64*) : UInt8*
          fun tray_start = egui_cr_android_tray_start(title : UInt8*, text : UInt8*, actions : UInt8*) : Int32
          fun tray_update = egui_cr_android_tray_update(title : UInt8*, text : UInt8*, actions : UInt8*) : Void
          fun tray_stop = egui_cr_android_tray_stop : Void
          fun tray_lock_visibility = egui_cr_android_tray_lock_visibility(v : Int32) : Void
          fun alarm_arm = egui_cr_android_alarm_arm(id : UInt8*, at_ms : Int64, sound : Int32) : Int32
          fun alarm_cancel = egui_cr_android_alarm_cancel(id : UInt8*) : Int32
          fun alarm_status = egui_cr_android_alarm_status : Int32
          fun alarm_request = egui_cr_android_alarm_request : Int32
          fun alarm_complete = egui_cr_android_alarm_complete : Int32
          fun alarm_play = egui_cr_android_alarm_play(path : UInt8*) : Int32
          fun alarm_sound_path = egui_cr_android_alarm_sound_path(path : UInt8*) : Int32
          fun alarm_sound_stop = egui_cr_android_alarm_sound_stop : Int32
          fun alarm_sound_playing = egui_cr_android_alarm_sound_playing : Int32
          fun alarm_last_error = egui_cr_android_alarm_last_error : UInt8*
          fun battery_ignored = egui_cr_android_battery_ignored : Int32
          fun battery_request = egui_cr_android_battery_request : Int32
        end

        @@saf_seq = 0
        @@saf = {} of Int32 => AsyncDialogs::Request
        @@confirm_cb : (Bool ->)?

        # Notification port: fire-and-forget. On API 33+ the first call
        # triggers the POST_NOTIFICATIONS request from the activity; until
        # the user grants it the system drops the notification silently —
        # never an error for the app.
        def self.notify(title : String, body : String) : Nil
          LibAndroidSys.notify(title.to_unsafe, body.to_unsafe)
        end

        # Shell port OpenUrl: ACTION_VIEW with the default handler.
        def self.open_url(url : String) : Bool
          LibAndroidSys.open_url(url.to_unsafe) != 0
        end

        # Shell port RevealInFolder: ACTION_VIEW with the directory
        # MIME type — the system DocumentsUI ("Files") opens the folder
        # itself; the data-only OpenUrl form resolves elsewhere.
        def self.view_dir(uri : String) : Bool
          uri.to_unsafe
          LibAndroidSys.view_dir(uri.to_unsafe) != 0
        end

        # Shell port FileOpen: ACTION_VIEW with the MIME type the
        # ContentResolver reports for the document — the default app
        # for that type opens the file (the double-click behavior).
        def self.view_file(uri : String) : Bool
          uri.to_unsafe
          LibAndroidSys.view_file(uri.to_unsafe) != 0
        end

        # The system "Downloads" screen (DownloadManager UI) — the
        # fallback for folders in app-private dirs the file manager
        # cannot see (Android/data is closed to it since Android 11).
        def self.view_downloads : Bool
          LibAndroidSys.view_downloads != 0
        end

        # MessageBox level ids (EguiCrActivity.showMessageBox).
        MSG_INFO    = 0
        MSG_WARNING = 1
        MSG_ERROR   = 2
        MSG_QUESTION = 3

        def self.msgbox(level : Int32, title : String, message : String) : Nil
          LibAndroidSys.msgbox(level, title.to_unsafe, message.to_unsafe, 0)
        end

        # Yes/no box; the answer arrives in #pump on a later frame.
        def self.confirm_async(title : String, message : String,
                               &on_result : Bool ->) : Nil
          @@confirm_cb = on_result
          LibAndroidSys.msgbox(MSG_QUESTION, title.to_unsafe,
                               message.to_unsafe, 1)
        end

        # Yes/no box without a callback — the sync-confirm fallback on
        # Android, where the answer cannot return synchronously (the
        # dialog runs on the OS UI thread; blocking the frame loop would
        # stall input dispatch → ANR).
        def self.confirm_box(title : String, message : String) : Nil
          LibAndroidSys.msgbox(MSG_QUESTION, title.to_unsafe,
                               message.to_unsafe, 1)
        end

        # Clipboard: set writes through ClipboardManager and warms the
        # native cache; get reads the cache kept current by the Java-side
        # OnPrimaryClipChangedListener (the UI thread is the only one
        # allowed to read the system clipboard).
        def self.clipboard_set(text : String) : Nil
          text.to_unsafe # ensure a contiguous buffer
          LibAndroidSys.clipboard_set(text.to_unsafe)
        end

        def self.clipboard_get : String?
          ptr = LibAndroidSys.clipboard_get
          return nil if ptr.null?
          begin
            String.new(ptr)
          ensure
            LibAndroidSys.mem_free(ptr.as(Void*))
          end
        end

        # UserDirs: one JNI roundtrip per dir, cached by the caller.
        def self.dir(which : Int32) : String?
          buf = StaticArray(UInt8, 512).new(0)
          return nil if LibAndroidSys.dir(which, buf.to_unsafe, 512) == 0
          String.new(buf.to_unsafe)
        end

        # Network (SystemPorts::Network): connectivity flags —
        # NET_WIFI_CONNECTED / NET_WIFI_RADIO / NET_ONLINE bit-or'd;
        # negative when the JNI surface is unavailable. Pull-only, cheap
        # enough to call from update.
        def self.net_state : Int32
          LibAndroidSys.net_state
        end

        # Up to ~64 KB of a content:// document OR a local file path (the
        # open-pick results are local paths) as text; nil when the
        # resolver/filesystem refuses.
        def self.read_uri_text(uri : String) : String?
          ptr = LibAndroidSys.read_uri_text(uri.to_unsafe)
          return nil if ptr.null?
          begin
            String.new(ptr)
          ensure
            LibAndroidSys.mem_free(ptr.as(Void*))
          end
        end

        # ── SAF tree VFS (SystemPorts::Storage) ──────────────────────────
        # Thin JNI wrappers for the EguiCrActivity tree* methods; the
        # proxy semantics (handle model, wire formats) live in
        # system_ports/storage.cr. Malloc'd results are copied into
        # Crystal strings/bytes and freed on the spot.

        private def self.tree_str(&call : -> UInt8*) : String?
          ptr = call.call
          return nil if ptr.null?
          begin
            String.new(ptr)
          ensure
            LibAndroidSys.mem_free(ptr.as(Void*))
          end
        end

        # Root DOCUMENT uri of a tree pick (nil when not a tree uri).
        def self.tree_root(tree_uri : String) : String?
          tree_str { LibAndroidSys.tree_root(tree_uri.to_unsafe) }
        end

        # "D|F\tsize\tmtime\tname" for a document uri, or nil.
        def self.tree_stat(uri : String) : String?
          tree_str { LibAndroidSys.tree_stat(uri.to_unsafe) }
        end

        # Child listing: "name\tD|F\tsize\tmtime\turi" per line
        # ("" = empty dir, nil = query failed).
        def self.tree_list(dir_uri : String) : String?
          tree_str { LibAndroidSys.tree_list(dir_uri.to_unsafe) }
        end

        # Create a document in `parent`; new uri or nil.
        def self.tree_create(parent : String, name : String, dir : Bool) : String?
          mime = dir ? "vnd.android.document/directory" : "application/octet-stream"
          # ensure contiguous buffers before the C call
          parent.to_unsafe
          name.to_unsafe
          mime.to_unsafe
          tree_str { LibAndroidSys.tree_create(parent.to_unsafe, name.to_unsafe, mime.to_unsafe) }
        end

        # New uri after rename, or nil (unsupported / failed).
        def self.tree_rename(uri : String, name : String) : String?
          uri.to_unsafe
          name.to_unsafe
          tree_str { LibAndroidSys.tree_rename(uri.to_unsafe, name.to_unsafe) }
        end

        def self.tree_delete(uri : String) : Bool
          uri.to_unsafe
          LibAndroidSys.tree_delete(uri.to_unsafe) != 0
        end

        def self.tree_write(uri : String, bytes : Bytes, append : Bool) : Bool
          uri.to_unsafe
          LibAndroidSys.tree_write(uri.to_unsafe, bytes.to_unsafe,
            bytes.size, append ? 1 : 0) != 0
        end

        # `len` bytes at `offset`; empty = EOF, nil = error.
        # NOTE: байты КОПИРУЮТСЯ до mem_free — Slice.new над C-памятью
        # это вью без копирования; без копирования вызывающий получает
        # dangling-слайс (use-after-free: маллок переиспользуется
        # под следующий аллокационный запрос — «зелёные пиксели» и
        # спорадические падения декода на Android).
        def self.tree_read(uri : String, offset : Int64, len : Int32) : Bytes?
          uri.to_unsafe
          out_len = 0_i64
          ptr = LibAndroidSys.tree_read(uri.to_unsafe, offset, len,
            pointerof(out_len))
          return nil if ptr.null?
          begin
            buf = Bytes.new(out_len.to_i32)
            buf.copy_from(ptr.as(Pointer(UInt8)), buf.size) if buf.size > 0
            buf
          ensure
            LibAndroidSys.mem_free(ptr.as(Void*))
          end
        end

        # ── MediaStore: индекс медиатеки ─────────────────────────────────
        # Один запрос вместо SAF-walk'а (treeList на каждую папку +
        # FUSE-stat на каждый файл = секунды на телефоне). Права
        # READ_MEDIA_IMAGES — poll-request, как у камеры/микрофона:
        # octo.yml permissions: [media_images] объявляет их в манифесте,
        # runtime-диалог поднимает request_media_images_perm. Видео в
        # индексе — отдельное READ_MEDIA_VIDEO (API 33+, octo.yml
        # "media_video"; на старых устройствах их покрывает
        # READ_EXTERNAL_STORAGE из media_images): без него MediaProvider
        # отфильтровывает видеостроки и список остаётся только с фото.

        # Выдано ли READ_MEDIA_IMAGES (READ_EXTERNAL_STORAGE до API 33).
        def self.media_images_perm? : Bool
          LibAndroidSys.media_perm == 1
        end

        # Показать системный диалог прав (no-op, если уже выдано).
        def self.request_media_images_perm : Nil
          LibAndroidSys.media_perm_request
        end

        # Выдано ли READ_MEDIA_VIDEO (до API 33 — те же права, что у
        # изображений: READ_EXTERNAL_STORAGE покрывает и видео).
        def self.media_video_perm? : Bool
          LibAndroidSys.media_video_perm == 1
        end

        def self.request_media_video_perm : Nil
          LibAndroidSys.media_video_perm_request
        end

        # Изображения И видео устройства из индекса в порядке `sort`
        # (Storage::MediaSort — ORDER BY задаёт SQL MediaStore), `limit`
        # строк с начала: "name\tsize\tmtime\turi\ttaken" (uri —
        # content://media/external/{images,video}/media/<id>: treeStat/
        # treeRead принимают plain document uri, так что путь декода не
        # меняется; видео — только при выданном media_video_perm?).
        # taken — дата СЪЁМКИ в мс (тот же ключ, которым «Свежие»
        # отсортировал курсор: DATE_TAKEN из EXIF, откат на дату
        # добавления/изменения; 0 — неизвестна) → Entry#taken в секундах.
        # nil — нет прав / запрос не удался.
        def self.media_images(limit : Int32, sort : Storage::MediaSort = :newest) : Array(Storage::Entry)?
          ptr = LibAndroidSys.media_images(limit, sort.value)
          return nil if ptr.null?
          raw = begin
            String.new(ptr)
          ensure
            LibAndroidSys.mem_free(ptr.as(Void*))
          end
          return nil if raw.empty?
          raw.split('\n').map do |line|
            parts = line.split('\t')
            next nil unless parts.size >= 4
            taken = parts[4]?.try(&.to_i64?).try { |ms| ms // 1000 } || 0_i64
            Storage::Entry.new(parts[0], false,
              parts[1].to_i64? || 0_i64, parts[2].to_i64? || 0_i64, parts[3],
              taken)
          end.compact
        end

        # Число строк в индексе медиатеки — тот же отбор, что у media_images
        # (изображения и видео); счётчик отдаёт сам курсор, строки не
        # читаются. nil — нет прав / запрос не удался.
        def self.media_count : Int32?
          n = LibAndroidSys.media_count
          n < 0 ? nil : n
        end

        # Отделённый read-fd для content-uri (nil — провайдер отказал /
        # не медиа): fd принадлежит вызывающему, закрыть close(2) —
        # Storage#release_playback_path. Плееру путём — "/proc/self/fd/N"
        # (Storage#playback_path?).
        def self.media_fd(uri : String) : Int32?
          fd = LibAndroidSys.media_fd(uri)
          fd >= 0 ? fd : nil
        end

        # JPEG-байты миниатюры ОС для media-uri (кэш MediaProvider,
        # loadThumbnail — наследник DCIM/.thumbnails/.thumbdata),
        # минимум w×h; nil — нет (не media-uri / провайдер отказал).
        # NOTE: копия до mem_free — см. tree_read (use-after-free).
        def self.media_thumbnail(uri : String, w : Int32, h : Int32) : Bytes?
          uri.to_unsafe
          out_len = 0_i64
          ptr = LibAndroidSys.media_thumbnail(uri.to_unsafe, w, h,
            pointerof(out_len))
          return nil if ptr.null?
          begin
            buf = Bytes.new(out_len.to_i32)
            buf.copy_from(ptr.as(Pointer(UInt8)), buf.size) if buf.size > 0
            buf
          ensure
            LibAndroidSys.mem_free(ptr.as(Void*))
          end
        end

        # ── MobileTray (SystemPorts::MobileTray) ─────────────────────────
        # The tray's mobile twin: an ongoing notification over a
        # foreground service (EguiCrTrayService). `actions` is the
        # whole bundle — "id:title" lines; the service rebuilds the
        # notification from it. Start returns 0 when the platform
        # refused (missing FGS permission), never raises.

        def self.tray_start(title : String, text : String,
                            actions : String) : Bool
          title.to_unsafe
          text.to_unsafe
          actions.to_unsafe
          LibAndroidSys.tray_start(title.to_unsafe, text.to_unsafe,
            actions.to_unsafe) != 0
        end

        def self.tray_update(title : String, text : String,
                             actions : String) : Nil
          title.to_unsafe
          text.to_unsafe
          actions.to_unsafe
          LibAndroidSys.tray_update(title.to_unsafe, text.to_unsafe,
            actions.to_unsafe)
        end

        def self.tray_stop : Nil
          LibAndroidSys.tray_stop
        end

        # Lock-screen visibility of the tray block (raw
        # Notification.VISIBILITY_*). Fire-and-forget: the Java static
        # stores it and re-posts the block when live.
        def self.tray_lock_visibility(v : Int32) : Nil
          LibAndroidSys.tray_lock_visibility(v)
        end

        # ── Alarm ring (SystemPorts::Alarm) ──────────────────────────────
        # The wake-and-ring surface (EguiCrAlarmService): arm schedules
        # through AlarmManager (sound=true → setAlarmClock — Doze-proof
        # and FGS-start-allowlisting; sound=false → setExactAndAllow-
        # WhileIdle), fire arrives in #pump (sys type 5, id in the path
        # slot). Refusals return false, never raise.

        def self.alarm_arm(id : String, at_ms : Int64, sound : Bool) : Bool
          id.to_unsafe
          LibAndroidSys.alarm_arm(id.to_unsafe, at_ms, sound ? 1 : 0) != 0
        end

        def self.alarm_cancel(id : String) : Bool
          id.to_unsafe
          LibAndroidSys.alarm_cancel(id.to_unsafe) != 0
        end

        # 1 exact alarms granted / 0 not grantable right now.
        def self.alarm_status : Int32
          LibAndroidSys.alarm_status
        end

        def self.alarm_request : Bool
          LibAndroidSys.alarm_request != 0
        end

        # Ring teardown (dismiss/stop): drop the alarm notification,
        # stop the FGS, release the CPU hold. Fire-and-forget.
        def self.alarm_complete : Nil
          LibAndroidSys.alarm_complete
        end

        # ── звонок: звук через сервис ──────────────────────────────────
        # MediaPlayer сервиса (USAGE_ALARM) — не miniaudio: вендорские
        # менеджеры рвут native-устройства в фоне, а Java-плеер играет
        # на системной alarm-lane безотказно. Path — файл в data dir.

        def self.alarm_play(path : String) : Bool
          path.to_unsafe
          LibAndroidSys.alarm_play(path.to_unsafe) != 0
        end

        # Путь звука, который FGS звонит САМ в момент доставки
        # (EguiCrAlarmService.onStartCommand): приложение публикует файл
        # при арме — звонок не ждёт пробуждения кадра приложения.
        def self.alarm_sound_path(path : String) : Nil
          path.to_unsafe
          LibAndroidSys.alarm_sound_path(path.to_unsafe)
        end

        # Оптимизация батареи — МЯГКАЯ рекомендация для будильных
        # приложений (dontkillmyapp): OEM-менеджеры батареи убивают
        # процесс, из которого армили. battery_ignored? — текущее
        # состояние; battery_request открывает системный диалог (где он
        # есть) или список оптимизаций. Не гейт: звонок не зависит от
        # этого, на части ROM запрос недоступен — тихий false.
        def self.battery_ignored? : Bool
          LibAndroidSys.battery_ignored != 0
        end

        def self.battery_request : Bool
          LibAndroidSys.battery_request != 0
        end

        def self.alarm_sound_stop : Bool
          LibAndroidSys.alarm_sound_stop != 0
        end

        def self.alarm_sound_playing? : Bool
          LibAndroidSys.alarm_sound_playing != 0
        end

        # Причина последнего отказа alarm_play (исключение MediaPlayer
        # на Java-стороне / мёртвый сервис): malloc'd строка из шима,
        # освобождаем на месте. nil = ошибки нет.
        def self.alarm_last_error : String?
          ptr = LibAndroidSys.alarm_last_error
          return nil if ptr.null?
          begin
            String.new(ptr)
          ensure
            LibAndroidSys.mem_free(ptr.as(Void*))
          end
        end

        # Start a SAF picker for a detached dialog request; the result
        # completes in #pump. `mime` is a single MIME type (see
        # .mime_for); `default_name` pre-fills the save dialog.
        def self.saf_open(kind : Int32, title : String, mime : String,
                          default_name : String?,
                          req : AsyncDialogs::Request) : Nil
          seq = (@@saf_seq += 1)
          @@saf[seq] = req
          name = default_name || ""
          if LibAndroidSys.saf_start(seq, kind, title.to_unsafe,
                                     mime.to_unsafe, name.to_unsafe) == 0
            @@saf.delete(seq)
            AsyncDialogs.complete(req, nil)
          end
        end

        # Common filename extension → MIME type (SAF filters by MIME, not
        # glob); unknown or mixed filters fall back to */*.
        MIME = {"png" => "image/png", "jpg" => "image/jpeg",
                "jpeg" => "image/jpeg", "gif" => "image/gif",
                "bmp" => "image/bmp", "webp" => "image/webp",
                "svg" => "image/svg+xml", "txt" => "text/plain",
                "md" => "text/plain", "json" => "application/json",
                "csv" => "text/csv", "pdf" => "application/pdf",
                "mp3" => "audio/mpeg", "ogg" => "audio/ogg",
                "wav" => "audio/x-wav", "mp4" => "video/mp4",
                "webm" => "video/webm", "zip" => "application/zip"}

        def self.mime_for(filters : Array(String)) : String
          mimes = filters.map do |f|
            MIME[f[2..].downcase]? if f.starts_with?("*.")
          end.compact.uniq
          mimes.size == 1 ? mimes.first : "*/*"
        end

        # Drain result records (SAF picks, confirm answers, orientation
        # changes) queued by the Java UI thread. Called from Sokol#on_frame
        # BEFORE the idle check so a completion always forces a full frame;
        # the callbacks run between frames, like the async-dialog fiber
        # deliveries.
        def self.pump : Nil
          recs = Pointer(LibAndroidSys::SysRec).malloc(16)
          while (n = LibAndroidSys.sys_pop(recs, 16)) > 0
            n.times do |i|
              r = recs[i]
              case r.type
              when 1 # SAF result
                egui_android_log("saf result: seq=#{r.seq} ok=#{r.value} " \
                                 "open=#{@@saf.size}")
                if (req = @@saf.delete(r.seq))
                  AsyncDialogs.complete(req,
                    r.value == 1 ? String.new(r.path.to_unsafe) : nil)
                end
              when 2 # MessageBox confirm
                if (cb = @@confirm_cb)
                  @@confirm_cb = nil
                  AsyncDialogs.note_delivered
                  cb.call(r.value == 1)
                end
              when 3 # Screen orientation (onConfigurationChanged)
                orientation = r.value == 2 ? Orientation::Landscape
                                           : Orientation::Portrait
                unless SystemPorts::Screen.orientation == orientation
                  SystemPorts::Screen.orientation = orientation
                  AsyncDialogs.note_delivered # force a frame to drain it
                  Events.enqueue(Events::RotationChanged.new(orientation))
                end
              when 4 # MobileTray action click (EguiCrTrayService
                     # button). The service is shared: clicks belong
                     # to whichever port currently owns the surface —
                     # BackgroundTasks while it posts job progress,
                     # MobileTray otherwise.
                if SystemPorts::BackgroundTasks.owns_surface?
                  SystemPorts::BackgroundTasks.enqueue_click(r.value)
                else
                  SystemPorts::MobileTray.enqueue_click(r.value)
                end
              when 5 # Alarm fire (EguiCrAlarmService after AlarmManager
                     # delivery, a freshly woken Doze process included)
                id = String.new(r.path.to_unsafe)
                egui_android_log("alarm fire: #{id}")
                SystemPorts::Alarm.fire(id)
              end
            end
          end
        end
      {% end %}
    end
  end
end
