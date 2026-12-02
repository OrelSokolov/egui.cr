# egui/tz_compat.cr — ленивый ридер bionic packed tzdata + терпимый
# к POSIX-футеру парсинг. Фикстуры — реальные записи из tzdata2020a
# устройства OldXiaomi (Redmi Note 8): Africa/Casablanca — v2-файл с
# v3-футером "<+00>0<+01>,0/0,J365/25" (тот самый, на котором stdlib
# умирал InvalidTZDataError при жадном скане), Europe/Minsk —
# валидная зона (+03, футер "<+03>-3").

require "spec"
require "base64"
require "../src/egui"

CASABLANCA = Base64.decode(<<-B64.gsub(/\s+/, ""))
VFppZjIAAAAAAAAAAAAAAAAAAAAAAAAFAAAABQAAAAAAAABeAAAABQAAAAyWUfmcxv8UgMdYrHDH2e2A0qEy8Ns1pADb7ifw+yVy
QPvC73AIa4SACMZt8AvoDAAMYUfwDck/gA6O8nAP01GAECejcBq3pgAeGG/wSEHmgEi7InBKIxoASo3VcEvcwIBMXeVwTZe4gE40
jPBPnKCgUAi7oFAxmiBQZ6egUXyCoFHYy6BSBZ6gUmxzoFM3eqBTriGgU9xGIFRMVaBVF1ygVXzgIFWrBKBWLDegVvc+oFdTh6BX
gawgWBVUIFjXIKBZIPSgWVhToFn1NiBatwKgWvecIFslwKBczkOgXPxoIF6bsKBe0w+gYHJYIGCgfKBiP8UgYnckIGQWbKBkRJEg
Ze0UIGYbOKBnuoEgZ/HgIGmRKKBpv00ga2fQIGuV9KBtNT0gbWycIG8L5KBvOgkgcNlRoHEQsKByr/kgct4doHSGoKB0tMUgdlQN
oHaLbKB4KrUgeFjZoHn4IiB6L4Ege87JoHwGKKB9pXEgfdOVoH9y3iB/qj0gAgECAQIBAgECAQIBAgECAQIDAgECAQIBAgECAQIB
AgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAf//+OQAAAAADhAB
BAAAAAAACAAADhAABAAAAAAACExNVAArMDEAKzAwAAAAAAAAAAAAAABUWmlmMgAAAAAAAAAAAAAAAAAAAAAAAAUAAAAFAAAAAAAA
AMQAAAAFAAAADP////+WUfmc/////8b/FID/////x1iscP/////H2e2A/////9KhMvD/////2zWkAP/////b7ifw//////slckD/
////+8LvcAAAAAAIa4SAAAAAAAjGbfAAAAAAC+gMAAAAAAAMYUfwAAAAAA3JP4AAAAAADo7ycAAAAAAP01GAAAAAABAno3AAAAAA
GremAAAAAAAeGG/wAAAAAEhB5oAAAAAASLsicAAAAABKIxoAAAAAAEqN1XAAAAAAS9zAgAAAAABMXeVwAAAAAE2XuIAAAAAATjSM
8AAAAABPnKCgAAAAAFAIu6AAAAAAUDGaIAAAAABQZ6egAAAAAFF8gqAAAAAAUdjLoAAAAABSBZ6gAAAAAFJsc6AAAAAAUzd6oAAA
AABTriGgAAAAAFPcRiAAAAAAVExVoAAAAABVF1ygAAAAAFV84CAAAAAAVasEoAAAAABWLDegAAAAAFb3PqAAAAAAV1OHoAAAAABX
gawgAAAAAFgVVCAAAAAAWNcgoAAAAABZIPSgAAAAAFlYU6AAAAAAWfU2IAAAAABatwKgAAAAAFr3nCAAAAAAWyXAoAAAAABczkOg
AAAAAFz8aCAAAAAAXpuwoAAAAABe0w+gAAAAAGByWCAAAAAAYKB8oAAAAABiP8UgAAAAAGJ3JCAAAAAAZBZsoAAAAABkRJEgAAAA
AGXtFCAAAAAAZhs4oAAAAABnuoEgAAAAAGfx4CAAAAAAaZEooAAAAABpv00gAAAAAGtn0CAAAAAAa5X0oAAAAABtNT0gAAAAAG1s
nCAAAAAAbwvkoAAAAABvOgkgAAAAAHDZUaAAAAAAcRCwoAAAAAByr/kgAAAAAHLeHaAAAAAAdIagoAAAAAB0tMUgAAAAAHZUDaAA
AAAAdotsoAAAAAB4KrUgAAAAAHhY2aAAAAAAefgiIAAAAAB6L4EgAAAAAHvOyaAAAAAAfAYooAAAAAB9pXEgAAAAAH3TlaAAAAAA
f3LeIAAAAAB/qj0gAAAAAIFJhaAAAAAAgXeqIAAAAACDIC0gAAAAAINOUaAAAAAAhO2aIAAAAACFJPkgAAAAAIbEQaAAAAAAhvJm
IAAAAACIka6gAAAAAIjJDaAAAAAAimhWIAAAAACKn7UgAAAAAIw+/aAAAAAAjG0iIAAAAACODGqgAAAAAI5DyaAAAAAAj+MSIAAA
AACQETagAAAAAJG5uaAAAAAAkefeIAAAAACThyagAAAAAJO+haAAAAAAlV3OIAAAAACVi/KgAAAAAJcrOyAAAAAAl2KaIAAAAACZ
AeKgAAAAAJk5QaAAAAAAmtiKIAAAAACbBq6gAAAAAJyl9yAAAAAAnN1WIAAAAACefJ6gAAAAAJ6qwyAAAAAAoFNGIAAAAACggWqg
AAAAAKIgsyAAAAAAolgSIAAAAACj91qgAAAAAKQlfyAAAAAApcTHoAAAAACl/CagAAAAAKebbyAAAAAAp9LOIAAAAACpchagAAAA
AKmgOyAAAAAAqz+DoAAAAACrduKgAAAAAK0WKyAAAAAArURPoAAAAACu7NKgAAAAAK8a9yAAAAAAsLo/oAAAAACw8Z6gAAAAALKQ
5yAAAAAAsr8LoAAAAAC0XlQgAAAAALSVsyAAAAAAtjT7oAAAAAC2bFqgAAAAALgLoyAAAAAAuDnHoAAAAAC52RAgAAAAALoQbyAA
AAAAu6+3oAAAAAC73dwgAAAAAL2GXyAAAAAAvbSDoAAAAAC/U8wgAAAAAL+LKyAAAAAAwSpzoAAAAADBWJggAAAAAML34KAAAAAA
wy8/oAAAAADEzoggAAAAAMUF5yAAAAAAxqUvoAAAAADG01QgAAAAAMhynKAAAAAAyKn7oAAAAADKSUQgAAAAAMp3aKAAAAAAzB/r
oAAAAADMThAgAAAAAM3tWKAAAAAAziS3oAAAAADPxAAgAAAAAM/yJKAAAAAA0ZFtIAAAAADRyMwgAAAAANNoFKAAAAAA05Y5IAAA
AADVPrwgAAAAANVs4KAAAAAA1wwpIAAAAADXQ4ggAAAAANji0KAAAAAA2RD1IAAAAADauXggAAAAANrnnKAAAAAA3IblIAAAAADc
vkQgAgECAQIBAgECAQIBAgECAQIDAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIB
AgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgEC
AQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAQIBAgECAf//+OQAAAAADhABBAAAAAAACAAADhAABAAA
AAAACExNVAArMDEAKzAwAAAAAAAAAAAAAAAKPCswMD4wPCswMT4sMC8wLEozNjUvMjUK
B64

