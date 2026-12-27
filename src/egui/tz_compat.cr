# TzCompat — умная обёртка над stdlib-парсингом таймзон на Android.
#
# Баг (OldXiaomi / Redmi Note 8, tzdata2020a): stdlib читает локальную
# зону из packed-файла bionic (persist.sys.timezone → /apex/com.android.
# tzdata/etc/tz/tzdata) ЖАДНО — парсит ВСЕ зоны по алфавиту до искомой.
# Africa/Casablanca (idx 14, раньше почти всех) объявлена как TZif v2,
# а её POSIX-футер использует синтаксис v3: "<+00>0<+01>,0/0,J365/25"
# (час 25 — «DST всегда включён», Марокко так кодирует постоянный +01).
# Строгий парсер v2 отвергает футер → InvalidTZDataError → поднялся
# через Time.now → файбер бута умер → вечный splash.
#
# Лечение — обёртка с двумя уровнями:
#   1. Time::Location.load_local переоткрыт: stdlib-путь (ENV["TZ"],
#      /etc/localtime, android tzdata) сохранён через previous_def, но
#      InvalidTZDataError больше не фатален — фолбэк на наш ленивый
#      ридер, в крайнем случае UTC. Таймзона — не повод ронять приложение.
#   2. Egui::TzCompat: читает из packed-файла ТОЛЬКО искомую зону
#      (индекс: name[40]+start+len — без парсинга 593 лишних зон), а
#      если её TZif тоже строгим парсингом отвергнут — трюк с бампом
#      версии: копия blob'а с байтом '2'→'3'. Блоки данных v2 и v3
#      идентичны, версия лишь расширяет допустимые диапазоны POSIX
#      (час до 25), так что это ровно нужная «терпимость» без своего
#      парсера TZif.
#   3. Тот же парсер прикрыт и через точку входа по ИМЕНИ зоны:
#      Location.load/load? на Android идут в stdlib
#      load_from_android_tzdata — тот же жадный парсинг всех зон по
#      алфавиту, та же Casablanca валит запрос ЛЮБОЙ другой зоны.
#      Плюс %Z-парсинг внешних строк (Time.parse … "%Z"): имя зоны из
#      чужих логов/дат не обязано существовать — stdlib роняет весь
#      parse через Location.load → InvalidLocationNameError; выравнено
#      с RFC-2822 веткой stdlib (молчаливый фолбэк на UTC).

require "time/format"

module Egui
  module TzCompat
    NAME_LEN = 40
    ENTRY_SIZE = NAME_LEN + 12

    # Зоны не меняются в рантайме — кэш по имени, чтобы повторные
    # load/load?/%Z-парсинги не перечитывали packed-файл (nil тоже
    # кэшируется: битая зона остаётся битой).
    @@zone_cache = {} of String => Time::Location?

    # Запись *name* из bionic packed tzdata (первый существующий файл
    # из stdlib-списка источников), лениво и терпимо.
    def self.zone?(name : String) : Time::Location?
      if @@zone_cache.has_key?(name)
        @@zone_cache[name]
      else
        @@zone_cache[name] = zone_uncached?(name)
      end
    end

    private def self.zone_uncached?(name : String) : Time::Location?
      {% if flag?(:android) %}
        path = Time::Location.find_android_tzdata_file(
          Crystal::System::Time.android_tzdata_sources)
        return nil unless path
        zone_from?(name, path)
      {% else %}
        # Packed bionic tzdata существует только на Android (а
        # android_tzdata_sources в stdlib — только на unix); на остальных
        # платформах у ленивого ридера нет источника — nil, вызывающие
        # откатываются на UTC. Ветка обязательна: метод вызывается из
        # хуков Location.load/load? и потому проверяется на каждом таргете
        # (win32-сборка падала на android_tzdata_sources).
        nil
      {% end %}
    end

    # Локальная зона устройства: persist.sys.timezone → ленивое чтение
    # искомой записи из bionic packed tzdata. nil — не Android или не
    # нашли (вызывающий откатится на UTC).
    def self.local_zone? : Time::Location?
      name = Crystal::System::Time.egui_system_timezone?
      return nil unless name
      zone?(name)
    end

    def self.zone_from?(name : String, path : String) : Time::Location?
      File.open(path, "rb") do |file|
        header = file.read_string(12)
        return nil unless header.starts_with?("tzdata") && header.ends_with?('\0')
        index_offset = file.read_bytes(Int32, IO::ByteFormat::BigEndian)
        data_offset = file.read_bytes(Int32, IO::ByteFormat::BigEndian)
        file.skip(4) # final_offset
        return nil unless index_offset <= data_offset &&
                          (data_offset - index_offset).divisible_by?(ENTRY_SIZE)

        # Индекс: сразу к искомой зоне, чужие не трогаем.
        file.seek(index_offset)
        start = length = 0
        found = false
        while file.pos < data_offset
          ename = file.read_string(NAME_LEN).rstrip('\0')
          start = file.read_bytes(Int32, IO::ByteFormat::BigEndian)
          length = file.read_bytes(Int32, IO::ByteFormat::BigEndian)
          file.skip(4) # unused
          if ename == name
            found = true
            break
          end
        end
        return nil unless found

        file.seek(start + data_offset)
        blob = Bytes.new(length)
        file.read_fully(blob)
        read_lenient?(name, blob)
      end
    rescue
      nil
    end

    # Строгий stdlib-парсинг зоны; при InvalidTZDataError — повтор с
    # бампом версии v2→v3 (копия blob'а): v3-парсер принимает те же
    # данные с расширенными диапазонами POSIX-футера (час до 25 —
    # tzdata2020a Africa/Casablanca "<+00>0<+01>,0/0,J365/25").
    # Версия дублируется в обоих заголовках (v1 и v2) — бампим все.
    # Оба провала → nil (вызывающий решает, чем заменить).
    def self.read_lenient?(name : String, blob : Bytes) : Time::Location?
      begin
        return Time::Location.read_zoneinfo(name, IO::Memory.new(blob))
      rescue ex : Time::Location::InvalidTZDataError
        STDERR.puts "tz_compat: strict parse of #{name} failed (#{ex.message}) — v3 reparse"
        patched = blob.dup
        bumped = false
        i = 0
        while i < patched.size
          if patched[i]? == 'T'.ord && patched[i + 1]? == 'Z'.ord &&
             patched[i + 2]? == 'i'.ord && patched[i + 3]? == 'f'.ord &&
             (v = patched[i + 4]?) && v == '2'.ord
            patched[i + 4] = '3'.ord.to_u8!
            bumped = true
            i += 5
          else
            i += 1
          end
        end
        if bumped
          begin
            return Time::Location.read_zoneinfo(name, IO::Memory.new(patched))
          rescue ex2 : Time::Location::InvalidTZDataError
            STDERR.puts "tz_compat: lenient parse of #{name} failed too — nil"
          end
        end
        nil
      end
    end
  end
