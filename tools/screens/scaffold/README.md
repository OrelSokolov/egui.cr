# screens/ — HTML-мокапы экранов

Генератор — машинерия фреймворка egui.cr (`tools/screens/`), запускается
octo из корня проекта. В проекте — только данные и контент:

```
screens/
  screens.rb      конфиг: APP_NAME, ROOT_SCREEN_ID, SCREENS, ICONS, APP_LOGO
  partials/
    home.html.erb                    экран: appbar + appbody (+ bottombar)
    home.<state>.html.erb            состояние ЭКРАНА целиком (optional)
    home/widget_<name>.html.erb      виджет — тупо кусок html (present)
    home/widget_<name>_<state>.html.erb   тот же виджет в другом стейте
  templates/      оформление витрины (init скопировал базу — можно править)
  html/           ВЫХОД (не править): витрина + fragments/ для конвертеров
```

## Команды (из корня проекта)

```bash
octo screens init   # один раз: скеффолд этого каталога
octo screens gen    # partials → screens/html (витрина в браузере + фрагменты)
octo mock gen       # fragments → assets/mock2: exml-каркас (универсальный
                    # конвертер) — нативный скелет для каркаса mock_app
```

## Контракты (проверяются громко при генерации)

- **appbody = только виджеты**: каждый виджет включён ровно один раз;
  что вне виджетов — генерация падает с точным сообщением.
- **state-словарь закрыт**: idle / loading / present / empty / error —
  те же слова, что state-ветки exml (egui.cr STATE_WORDS).
- Экранный стейт: `SCREENS[:states]` ↔ `partials/<id>.<state>.html.erb`
  обязаны совпадать — осиротевших и недописанных нет.

Витрина: `open screens/html/index.html`. Конвертер в exml раскладывает
стейтфул-виджеты в ветки `<state-… in="<id>_<widget>">`, слот состояния
сеется в slots.tsv значением present. На страницах с виджетами —
браузерный инспектор состояний (сайдбар, `inspector.js`): чипы подменяют
html виджета его state-парциалом, состояние пишется в hash адреса.

Проектный DSL-конвертер (словарь дизайн-классов → дизайн-виджеты) —
свой в проекте (пример: quick-sync `screens/to_exml.cr`).
