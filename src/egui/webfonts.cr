# src/egui/webfonts.cr — webfont'ы: асинхронная подгрузка шрифта по URL
# (CSS @font-face / Google Fonts) рабочим фибером движкового HTTP-стека.
#
# ⚠️ НЕ БЕЗОПАСНО по построению: движок скачивает шрифт с произвольного
# хоста и отдаёт его ПАРСЕРУ ШРИФТОВ (freetype-cr / C-FFI). Компрометация
# хоста, MITM или просто чужой CSS с подсунутым url() = вредоносный вход
# в парсер. При каждом загрузочном вызове в лог пишется предупреждение.
# Фича экспериментальная: включается ТОЛЬКО явным вызовом из приложения
# (WebFonts.load / load_css / load_google), из разметки не включается.
#
# Контракт как у Http::UrlImage (http.cr): рабочий фибер только ПАРКУЕТ
# байты между кадрами; материализация — внутри кадра на главном потоке
# (WebFonts.pump, вызывается из Context#begin_frame):
#   1. magic-check: TTF/OTF/ttc принимаются; WOFF/WOFF2 — нет (у движка
#      нет распаковщика — лог, слот :failed);
#   2. байты пишутся в кэш: UserDirs.cache/webfonts/<family>-<хэш>.ttf;
#   3. семейство регистрируется DEFERRED (Context#register_deferred_font +
#      #font_register — тот же путь, что у системных шрифтов): стек
#      парсится ЛЕНИВО при первом использовании, не в момент загрузки;
#   4. request_repaint — текст с `font_family: "<family>, …"` на
#      следующем кадре разрешается в новое семейство (до этого — CSS
#      fallback по стеку: следующий name / sans-serif).
#
#   # прямой файл (TTF/OTF):
#   Egui::WebFonts.load(ctx, "Poppins", "https://…/Poppins-Regular.ttf")
#
#   # CSS с @font-face — любой; парсится на семейства:
#   Egui::WebFonts.load_css(ctx, "https://fonts.googleapis.com/css?family=Poppins:400")
#
#   # то же одной строкой (Google Fonts CSS API v1; под не-браузерным UA
#   # — egui-cr/…, его ставит Http.default_fetch — отдаёт прямые TTF):
#   Egui::WebFonts.load_google(ctx, "Poppins")
#
#   Egui::WebFonts.loaded?("Poppins")   # true, когда слот :ready

# SHA1 требует stdlib-openssl (см. #cache_key ниже): под
# -Dwithout_openssl не подключаем — кросс-сборка Android жива.
{% unless flag?(:without_openssl) %}
require "digest/sha1"
{% end %}