end

{% if flag?(:android) %}
# Доступ к приватному stdlib getprop(persist.sys.timezone): рипен того
# же модуля легально зовёт приватный метод.
module Crystal::System::Time
  def self.egui_system_timezone? : String?
    getprop("persist.sys.timezone")
  end
end
{% end %}

# Хук: stdlib-путь сохранён (previous_def), но кривая таймзона больше
# не убивает процесс — фолбэк на ленивый ридер, крайний случай UTC.
# Не-Android тоже защищён: битый /etc/localtime на десктопе раньше
# поднимал InvalidTZDataError из load_localtime так же фатально.
class Time::Location
  def self.load_local : Location
    previous_def
  rescue ex : Time::Location::InvalidTZDataError
    STDERR.puts "tz_compat: stdlib load_local failed (#{ex.message}) — lenient fallback"
    {% if flag?(:android) %}
      Egui::TzCompat.local_zone? || UTC
    {% else %}
      UTC
    {% end %}
  rescue ex : Time::Location::InvalidLocationNameError
    # Десктопный load_localtime выводит имя зоны из symlink /etc/localtime
    # и зовёт Location.load — имя, которого нет в базе, раньше поднималось
    # из load_local так же фатально.
    STDERR.puts "tz_compat: stdlib load_local failed (#{ex.message}) — UTC fallback"
    UTC
  end

  # Тот же баг, но вход через ИМЯ зоны: stdlib load/load? на Android
  # парсят packed-файл жадно (все зоны по алфавиту — loader.cr
  # load_from_android_tzdata), так что кривая Africa/Casablanca валит
  # и запрос валидной зоны. previous_def сохраняет stdlib-семантику
  # (InvalidLocationNameError на мусорные имена — валидация имён
  # остаётся строгой); InvalidTZDataError уходит в ленивый ридер.
  def self.load(name : String) : Location
    previous_def
  rescue ex : Time::Location::InvalidTZDataError
    STDERR.puts "tz_compat: stdlib load(#{name}) failed (#{ex.message}) — lenient fallback"
    Egui::TzCompat.zone?(name) || UTC
  end

  def self.load?(name : String) : Location?
    previous_def
  rescue ex : Time::Location::InvalidTZDataError
    STDERR.puts "tz_compat: stdlib load?(#{name}) failed (#{ex.message}) — lenient fallback"
    Egui::TzCompat.zone?(name)
  end
end

# %Z при ПАРСИНГЕ внешних строк (логи, чужие даты): stdlib резолвит
# имя зоны через Location.load и роняет весь Time.parse
# InvalidLocationNameError'ом на любом неизвестном имени (см.
# time/format/parser.cr time_zone_name). Его же RFC-2822 ветка на
# неизвестные имена молча фолбэчится на UTC — делаем так же; битые
# данные зоны уже перехвачены хуками Location.load выше.
struct Time::Format::Parser
  def time_zone_name(zone = false)
    previous_def
  rescue ex : Time::Location::InvalidLocationNameError
    @location = Time::Location::UTC
  end
end
