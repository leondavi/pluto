/* Small SVG chart kit for the Pluto site. No dependencies. */
(function () {
  'use strict';
  var NS = 'http://www.w3.org/2000/svg';
  var tip = null;

  function el(tag, attrs, parent) {
    var n = document.createElementNS(NS, tag);
    for (var k in attrs) if (attrs[k] !== undefined && attrs[k] !== null) n.setAttribute(k, attrs[k]);
    if (parent) parent.appendChild(n);
    return n;
  }
  function text(parent, x, y, str, cls, anchor, extra) {
    var t = el('text', Object.assign({ x: x, y: y, class: cls || 'lab', 'text-anchor': anchor || 'start' }, extra || {}), parent);
    t.textContent = str;
    return t;
  }
  function niceMax(v) {
    if (v <= 0) return 1;
    var p = Math.pow(10, Math.floor(Math.log10(v)));
    var n = v / p;
    var steps = [1, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10], m = 10;
    for (var i = 0; i < steps.length; i++) if (n <= steps[i]) { m = steps[i]; break; }
    return m * p;
  }
  function ticks(max, count) {
    var step = max / count, out = [];
    for (var i = 0; i <= count; i++) out.push(+(i * step).toFixed(6));
    return out;
  }
  // Bar with 4px rounded data end, square at the baseline.
  function barPath(x, y, w, h, r, horizontal) {
    r = Math.min(r, w / 2, h / 2);
    if (h <= 0 || w <= 0) return '';
    if (!horizontal) {
      return 'M' + x + ',' + (y + h) + 'V' + (y + r) + 'Q' + x + ',' + y + ' ' + (x + r) + ',' + y +
        'H' + (x + w - r) + 'Q' + (x + w) + ',' + y + ' ' + (x + w) + ',' + (y + r) + 'V' + (y + h) + 'Z';
    }
    return 'M' + x + ',' + y + 'H' + (x + w - r) + 'Q' + (x + w) + ',' + y + ' ' + (x + w) + ',' + (y + r) +
      'V' + (y + h - r) + 'Q' + (x + w) + ',' + (y + h) + ' ' + (x + w - r) + ',' + (y + h) + 'H' + x + 'Z';
  }

  function showTip(evt, html) {
    tip = tip || document.getElementById('tooltip');
    tip.innerHTML = html;
    tip.classList.add('on');
    moveTip(evt);
  }
  function moveTip(evt) {
    if (!tip) return;
    var pad = 14, w = tip.offsetWidth, h = tip.offsetHeight;
    var x = evt.clientX + pad, y = evt.clientY + pad;
    if (x + w > window.innerWidth - 8) x = evt.clientX - w - pad;
    if (y + h > window.innerHeight - 8) y = evt.clientY - h - pad;
    tip.style.left = x + 'px';
    tip.style.top = y + 'px';
  }
  function hideTip() { if (tip) tip.classList.remove('on'); }
  function bindTip(node, htmlFn, group) {
    node.addEventListener('mouseenter', function (e) { showTip(e, htmlFn()); if (group) group.classList.add('dim'); });
    node.addEventListener('mousemove', moveTip);
    node.addEventListener('mouseleave', function () { hideTip(); if (group) group.classList.remove('dim'); });
    node.addEventListener('focus', function () {
      var r = node.getBoundingClientRect();
      showTip({ clientX: r.right, clientY: r.top }, htmlFn());
    });
    node.addEventListener('blur', hideTip);
    node.setAttribute('tabindex', '0');
  }
  function row(color, label, value) {
    return '<div class="tt-row">' + (color ? '<i style="background:' + color + '"></i>' : '') + label + '<b>' + value + '</b></div>';
  }
  function cssVar(name) { return getComputedStyle(document.documentElement).getPropertyValue(name).trim(); }

  function setupSvg(container, height) {
    container.innerHTML = '';
    var w = Math.max(280, Math.round(container.clientWidth || 600));
    var svg = el('svg', { viewBox: '0 0 ' + w + ' ' + height, width: w, height: height, role: 'img' }, container);
    return { svg: svg, w: w, h: height };
  }

  // ---------- Grouped vertical bars with optional sd whiskers ----------
  function groupedBars(container, cfg) {
    var narrow = container.clientWidth < 520;
    var H = cfg.height || (narrow ? 280 : 320);
    var s = setupSvg(container, H);
    var m = { t: 16, r: 8, b: 44, l: 52 };
    var iw = s.w - m.l - m.r, ih = H - m.t - m.b;
    var maxV = 0;
    cfg.categories.forEach(function (c) {
      cfg.series.forEach(function (sr) {
        var d = cfg.data[c.key][sr.key];
        maxV = Math.max(maxV, d.v + (d.sd || 0));
      });
    });
    var top = cfg.max || niceMax(maxV * 1.05);
    var y = function (v) { return m.t + ih - (v / top) * ih; };
    var g = el('g', {}, s.svg);
    ticks(top, cfg.ticks || 4).forEach(function (t) {
      el('line', { x1: m.l, x2: s.w - m.r, y1: y(t), y2: y(t), class: t === 0 ? 'baseline' : 'gridline' }, g);
      text(g, m.l - 8, y(t) + 4, cfg.fmtAxis ? cfg.fmtAxis(t) : t, 'lab', 'end');
    });
    var bandW = iw / cfg.categories.length;
    var gap = 2, nS = cfg.series.length;
    var barW = Math.min(46, (bandW * 0.62 - gap * (nS - 1)) / nS);
    var groupW = barW * nS + gap * (nS - 1);
    var marks = el('g', {}, s.svg);
    cfg.categories.forEach(function (c, ci) {
      var gx = m.l + ci * bandW + (bandW - groupW) / 2;
      text(s.svg, m.l + ci * bandW + bandW / 2, H - m.b + 20, narrow ? c.short || c.label : c.label, 'lab-strong', 'middle');
      if (c.sub && !narrow) text(s.svg, m.l + ci * bandW + bandW / 2, H - m.b + 36, c.sub, 'lab', 'middle');
      cfg.series.forEach(function (sr, si) {
        var d = cfg.data[c.key][sr.key];
        var x = gx + si * (barW + gap);
        var yv = y(d.v);
        el('path', { d: barPath(x, yv, barW, m.t + ih - yv, 4), fill: sr.color, class: 'mark' }, marks);
        if (d.sd) {
          var xc = x + barW / 2;
          el('line', { x1: xc, x2: xc, y1: y(d.v + d.sd), y2: y(Math.max(0, d.v - d.sd)), class: 'whisker' }, marks);
          el('line', { x1: xc - 5, x2: xc + 5, y1: y(d.v + d.sd), y2: y(d.v + d.sd), class: 'whisker' }, marks);
        }
        if (cfg.labels !== false && !narrow) text(marks, x + barW / 2, (d.sd ? y(d.v + d.sd) : yv) - 6, cfg.fmt(d.v), 'val', 'middle');
      });
      var hit = el('rect', { x: m.l + ci * bandW, y: m.t, width: bandW, height: ih, class: 'hit' }, s.svg);
      bindTip(hit, function () {
        var h = '<div class="tt-title">' + c.label + (c.sub ? ' · ' + c.sub : '') + '</div>';
        cfg.series.forEach(function (sr) {
          var d = cfg.data[c.key][sr.key];
          h += row(sr.color, sr.name, cfg.fmt(d.v) + (d.sd ? ' ± ' + cfg.fmt(d.sd) : ''));
        });
        if (cfg.tipExtra) h += cfg.tipExtra(c);
        return h;
      });
    });
    if (cfg.yLabel) text(s.svg, 0, 10, cfg.yLabel, 'lab');
  }

  // ---------- Forest plot (ratio with interval, reference at 1) ----------
  function forest(container, cfg) {
    var rowH = 50, m = { t: 26, r: 52, b: 34, l: container.clientWidth < 520 ? 120 : 190 };
    var H = m.t + m.b + rowH * cfg.rows.length;
    var s = setupSvg(container, H);
    var iw = s.w - m.l - m.r;
    var lo = cfg.min, hi = cfg.max;
    var x = function (v) { return m.l + ((v - lo) / (hi - lo)) * iw; };
    var bands = el('g', {}, s.svg);
    cfg.ticks.forEach(function (t) {
      el('line', { x1: x(t), x2: x(t), y1: m.t - 6, y2: H - m.b, class: t === 1 ? 'refline' : 'gridline' }, s.svg);
      text(s.svg, x(t), H - m.b + 18, t.toFixed(1), 'lab', 'middle');
    });
    text(s.svg, x(lo) + 2, m.t - 12, 'cheaper with PST', 'lab', 'start');
    text(s.svg, x(hi) - 2, m.t - 12, 'costlier with PST', 'lab', 'end');
    var marks = el('g', {}, s.svg);
    cfg.rows.forEach(function (r, i) {
      var cy = m.t + rowH * i + rowH / 2;
      if (i % 2 === 0) el('rect', { x: 0, y: cy - rowH / 2, width: s.w, height: rowH, class: 'band', opacity: 0.45 }, bands);
      text(s.svg, 4, cy - 2, r.label, 'lab-strong');
      text(s.svg, 4, cy + 14, r.sub, 'lab');
      var color = r.est < 1 ? cfg.colorGood : cfg.colorBad;
      if (r.lo < 1 && r.hi > 1) color = cfg.colorNeutral;
      el('line', { x1: x(r.lo), x2: x(r.hi), y1: cy, y2: cy, stroke: color, 'stroke-width': 2.5, 'stroke-linecap': 'round', class: 'mark' }, marks);
      el('circle', { cx: x(r.est), cy: cy, r: 7, fill: color, stroke: cssVar('--surface'), 'stroke-width': 2, class: 'mark' }, marks);
      text(s.svg, s.w - 4, cy + 4, r.est.toFixed(2), 'val', 'end');
      var hit = el('rect', { x: 0, y: cy - rowH / 2, width: s.w, height: rowH, class: 'hit' }, s.svg);
      bindTip(hit, function () {
        return '<div class="tt-title">' + r.label + '</div>' + row(color, 'Cost ratio', r.est.toFixed(2)) +
          row(null, '95% interval', r.lo.toFixed(2) + ' – ' + r.hi.toFixed(2)) + row(null, 'Cost per run', r.cost) + row(null, 'Score', r.score);
      });
    });
  }

  // ---------- Dumbbell: two measures on one shared scale ----------
  function dumbbell(container, cfg) {
    var rowH = 44, m = { t: 12, r: 24, b: 34, l: container.clientWidth < 520 ? 92 : 140 };
    var H = m.t + m.b + rowH * cfg.rows.length;
    var s = setupSvg(container, H);
    var iw = s.w - m.l - m.r;
    var x = function (v) { return m.l + (v / cfg.max) * iw; };
    cfg.ticks.forEach(function (t) {
      el('line', { x1: x(t), x2: x(t), y1: m.t, y2: H - m.b, class: t === 1 ? 'refline' : 'gridline' }, s.svg);
      text(s.svg, x(t), H - m.b + 18, t + '×', 'lab', 'middle');
    });
    var marks = el('g', {}, s.svg);
    cfg.rows.forEach(function (r, i) {
      var cy = m.t + rowH * i + rowH / 2;
      text(s.svg, 4, cy + 4, r.label, 'lab-strong');
      el('line', { x1: x(Math.min(r.a, r.b)), x2: x(Math.max(r.a, r.b)), y1: cy, y2: cy, stroke: cssVar('--border-strong'), 'stroke-width': 3, 'stroke-linecap': 'round' }, marks);
      el('circle', { cx: x(r.a), cy: cy, r: 7, fill: cfg.colorA, stroke: cssVar('--surface'), 'stroke-width': 2, class: 'mark' }, marks);
      el('circle', { cx: x(r.b), cy: cy, r: 7, fill: cfg.colorB, stroke: cssVar('--surface'), 'stroke-width': 2, class: 'mark' }, marks);
      text(marks, x(r.a) + (r.a > r.b ? 12 : -12), cy - 10, r.a.toFixed(1) + '×', 'val', r.a > r.b ? 'start' : 'end');
      text(marks, x(r.b) + (r.b > r.a ? 12 : -12), cy - 10, r.b.toFixed(2) + '×', 'val', r.b > r.a ? 'start' : 'end');
      var hit = el('rect', { x: 0, y: cy - rowH / 2, width: s.w, height: rowH, class: 'hit' }, s.svg);
      bindTip(hit, function () {
        return '<div class="tt-title">' + r.label + '</div>' + row(cfg.colorA, cfg.nameA, r.a.toFixed(1) + '×') + row(cfg.colorB, cfg.nameB, r.b.toFixed(2) + '×');
      });
    });
  }

  // ---------- Horizontal bars (single measure, colour by group) ----------
  function hbars(container, cfg) {
    var narrow = container.clientWidth < 520;
    var rowH = cfg.rowH || 46, m = { t: 8, r: narrow ? 70 : 170, b: 30, l: narrow ? 96 : 150 };
    var H = m.t + m.b + rowH * cfg.rows.length;
    var s = setupSvg(container, H);
    var iw = s.w - m.l - m.r;
    var top = niceMax(cfg.max || Math.max.apply(null, cfg.rows.map(function (r) { return r.v; })));
    var x = function (v) { return m.l + (v / top) * iw; };
    ticks(top, narrow ? 2 : 4).forEach(function (t) {
      el('line', { x1: x(t), x2: x(t), y1: m.t, y2: H - m.b, class: t === 0 ? 'baseline' : 'gridline' }, s.svg);
      text(s.svg, x(t), H - m.b + 18, cfg.fmtAxis ? cfg.fmtAxis(t) : t, 'lab', 'middle');
    });
    var marks = el('g', {}, s.svg);
    var bh = Math.min(22, rowH - 18);
    cfg.rows.forEach(function (r, i) {
      var cy = m.t + rowH * i + rowH / 2;
      text(s.svg, 4, cy + 4, r.label, r.strong ? 'lab-strong' : 'lab-strong');
      el('path', { d: barPath(x(0), cy - bh / 2, x(r.v) - x(0), bh, 4, true), fill: r.color, class: 'mark' }, marks);
      text(marks, x(r.v) + 8, cy + 4, cfg.fmt(r.v), 'val', 'start');
      if (r.badge && !narrow) {
        var bx = s.w - m.r + 70;
        text(s.svg, bx, cy + 4, r.badge, r.badgeOk ? 'lab-strong' : 'lab', 'start', { fill: r.badgeOk ? cssVar('--good') : cssVar('--bad') });
      }
      var hit = el('rect', { x: 0, y: cy - rowH / 2, width: s.w, height: rowH, class: 'hit' }, s.svg);
      bindTip(hit, function () { return '<div class="tt-title">' + r.label + '</div>' + cfg.tip(r); });
    });
  }

  // ---------- Paired horizontal bars (before/after) ----------
  function pairedH(container, cfg) {
    var narrow = container.clientWidth < 560;
    var rowH = 52, m = { t: 6, r: 52, b: 30, l: narrow ? 120 : 250 };
    var H = m.t + m.b + rowH * cfg.rows.length + (cfg.splitAfter ? 18 : 0);
    var s = setupSvg(container, H);
    var iw = s.w - m.l - m.r;
    var top = niceMax(Math.max.apply(null, cfg.rows.map(function (r) { return r.a; })));
    var x = function (v) { return m.l + (v / top) * iw; };
    ticks(top, 4).forEach(function (t) {
      el('line', { x1: x(t), x2: x(t), y1: m.t, y2: H - m.b, class: t === 0 ? 'baseline' : 'gridline' }, s.svg);
      text(s.svg, x(t), H - m.b + 18, t, 'lab', 'middle');
    });
    var marks = el('g', {}, s.svg);
    var bh = 14;
    cfg.rows.forEach(function (r, i) {
      var off = cfg.splitAfter && i >= cfg.splitAfter ? 18 : 0;
      var cy = m.t + rowH * i + rowH / 2 + off;
      if (cfg.splitAfter && i === cfg.splitAfter) el('line', { x1: 0, x2: s.w, y1: cy - rowH / 2 - 9, y2: cy - rowH / 2 - 9, class: 'gridline', 'stroke-dasharray': '3 4' }, s.svg);
      var lab = narrow ? r.short || r.label : r.label;
      text(s.svg, 4, cy + 4, lab, 'lab-strong');
      el('path', { d: barPath(x(0), cy - bh - 1, x(r.a) - x(0), bh, 4, true), fill: cfg.colorA, class: 'mark' }, marks);
      el('path', { d: barPath(x(0), cy + 1, x(r.b) - x(0), bh, 4, true), fill: cfg.colorB, class: 'mark' }, marks);
      text(marks, x(r.a) + 6, cy - 4, (r.approx ? '~' : '') + r.a, 'val');
      text(marks, x(r.b) + 6, cy + 12, (r.approx ? '~' : '') + r.b, 'val');
      var hit = el('rect', { x: 0, y: cy - rowH / 2, width: s.w, height: rowH, class: 'hit' }, s.svg);
      bindTip(hit, function () {
        var pct = Math.round((1 - r.b / r.a) * 100);
        return '<div class="tt-title">' + r.label + '</div>' + row(cfg.colorA, 'Before', r.a + ' tokens') + row(cfg.colorB, 'After', r.b + ' tokens') + row(null, 'Saved', (r.a - r.b) + ' (' + pct + '%)');
      });
    });
  }

  // ---------- Table view toggle ----------
  var tables = {};
  function registerTable(id, head, rows) { tables[id] = { head: head, rows: rows }; }
  document.addEventListener('click', function (e) {
    var b = e.target.closest('[data-table]');
    if (!b) return;
    var id = b.getAttribute('data-table');
    var card = b.closest('.card');
    var existing = card.querySelector('.data-table');
    if (existing) { existing.parentNode.removeChild(existing); b.textContent = 'Show table'; return; }
    var t = tables[id];
    if (!t) return;
    var wrap = document.createElement('div');
    wrap.style.overflowX = 'auto';
    wrap.className = 'data-table';
    var html = '<table class="data-table"><thead><tr>' + t.head.map(function (h) { return '<th>' + h + '</th>'; }).join('') + '</tr></thead><tbody>' +
      t.rows.map(function (r) { return '<tr>' + r.map(function (c) { return '<td>' + c + '</td>'; }).join('') + '</tr>'; }).join('') + '</tbody></table>';
    wrap.innerHTML = html;
    card.appendChild(wrap);
    b.textContent = 'Hide table';
  });

  window.PlutoCharts = { groupedBars: groupedBars, forest: forest, dumbbell: dumbbell, hbars: hbars, pairedH: pairedH, registerTable: registerTable, cssVar: cssVar, el: el, bindTip: bindTip, row: row };
})();
