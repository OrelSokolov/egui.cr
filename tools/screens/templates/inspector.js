// inspector.js — инспектор состояний виджетов HTML-мокапов (витрина).
// Сайдбар страницы (.inspector, templates/page.html.erb) перечисляет
// виджеты и их состояния; клик по чипу подменяет html виджета его
// state-парциалом — как слот <id>_<widget>_state в нативном каркасе
// (egui.cr, панель States / F11). Выбранное пишется в location.hash
// (#wg=name:state,…): ссылку на мокап в конкретном состоянии можно
// расшарить. Панель сворачивается кликом по заголовку.

(function () {
  'use strict';

  var chips = Array.prototype.slice.call(document.querySelectorAll('.insp-chip'));
  if (!chips.length) return;

  // переключить виджет name в состояние state ('' = present):
  // .wg-cur — включённый при генерации вариант, .wg-alt — остальные.
  function set(name, state) {
    Array.prototype.forEach.call(
      document.querySelectorAll('.wg[data-wg="' + name + '"]'),
      function (wg) {
        var cur = wg.querySelector('.wg-cur');
        var curIsTarget = !!cur && (cur.getAttribute('data-wg-state') || '') === state;
        wg.classList.toggle('cur-off', !curIsTarget);
        Array.prototype.forEach.call(wg.querySelectorAll('.wg-alt'), function (alt) {
          alt.classList.toggle('on',
            !curIsTarget && (alt.getAttribute('data-wg-state') || '') === state);
        });
      });
    chips.forEach(function (c) {
      if (c.getAttribute('data-wg') === name)
        c.classList.toggle('on', (c.getAttribute('data-wg-state') || '') === (state || ''));
    });
    saveHash();
  }

  // состояние мокапа — в адрес: только непрезентные, rest = сброс
  function saveHash() {
    var parts = [];
    chips.forEach(function (c) {
      if (c.classList.contains('on') && c.getAttribute('data-wg-state'))
        parts.push(c.getAttribute('data-wg') + ':' + c.getAttribute('data-wg-state'));
    });
    history.replaceState(null, '',
      parts.length ? '#wg=' + parts.join(',') : (location.pathname + location.search));
  }

  chips.forEach(function (c) {
    c.addEventListener('click', function () {
      set(c.getAttribute('data-wg'), c.getAttribute('data-wg-state') || '');
    });
  });

  // восстановление из ссылки: #wg=tree:loading,devsum_mb:empty
  var m = (location.hash || '').match(/[#&]wg=([^&]+)/);
  if (m) {
    decodeURIComponent(m[1]).split(',').forEach(function (pair) {
      var i = pair.indexOf(':');
      if (i > 0) set(pair.slice(0, i), pair.slice(i + 1));
    });
  }

  // сворачивание панели кликом по заголовку (аналог F11 каркаса)
  var head = document.querySelector('.insp-head');
  if (head) head.addEventListener('click', function () {
    var panel = head.closest('.inspector');
    if (panel) panel.classList.toggle('collapsed');
  });
})();