module Egui
  module WebFonts
    # Одно скачивание: семейство, которое он зарегистрирует, и URL.
    # Рабочий фибер паркует байты/ошибку между кадрами (как UrlImage);
    # #pump (главный поток, внутри кадра) превращает готовые байты в
    # deferred-семейство.
    class Slot
      getter family : String
      getter url : String
      getter cache_dir : String?
      property state : Symbol = :loading # :loading → :fetched → :ready | :failed
      property bytes : Bytes? = nil
      property error : String? = nil
      property cache_path : String? = nil

      def initialize(@family, @url, @cache_dir = nil)
      end

      def loading? : Bool
        state == :loading || state == :fetched
      end
    end

    # Одна скачанная CSS-таблица: разбирается в кадре на новые load'ы.
    private class CssFetch
      getter url : String
      getter cache_dir : String?
      property bytes : Bytes? = nil
      property error : String? = nil
      property parsed = false

      def initialize(@url, @cache_dir = nil)
      end
    end

    # Скачивается ли что-то прямо сейчас (фибер в полёте).
    def self.pending? : Bool
      @@slots.values.any?(&.loading?) ||
        @@css.values.any? { |c| !c.parsed && c.bytes.nil? && c.error.nil? }
    end

    @@slots = {} of String => Slot    # по URL — дедуп повторных load
    @@by_family = {} of String => Slot
    @@css = {} of String => CssFetch  # по URL CSS-таблиц

    def self.loaded?(family : String) : Bool
      if (slot = @@by_family[family]?)
        slot.state == :ready
      else
        false
      end
    end

    # :loading / :fetched / :ready / :failed — nil, семейство не просили.
    def self.state(family : String) : Symbol?
      @@by_family[family]?.try(&.state)
    end

    UNSAFE_NOTE = "webfonts: НЕ БЕЗОПАСНО — движок скачает шрифт по сети и " \
                  "отдаст его парсеру шрифтов; доверяйте только известным " \
                  "хостам и не включайте для чужого CSS"

    # Скачать шрифт `family` с прямого URL (TTF/OTF/ttc) в фоне. Уже
    # установленное семейство (системный скан, прошлый load) не качается.
    def self.load(ctx : Context, family : String, url : String,
                  cache_dir : String? = nil) : Nil
      family = family.strip
      return if family.empty?
      if ctx.font_families.has_key?(family) ||
         ctx.deferred_font_paths.has_key?(family) ||
         @@by_family.has_key?(family)
        Log.warn "webfonts: семейство #{family} уже установлено — пропуск"
        return
      end
      Log.warn "#{UNSAFE_NOTE} (#{family} ← #{url})"
      slot = Slot.new(family, url, cache_dir)
      @@slots[url] = slot
      @@by_family[family] = slot
      Http.get(url) do |result|
        if result.success? && !result.body.empty?
          slot.bytes = result.body
          slot.state = :fetched
        else
          slot.state = :failed
          slot.error = result.error || "HTTP #{result.status}"
          Log.warn "webfonts: #{family}: не скачался (#{slot.error})"
        end
      end
    end

    # Скачать CSS с @font-face и загрузить каждое семейство из него.
    # Из нескольких весов одного семейства берётся 400 (или первый).
    def self.load_css(ctx : Context, css_url : String,
                      cache_dir : String? = nil) : Nil
      return if @@css.has_key?(css_url)
      Log.warn "#{UNSAFE_NOTE} (CSS #{css_url})"
      fetch = CssFetch.new(css_url, cache_dir)
      @@css[css_url] = fetch
      Http.get(css_url) do |result|
        if result.success? && !result.body.empty?
          fetch.bytes = result.body
        else
          fetch.error = result.error || "HTTP #{result.status}"
          Log.warn "webfonts: css не скачался (#{css_url}: #{fetch.error})"
        end
      end
    end

    # Google Fonts CSS API v1: `family` может нести веса
    # ("Poppins" / "Poppins:400,700"). Под не-браузерным UA API отдаёт
    # прямые TTF-ссылки (см. модульный комментарий).
    def self.load_google(ctx : Context, family : String,
                         cache_dir : String? = nil) : Nil
      spec = family.strip.gsub(' ', '+')
      return if spec.empty?
      load_css(ctx, "https://fonts.googleapis.com/css?family=#{spec}",
        cache_dir)
    end

    # Материализация внутри кадра (Context#begin_frame): готовые байты →
    # кэш-файл → deferred-семейство; готовые CSS → разбор на новые load'ы.
    # Дешёвый выход, пока ничего не скачивалось (пустые реестры).
    def self.pump(ctx : Context) : Nil
      @@slots.each_value do |slot|
        next unless slot.state == :fetched
        materialize(ctx, slot)
      end
      @@css.each_value do |fetch|
        next if fetch.parsed
        if (error = fetch.error)
          fetch.parsed = true
          next
        end
        next unless (body = fetch.bytes)
        fetch.parsed = true
        parse_css_faces(String.new(body)).each do |face|
          load(ctx, face[:family], face[:url], fetch.cache_dir)
          Log.warn "webfonts: из CSS — #{face[:family]} (weight " \
                   "#{face[:weight] || "n/a"}) ← #{face[:url]}"
        end
      end
    end

    # ── материализация (главный поток) ──────────────────────────────

    private def self.materialize(ctx : Context, slot : Slot) : Nil
      bytes = slot.bytes
      case sniff(bytes)
      when nil
        slot.state = :failed
        slot.error = "не TTF/OTF/ttc (плохой magic или пустой ответ)"
        Log.warn "webfonts: #{slot.family}: #{slot.error}"
        return
      when :woff
        slot.state = :failed
        slot.error = "WOFF/WOFF2 не поддерживается (у движка нет распаковщика)"
        Log.warn "webfonts: #{slot.family}: #{slot.error}"
        return
      end
      dir = slot.cache_dir || default_cache_dir
      name = slot.family.downcase.gsub(/[^a-z0-9_-]+/, "_")
      path = File.join(dir, "#{name}-#{cache_key(slot.url)}.ttf")
      Dir.mkdir_p(dir)
      File.write(path, bytes.not_nil!)
      # deferred-семейство: и мера (fonts_for), и рисовалка (font_register →
      # бэкенд) резолвят имя лениво — тем же путём, что системные шрифты
      ctx.register_deferred_font(slot.family, [path])
      ctx.font_register.try &.call(slot.family, [path])
      slot.state = :ready
      slot.cache_path = path
      # Кэши раскладок/реплееев несут метрики FALLBACK-стека (до
      # материализации семейство резолвилось в primary) — сбрасываем
      ctx.fonts_changed!
      Log.green "webfonts: #{slot.family} готов (#{bytes.not_nil!.size} B → " \
                "#{path}); парсируется при первом использовании"
    end

    # Первые 4 байта файла: sfnt/OTTO/ttc — да; wOFF/wOF2 — отдельно
    # (чтобы отличить «не умеем» от «мусор»); nil — не шрифт.
    private def self.sniff(bytes : Bytes?) : Symbol?
      return nil unless bytes && bytes.size >= 4
      case String.new(bytes[0, 4])
      when "\x00\x01\x00\x00", "OTTO", "ttcf", "true", "typ1" then :sfnt
      when "wOFF", "wOF2"                                      then :woff
      else nil
      end
    end

    # @font-face-блоки CSS → {family, weight, url}; порядок сохранён.
    # Из нескольких весов одного семейства остаётся 400 (или первый).
    private def self.parse_css_faces(css : String) : Array({family: String, weight: Int32?, url: String})
      faces = [] of {family: String, weight: Int32?, url: String}
      css.scan(/@font-face\s*\{([^}]*)\}/) do |m|
        body = m[1]
        fam = body[/font-family\s*:\s*['"]?([^;'"]+)['"]?\s*;/, 1]?
          .try(&.strip)
        weight = body[/font-weight\s*:\s*(\d+)/, 1]?.try(&.to_i?)
        url = body[/src\s*:\s*url\(([^)]+)\)/, 1]?.try(&.strip)
        next unless fam && !fam.empty? && url && !url.empty?
        faces << {family: fam.not_nil!, weight: weight, url: url.not_nil!}
      end
      # один файл на семейство: вес 400, иначе первый встреченный
      best = {} of String => {family: String, weight: Int32?, url: String}
      faces.each do |f|
        if (cur = best[f[:family]]?).nil? ||
           (f[:weight] == 400 && cur[:weight] != 400)
          best[f[:family]] = f
        end
      end
      best.values
    end

    private def self.default_cache_dir : String
      File.join(SystemPorts::UserDirs.cache, "webfonts")
    end

    # Hex-ключ кэш-имени файла по URL. SHA1 недоступен под
    # -Dwithout_openssl (stdlib 1.21: Digest::SHA1 < OpenSSL::Digest —
    # require тянет openssl и роняет кросс-сборку Android, в APK нет
    # libssl): под флагом ключ считает FNV-1a 64 — коллизии нереальны
    # для десятков URL, а даже коллизия — не порча, лишь перевыпуск
    # чужого кэш-файла. Формат суффикса одинаковый (12 hex).
    private def self.cache_key(url : String) : String
      {% if flag?(:without_openssl) %}
      h = 0xcbf29ce484222325_u64
      url.each_byte { |b| h = (h ^ b) &* 0x100000001b3 }
      h.to_s(16).rjust(16, '0')[0, 12]
      {% else %}
      Digest::SHA1.hexdigest(url)[0, 12]
      {% end %}
    end
  end
end
