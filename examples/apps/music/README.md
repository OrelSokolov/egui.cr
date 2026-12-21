# music — Raven Music live (NATIVE_HTML_DEMO)

Порт поведения Vue-оракула `oracle/oracle_live` (плеер, акцент из
обложки, поиск, коллекция, остров, клавиши) на exml-разметку. Пример
фреймворка egui.cr как настоящий octo-проект: разметка и стили —
`app/pages/`, классы приложения — `src/`.

## Слои

- `app/pages/music.exml` — структура (разметка), hot-reload на правку
- `app/pages/music.ecss` — геометрия (паддинги/скругления панелей);
  цвета классов пишет `apply_look` по текущему луку — как `<Theme>`-файлы
  Raven
- `src/music_components/music_app.cr` — `MusicExmlApp`: стор + sync
  (аналог computed у Vue), действия разметки зовут методы плеера
- `src/music_components/music_player.cr` — живое состояние (порт
  `app.js` оракула)
- `src/music_components/music_library.cr` — данные (тот же LCG, что в
  `library.c`)
- `src/music_components/music_tags.cr` — кастомные теги разметки
  (panel/hbar/chip/navitem/cover/…)

## Запуск

    cd examples/apps/music && ../../../bin/octo build desktop
    ./bin/music                       # дев-сборка, hot-reload разметки

`MUSIC_TTFB=1` — печатать время старта (парсинг exml/ecss, конец
первого update, момент после показа первого кадра) и выйти
(`MUSIC_TTFB_EXIT=1`). `MUSIC_PAGE=album|playlist|search|genres|library|settings`
(+`,paused`,`,still`) — стартовая страница; `MUSIC_LOOK=<имя>` — лук.
`MUSIC_EXML=…` — дев-оверрайд пути разметки.

Headless-числа — `bench/music_bench.cr` фреймворка; A/B-твины
(кодоген и ручная верстка) — плоские примеры `examples/music_gen.cr` и
`examples/music_widgets_manual.cr`.

## Иконка

Без `assets: appicon:` в shard.yml — иконка-буква «R» градиентом
(`src/octo/gradients.cr` фреймворка); добавить ключ, чтобы запечь свою.