MINSK = Base64.decode(<<-B64.gsub(/\s+/, ""))
VFppZjIAAAAAAAAAAAAAAAAAAAAAAAANAAAADQAAAAAAAABGAAAADQAAACaAAAAAqhmqOLWkGWDKXnDQzOdLEM2pF5DOokMQz5I0
ENAKAmAVJ6fQFhjcQBcI21AX+g/AGOoO0BnbQ0AazJPQG7yg8ByskfAdnILwHoxz8B98ZPAgbFXwIVxG8CJMN/AjPCjwJCwZ8CUc
CvAlnnNQJ/UYcCjlF4Ap1QiAKsT5gCu06oAspNuALZTMgC6EvYAvdK6AMGSfgDFdywAycqYAMz2tADRSiAA1HY8ANjJqADb9cQA4
G4aAON1TADn7aIA6vTUAO9tKgDymUYA9uyyAPoYzgD+bDoBAZhWAQYQrAEJF94BDZA0ARCXZgEVD7wBGBbuARyPRAEfu2ABJA7MA
Sc66AErjlQBLrpwATMyxgE2OfgB/////AQIDBgQFBAUDBwMHAwcDBwgJCAkICQgJCAkIAwoLCgsKCwoLCgsKCwoLCgsKCwoLCgsK
CwoLCgsKCwoLCgsKCwoLCgsMDAAAGdgAAAAAGcgABAAAHCAACAAAKjAADAAADhAAEAAAHCABFAAAHCABFAAAOEABGQAAKjAADAAA
OEABGQAAKjABHQAAHCAACAAAKjAAIkxNVABNTVQARUVUAE1TSwBDRVQAQ0VTVABNU0QARUVTVAArMDMAAAAAAAEBAAABAQEBAQAA
AAAAAAAAAAAAAABUWmlmMgAAAAAAAAAAAAAAAAAAAAAAAA0AAAANAAAAAAAAAEYAAAANAAAAJv////9Wtsoo/////6oZqjj/////
taQZYP/////KXnDQ/////8znSxD/////zakXkP/////OokMQ/////8+SNBD/////0AoCYAAAAAAVJ6fQAAAAABYY3EAAAAAAFwjb
UAAAAAAX+g/AAAAAABjqDtAAAAAAGdtDQAAAAAAazJPQAAAAABu8oPAAAAAAHKyR8AAAAAAdnILwAAAAAB6Mc/AAAAAAH3xk8AAA
AAAgbFXwAAAAACFcRvAAAAAAIkw38AAAAAAjPCjwAAAAACQsGfAAAAAAJRwK8AAAAAAlnnNQAAAAACf1GHAAAAAAKOUXgAAAAAAp
1QiAAAAAACrE+YAAAAAAK7TqgAAAAAAspNuAAAAAAC2UzIAAAAAALoS9gAAAAAAvdK6AAAAAADBkn4AAAAAAMV3LAAAAAAAycqYA
AAAAADM9rQAAAAAANFKIAAAAAAA1HY8AAAAAADYyagAAAAAANv1xAAAAAAA4G4aAAAAAADjdUwAAAAAAOftogAAAAAA6vTUAAAAA
ADvbSoAAAAAAPKZRgAAAAAA9uyyAAAAAAD6GM4AAAAAAP5sOgAAAAABAZhWAAAAAAEGEKwAAAAAAQkX3gAAAAABDZA0AAAAAAEQl
2YAAAAAARUPvAAAAAABGBbuAAAAAAEcj0QAAAAAAR+7YAAAAAABJA7MAAAAAAEnOugAAAAAASuOVAAAAAABLrpwAAAAAAEzMsYAA
AAAATY5+AAAAAAB/////AQIDBgQFBAUDBwMHAwcDBwgJCAkICQgJCAkIAwoLCgsKCwoLCgsKCwoLCgsKCwoLCgsKCwoLCgsKCwoL
CgsKCwoLCgsMDAAAGdgAAAAAGcgABAAAHCAACAAAKjAADAAADhAAEAAAHCABFAAAHCABFAAAOEABGQAAKjAADAAAOEABGQAAKjAB
HQAAHCAACAAAKjAAIkxNVABNTVQARUVUAE1TSwBDRVQAQ0VTVABNU0QARUVTVAArMDMAAAAAAAEBAAABAQEBAQAAAAAAAAAAAAAA
AAAKPCswMz4tMwo=
B64

# Собирает мини-файл bionic packed tzdata: заголовок + индекс (name[40]
# + start + len + 4 байта мусора) + блобы. Тот же формат, что
# /apex/com.android.tzdata/etc/tz/tzdata.
def build_packed_tzdata(zones : Array(Tuple(String, Bytes))) : Bytes
  index_size = zones.size * 52
  data_offset = 24 + index_size
  io = IO::Memory.new
  io << "tzdata2020a\0"
  io.write_bytes(24, IO::ByteFormat::BigEndian)
  io.write_bytes(data_offset, IO::ByteFormat::BigEndian)
  io.write_bytes(0_i32, IO::ByteFormat::BigEndian)
  offset = 0
  zones.each do |(name, blob)|
    name_bytes = Slice.new(40) { |i| i < name.bytesize ? name.byte_at(i).to_u8! : 0_u8 }
    io.write(name_bytes)
    io.write_bytes(offset, IO::ByteFormat::BigEndian)
    io.write_bytes(blob.size, IO::ByteFormat::BigEndian)
    io.write_bytes(0_i32, IO::ByteFormat::BigEndian)
    offset += blob.size
  end
  zones.each { |(_, blob)| io.write(blob) }
  io.to_slice
end

describe Egui::TzCompat do
  it "stdlib rejects the v2 file with a v3-only POSIX footer (the pinned bug)" do
    expect_raises(Time::Location::InvalidTZDataError) do
      Time::Location.read_zoneinfo("Africa/Casablanca", IO::Memory.new(CASABLANCA))
    end
  end

  it "lenient read parses Casablanca: +01 year-round (POSIX always-DST)" do
    loc = Egui::TzCompat.read_lenient?("Africa/Casablanca", CASABLANCA)
    loc.should_not be_nil
    # июнь 2026: вне рамадана → +01 (правило «DST всегда» из футера)
    loc.not_nil!.lookup(Time.utc(2026, 6, 1)).offset.should eq(3600)
  end

  it "Minsk parses strictly: +03, no DST" do
    loc = Egui::TzCompat.read_lenient?("Europe/Minsk", MINSK)
    loc.should_not be_nil
    loc.not_nil!.lookup(Time.utc(2026, 1, 15)).offset.should eq(3*3600)
    loc.not_nil!.lookup(Time.utc(2026, 7, 15)).offset.should eq(3*3600)
  end

  it "reads the wanted zone lazily from a packed tzdata file" do
    path = "/tmp/egui_tz_compat_test_tzdata"
    File.write(path, build_packed_tzdata(
      [{"Africa/Casablanca", CASABLANCA}, {"Europe/Minsk", MINSK}]))

    loc = Egui::TzCompat.zone_from?("Europe/Minsk", path)
    loc.should_not be_nil
    loc.not_nil!.lookup(Time.utc(2026, 6, 1)).offset.should eq(3*3600)

    # битая зона в индексе не мешает читать валидную — и наоборот
    loc2 = Egui::TzCompat.zone_from?("Africa/Casablanca", path)
    loc2.not_nil!.lookup(Time.utc(2026, 6, 1)).offset.should eq(3600)

    Egui::TzCompat.zone_from?("Europe/Knowhere", path).should be_nil
  ensure
    File.delete?(("/tmp/egui_tz_compat_test_tzdata"))
  end

  it "garbage input is nil, not a raise" do
    Egui::TzCompat.zone_from?("Europe/Minsk", __FILE__).should be_nil
  end

  it "Location.load/load? survive corrupt zone data (same bug, name entry)" do
    # stdlib читает зону по имени из ENV["TZDIR"] — подсовываем битый
    # TZif (та же Casablanca v2 + v3-футер): без хуков это
    # InvalidTZDataError из load и load?. Десктоп-фолбэк: nil / UTC.
    dir = "/tmp/egui_tz_compat_spec_zoneinfo"
    Dir.mkdir_p(File.join(dir, "Test"))
    File.write(File.join(dir, "Test", "Broken"), CASABLANCA)
    old_tzdir = ENV["TZDIR"]?
    ENV["TZDIR"] = dir
    begin
      Time::Location.load?("Test/Broken").should be_nil
      Time::Location.load("Test/Broken").should eq(Time::Location::UTC)
    ensure
      if old_tzdir
        ENV["TZDIR"] = old_tzdir
      else
        ENV.delete("TZDIR")
      end
      File.delete?(File.join(dir, "Test", "Broken"))
      Dir.delete(File.join(dir, "Test"))
      Dir.delete(dir)
    end
  end

  it "stdlib happy path still works through the hooks" do
    Time::Location.load?("Europe/Berlin").should_not be_nil
    Time::Location.load("Europe/Berlin").name.should eq("Europe/Berlin")
  end

  it "Time.parse %Z with an unknown zone name falls back to UTC, not a raise" do
    t = Time.parse("2026-06-01 15:00 Europe/Knowhere",
      "%Y-%m-%d %H:%M %Z", Time::Location::UTC)
    t.offset.should eq(0)
  end
end
