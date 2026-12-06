/* Pluto site controller: routing, theme, reader, charts. */
(function () {
  'use strict';
  var C = window.PlutoCharts;
  var PAPERS = window.PLUTO_PAPERS || [];
  var root = document.documentElement;
  var reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  function $(s, r) { return (r || document).querySelector(s); }
  function $$(s, r) { return Array.prototype.slice.call((r || document).querySelectorAll(s)); }
  function icon(id, cls) { return '<svg class="icon ' + (cls || '') + '"><use href="#' + id + '"/></svg>'; }
  function fmtDate(iso) {
    var d = new Date(iso + 'T12:00:00Z');
    return d.toLocaleDateString('en-GB', { day: 'numeric', month: 'long', year: 'numeric' });
  }
  function emit(name, detail) { document.dispatchEvent(new CustomEvent(name, { detail: detail })); }

  // ---------- Theme ----------
  $('#themeToggle').addEventListener('click', function () {
    var cur = root.getAttribute('data-theme') || (window.matchMedia('(prefers-color-scheme: light)').matches ? 'light' : 'dark');
    var next = cur === 'light' ? 'dark' : 'light';
    root.setAttribute('data-theme', next);
    try { localStorage.setItem('pluto-theme', next); } catch (e) {}
    emit('pluto:theme');
    renderCharts();
  });

  // ---------- Mobile menu ----------
  var nav = $('#nav'), menuBtn = $('#menuBtn');
  menuBtn.addEventListener('click', function () {
    var open = nav.classList.toggle('open');
    menuBtn.setAttribute('aria-expanded', open ? 'true' : 'false');
  });

  // ---------- Nav pill ----------
  function movePill() {
    var a = $('.nav a[aria-current="page"]'), pill = $('.nav-pill');
    if (!a || !pill) { if (pill) pill.style.width = '0'; return; }
    pill.style.left = a.offsetLeft + 'px';
    pill.style.width = a.offsetWidth + 'px';
  }

  // ---------- Router ----------
  var VIEWS = ['home', 'multi-agent', 'smarttasks', 'research', 'papers', 'start'];
  function route() {
    var h = location.hash.replace(/^#\/?/, '');
    var parts = h.split('/');
    var view = parts[0] || 'home';
    var paper = null;
    if (view === 'papers' && parts[1]) {
      paper = PAPERS.filter(function (p) { return p.slug === parts[1]; })[0];
      if (paper) view = 'reader';
    }
    if (VIEWS.indexOf(view) < 0 && view !== 'reader') view = 'home';
    $$('.view').forEach(function (v) { v.classList.toggle('active', v.id === 'view-' + view); });
    var navKey = view === 'reader' ? 'papers' : view;
    $$('.nav a').forEach(function (a) {
      if (a.getAttribute('data-view') === navKey) a.setAttribute('aria-current', 'page'); else a.removeAttribute('aria-current');
    });
    nav.classList.remove('open'); menuBtn.setAttribute('aria-expanded', 'false');
    movePill();
    $('#readerProgress').hidden = view !== 'reader';
    if (view === 'reader') renderReader(paper);
    var v = $('#view-' + view);
    document.title = view === 'reader' ? paper.short + ' — Pluto' : (v && v.getAttribute('data-title')) || 'Pluto';
    window.scrollTo(0, 0);
    observeReveals();
    emit('pluto:view', view);
    if (view === 'research' || view === 'smarttasks') requestAnimationFrame(renderCharts);
  }
  window.addEventListener('hashchange', route);

  // ---------- Reveal on scroll ----------
  var revealIO = 'IntersectionObserver' in window ? new IntersectionObserver(function (es) {
    es.forEach(function (e) { if (e.isIntersecting) { e.target.classList.add('in'); revealIO.unobserve(e.target); } });
  }, { rootMargin: '0px 0px -8% 0px' }) : null;
  function observeReveals() {
    $$('.view.active .reveal:not(.in)').forEach(function (n) { if (revealIO && !reduce) revealIO.observe(n); else n.classList.add('in'); });
  }

  // ---------- Count-up stats ----------
  var statsDone = false;
  var statsIO = new IntersectionObserver(function (es) {
    if (!es[0].isIntersecting || statsDone) return;
    statsDone = true;
    $$('#stats .num').forEach(function (n) {
      var target = parseFloat(n.getAttribute('data-count')), dec = +n.getAttribute('data-dec') || 0, pre = n.getAttribute('data-prefix') || '';
      var small = n.querySelector('small'), suffix = small ? small.outerHTML : '';
      var t0 = performance.now(), dur = reduce ? 0 : 1300;
      (function step(now) {
        var t = dur ? Math.max(0, Math.min(1, (now - t0) / dur)) : 1, e = 1 - Math.pow(1 - t, 3);
        n.innerHTML = pre + (target * e).toFixed(dec) + suffix;
        if (t < 1) requestAnimationFrame(step);
      })(t0);
    });
  }, { threshold: 0.4 });
  statsIO.observe($('#stats'));

  // ---------- Copy buttons ----------
  document.addEventListener('click', function (e) {
    var b = e.target.closest('.copy');
    if (!b) return;
    var txt = b.getAttribute('data-copy');
    if (!txt && b.getAttribute('data-copy-from')) txt = document.getElementById(b.getAttribute('data-copy-from')).textContent;
    if (!txt && b.hasAttribute('data-copy-url')) txt = location.href;
    if (!txt) return;
    var done = function () {
      var old = b.innerHTML;
      b.classList.add('done'); b.innerHTML = icon('i-check', 'icon-sm') + 'Copied';
      setTimeout(function () { b.classList.remove('done'); b.innerHTML = old; }, 1600);
    };
    if (navigator.clipboard) navigator.clipboard.writeText(txt).then(done, done); else done();
  });

  // ---------- Alternative tabs (Get started) ----------
  $$('[data-alt]').forEach(function (box) {
    box.addEventListener('click', function (e) {
      var b = e.target.closest('[data-alt-btn]'); if (!b) return;
      var key = b.getAttribute('data-alt-btn');
      $$('[data-alt-btn]', box).forEach(function (x) { x.setAttribute('aria-selected', x === b ? 'true' : 'false'); });
      $$('[data-alt-panel]', box).forEach(function (p) { p.classList.toggle('on', p.getAttribute('data-alt-panel') === key); });
    });
  });

  // ---------- Papers list ----------
  function buildPapersList() {
    var grid = $('#papersGrid'); if (!grid) return;
    grid.innerHTML = PAPERS.map(function (p, i) {
      var meta = '<div class="pc-meta"><span>' + fmtDate(p.date) + '</span><span>' + p.minutes + ' min read</span><span class="read">Read' + icon('i-arrow-r', 'icon-sm') + '</span></div>';
      var take = '<ul class="pc-take">' + p.takeaways.map(function (t) { return '<li>' + icon('i-check') + '<span>' + t + '</span></li>'; }).join('') + '</ul>';
      var kicker = '<div class="pc-kicker"><span class="num">' + String(i + 1).padStart(2, '0') + '</span>' + p.kicker + '</div>';
      if (i === 0) {
        return '<a class="card card-hover paper-card featured reveal" href="#/papers/' + p.slug + '"><div class="pc-body">' + kicker + '<h3>' + p.title + '</h3><p>' + p.dek + '</p>' + take + meta + '</div><div class="pc-art"><img src="assets/papers/pst-fig2_results.png" alt="Per-task score and cost change with PlutoSmartTasks" loading="lazy"></div></a>';
      }
      return '<a class="card card-hover paper-card reveal" href="#/papers/' + p.slug + '">' + kicker + '<h3>' + p.title + '</h3><p>' + p.dek + '</p>' + meta + '</a>';
    }).join('');
  }

  // ---------- Reader ----------
  var tocIO = null, rs = 1;
  try { rs = parseFloat(localStorage.getItem('pluto-reader-size')) || 1; } catch (e) {}
  function slugify(s) { return s.toLowerCase().replace(/<[^>]+>/g, '').replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '').slice(0, 60); }
  function renderReader(p) {
    var i = PAPERS.indexOf(p), prev = PAPERS[i - 1], next = PAPERS[i + 1];
    var r = $('#reader');
    var cite = 'Leon, D. (' + p.date.slice(0, 4) + ', ' + fmtDate(p.date).replace(/ \d{4}$/, '') + '). ' + p.title + '. LinkedIn. ' + p.url;
    r.innerHTML =
      '<div class="reader-top"><a class="back" href="#/papers">' + icon('i-arrow-l', 'icon-sm') + 'All papers</a>' +
      '<div class="reader-tools"><button class="icon-btn" id="rsDown" aria-label="Smaller text">' + icon('i-text', 'icon-sm') + '−</button><button class="icon-btn" id="rsUp" aria-label="Larger text">' + icon('i-text', 'icon-sm') + '+</button>' +
      '<button class="icon-btn copy" data-copy-url aria-label="Copy link to this paper" style="height:38px;color:var(--text-2);background:transparent;border-color:var(--border)">' + icon('i-link', 'icon-sm') + 'Link</button></div></div>' +
      '<div class="reader-layout"><nav class="toc" aria-label="Contents"><h4>Contents</h4><ol id="tocList"></ol></nav><article>' +
      '<header class="article-head"><div class="pc-kicker">' + p.kicker + '</div><h1>' + p.title + '</h1><p class="dek">' + p.dek + '</p>' +
      '<div class="byline"><span class="who"><span class="avatar">DL</span>David Leon</span><span>' + icon('i-cal', 'icon-sm') + fmtDate(p.date) + '</span><span>' + icon('i-clock', 'icon-sm') + p.minutes + ' min read</span>' +
      '<a class="orig small" href="' + p.url + '" target="_blank" rel="noopener">Originally published on LinkedIn ' + icon('i-ext', 'icon-sm') + '</a></div></header>' +
      '<aside class="takeaways"><h4>' + icon('i-target', 'icon-sm') + 'Key takeaways</h4><ul>' + p.takeaways.map(function (t) { return '<li>' + icon('i-check') + '<span>' + t + '</span></li>'; }).join('') + '</ul></aside>' +
      '<div class="prose" id="prose">' + p.html + '</div>' +
      '<footer class="article-end"><div><h4 style="font:600 12px var(--font-mono);letter-spacing:.1em;text-transform:uppercase;color:var(--muted);margin-bottom:10px">Cite this article</h4>' +
      '<div class="cite-box"><button class="copy" data-copy-from="citeText">' + icon('i-copy', 'icon-sm') + 'Copy</button><div id="citeText" style="padding-right:80px">' + cite + '</div></div></div>' +
      (p.post ? '<p class="small muted" style="margin:0">Discussion: <a href="' + p.post + '" target="_blank" rel="noopener">the LinkedIn post for this article</a></p>' : '') +
      '<div class="prevnext">' + (prev ? '<a href="#/papers/' + prev.slug + '"><span>Previous</span>' + prev.short + '</a>' : '<span></span>') +
      (next ? '<a class="next" href="#/papers/' + next.slug + '"><span>Next</span>' + next.short + '</a>' : '<a class="next" href="#/papers"><span>Back to</span>All papers</a>') + '</div></footer>' +
      '</article><div></div></div>';
    r.style.setProperty('--rs', rs);
    var prose = $('#prose'), toc = $('#tocList');
    var heads = $$('h2, h3', prose);
    heads.forEach(function (h) { h.id = slugify(h.textContent); });
    toc.innerHTML = heads.map(function (h) { return '<li><a href="#" data-target="' + h.id + '" class="' + (h.tagName === 'H3' ? 'sub' : '') + '">' + h.textContent + '</a></li>'; }).join('');
    toc.addEventListener('click', function (e) {
      var a = e.target.closest('a[data-target]'); if (!a) return;
      e.preventDefault();
      var t = document.getElementById(a.getAttribute('data-target'));
      if (t) window.scrollTo({ top: t.getBoundingClientRect().top + window.scrollY - 84, behavior: reduce ? 'auto' : 'smooth' });
    });
    if (tocIO) tocIO.disconnect();
    tocIO = new IntersectionObserver(function (es) {
      es.forEach(function (e) {
        if (e.isIntersecting) {
          $$('a', toc).forEach(function (a) { a.classList.toggle('on', a.getAttribute('data-target') === e.target.id); });
        }
      });
    }, { rootMargin: '-80px 0px -70% 0px' });
    heads.forEach(function (h) { tocIO.observe(h); });
    $('#rsUp').addEventListener('click', function () { setRs(rs + 0.08); });
    $('#rsDown').addEventListener('click', function () { setRs(rs - 0.08); });
    $$('figure.fig img', prose).forEach(function (img) {
      img.addEventListener('click', function () { var lb = $('#lightbox'); $('img', lb).src = img.src; $('img', lb).alt = img.alt; lb.classList.add('on'); });
    });
  }
  function setRs(v) {
    rs = Math.max(0.84, Math.min(1.32, v));
    $('#reader').style.setProperty('--rs', rs);
    try { localStorage.setItem('pluto-reader-size', rs); } catch (e) {}
  }
  $('#lightbox').addEventListener('click', function () { this.classList.remove('on'); });
  document.addEventListener('keydown', function (e) { if (e.key === 'Escape') $('#lightbox').classList.remove('on'); });
  window.addEventListener('scroll', function () {
    var bar = $('#readerProgress');
    if (bar.hidden) return;
    var max = document.documentElement.scrollHeight - window.innerHeight;
    $('i', bar).style.width = (max > 0 ? (window.scrollY / max) * 100 : 0) + '%';
  }, { passive: true });

  // ---------- Charts ----------
  var S1 = {
    wall: { unit: 's', fmt: function (v) { return Math.round(v) + ' s'; }, note: 'Harness start until every process exited. Mean ± sd over 5 runs. Lower is better.',
      d: { s1: [104, 27, 79, 3], s2: [91, 23, 237, 93], s3: [236, 41, 134, 35], s4: [105, 31, 89, 41] } },
    span: { fmt: function (v) { return Math.round(v) + ' s'; }, note: 'First to last shared-state operation, from the ledger log. Mean ± sd. Lower is better.',
      d: { s1: [80, 20, 46, 4], s2: [36, 28, 130, 21], s3: [53, 10, 51, 5], s4: [51, 33, 48, 7] } },
    tokens: { fmt: function (v) { return v >= 1000 ? (v / 1000).toFixed(1) + 'M' : Math.round(v) + 'k'; }, note: 'Total tokens across all processes, including cache reads. Mean ± sd.',
      d: { s1: [616, 166, 1010, 38], s2: [397, 113, 2802, 348], s3: [572, 101, 1172, 173], s4: [572, 523, 1493, 254] } },
    cost: { fmt: function (v) { return '$' + v.toFixed(2); }, note: 'API cost per run in US dollars. Mean ± sd. The whole 40-run study cost $17.51.',
      d: { s1: [0.30, 0.06, 0.37, 0.04], s2: [0.28, 0.05, 0.82, 0.09], s3: [0.47, 0.10, 0.43, 0.08], s4: [0.32, 0.23, 0.52, 0.08] } },
    calls: { fmt: function (v) { return v.toFixed(1); }, note: 'Tool calls that move information between agents: Agent/SendMessage vs. pluto_* tools. Mean over 5 runs.',
      d: { s1: [9.0, 0, 36.8, 0], s2: [4.0, 0, 96.8, 0], s3: [4.0, 0, 43.2, 0], s4: [6.4, 0, 63.4, 0] } }
  };
  var S1CATS = [{ key: 's1', label: 'S1 Ring relay', short: 'S1', sub: 'hand-off latency' }, { key: 's2', label: 'S2 Contention', short: 'S2', sub: 'mutual exclusion' }, { key: 's3', label: 'S3 Stale lease', short: 'S3', sub: 'fencing' }, { key: 's4', label: 'S4 Fan-out', short: 'S4', sub: 'load balancing' }];
  var s1Metric = 'wall';
  $('#s1Metric').addEventListener('click', function (e) {
    var b = e.target.closest('button[data-m]'); if (!b) return;
    $$('button', this).forEach(function (x) { x.setAttribute('aria-selected', x === b ? 'true' : 'false'); });
    s1Metric = b.getAttribute('data-m'); drawS1();
  });
  function drawS1() {
    var m = S1[s1Metric], data = {};
    S1CATS.forEach(function (c) { var d = m.d[c.key]; data[c.key] = { sub: { v: d[0], sd: d[1] }, pluto: { v: d[2], sd: d[3] } }; });
    var cb = C.cssVar('--c-base'), cp = C.cssVar('--c-pluto');
    C.groupedBars($('#chS1'), {
      categories: S1CATS, series: [{ key: 'sub', name: 'Native subagents', color: cb }, { key: 'pluto', name: 'Pluto', color: cp }],
      data: data, fmt: m.fmt, fmtAxis: m.fmt
    });
    $('#s1Note').textContent = m.note;
    C.registerTable('chS1', ['Scenario', 'Subagents', 'Pluto'], S1CATS.map(function (c) { var d = m.d[c.key]; return [c.label, m.fmt(d[0]) + (d[1] ? ' ± ' + m.fmt(d[1]) : ''), m.fmt(d[2]) + (d[3] ? ' ± ' + m.fmt(d[3]) : '')]; }));
  }
  var FOREST = [
    { label: 'Riemann zeta zeros', sub: 'heavy · 22,200 s', est: 0.77, lo: 0.68, hi: 0.88, cost: '$2.23 → $1.70', score: '0.58 → 0.59' },
    { label: 'Ising/Potts', sub: 'heavy · 18,300 s', est: 0.77, lo: 0.70, hi: 0.85, cost: '$1.55 → $1.20', score: '0.81 → 0.75' },
    { label: 'Sequencing QC', sub: '14,800 s', est: 1.03, lo: 0.95, hi: 1.12, cost: '$1.07 → $1.10', score: '0.97 → 0.97' },
    { label: 'Graph colouring', sub: 'light · 9,500 s', est: 1.24, lo: 1.15, hi: 1.33, cost: '$0.58 → $0.72', score: '0.94 → 0.97' },
    { label: 'Storm surge', sub: 'light · 8,800 s', est: 1.29, lo: 1.13, hi: 1.43, cost: '$0.39 → $0.49', score: '0.95 → 0.98' }
  ];
  function drawCharts2() {
    var cb = C.cssVar('--c-base'), cp = C.cssVar('--c-pluto');
    if ($('#chForest').offsetParent) {
      C.forest($('#chForest'), { rows: FOREST, min: 0.6, max: 1.5, ticks: [0.6, 0.8, 1.0, 1.2, 1.4], colorGood: cp, colorBad: C.cssVar('--bad'), colorNeutral: C.cssVar('--muted') });
      C.registerTable('chForest', ['Task', 'Cost ratio', '95% interval', 'Cost per run', 'Score'], FOREST.map(function (r) { return [r.label, r.est.toFixed(2), r.lo.toFixed(2) + '–' + r.hi.toFixed(2), r.cost, r.score]; }));
      var stray = { riemann: [7, 0], ising: [5, 0], seq: [2, 2], graph: [2, 1], storm: [2, 0] };
      var cats = [{ key: 'riemann', label: 'Riemann', short: 'Riem.' }, { key: 'ising', label: 'Ising/Potts', short: 'Ising' }, { key: 'seq', label: 'Sequencing', short: 'Seq.' }, { key: 'graph', label: 'Graph col.', short: 'Graph' }, { key: 'storm', label: 'Storm surge', short: 'Storm' }];
      var data = {}; cats.forEach(function (c) { data[c.key] = { without: { v: stray[c.key][0] }, with: { v: stray[c.key][1] } }; });
      C.groupedBars($('#chStray'), { categories: cats, series: [{ key: 'without', name: 'Without PST', color: cb }, { key: 'with', name: 'With PST', color: cp }], data: data, fmt: function (v) { return String(v); }, fmtAxis: function (v) { return v; }, height: 300, max: 8, ticks: 4 });
      C.registerTable('chStray', ['Task', 'Without PST', 'With PST'], cats.map(function (c) { return [c.label, stray[c.key][0] + ' of 8', stray[c.key][1] + ' of 8']; }).concat([['Total', '18 of 40', '3 of 40']]));
    }
    if ($('#chS1').offsetParent) {
      drawS1();
      C.forest($('#chForest2'), { rows: FOREST, min: 0.6, max: 1.5, ticks: [0.6, 0.8, 1.0, 1.2, 1.4], colorGood: cp, colorBad: C.cssVar('--bad'), colorNeutral: C.cssVar('--muted') });
      var mult = [{ label: 'S1 Ring relay', a: 1.6, b: 1.26 }, { label: 'S2 Contention', a: 7.1, b: 2.95 }, { label: 'S3 Stale lease', a: 2.0, b: 0.91 }, { label: 'S4 Fan-out', a: 2.6, b: 1.61 }];
      C.dumbbell($('#chMult'), { rows: mult, max: 8, ticks: [0, 1, 2, 4, 6, 8], colorA: C.cssVar('--muted'), colorB: cp, nameA: 'Tokens', nameB: 'Cost' });
      C.registerTable('chMult', ['Scenario', 'Tokens ×', 'Cost ×'], mult.map(function (r) { return [r.label, r.a.toFixed(1) + '×', r.b.toFixed(2) + '×']; }));
      var solo = [
        { label: 'Haiku team', v: 1081.6, color: cp, badge: '17/17 · #17 pass', badgeOk: true, team: 1 },
        { label: 'Sonnet team', v: 1340.3, color: cp, badge: '17/17 · #17 pass', badgeOk: true, team: 1 },
        { label: 'Opus solo', v: 377.7, color: cb, badge: '17/17 · #17 pass', badgeOk: true },
        { label: 'Haiku solo', v: 364.6, color: cb, badge: '16/17 · #17 fail', badgeOk: false },
        { label: 'Sonnet solo', v: 1380.6, color: cb, badge: '0/17 · #17 fail', badgeOk: false }
      ];
      C.hbars($('#chSolo'), { rows: solo, max: 1500, fmt: function (v) { return v.toFixed(0) + ' s'; }, fmtAxis: function (v) { return v + ' s'; },
        tip: function (r) { return C.row(r.color, r.team ? 'Pluto team' : 'Solo model', r.v.toFixed(1) + ' s') + C.row(null, 'Tests · trade-off test', r.badge); } });
      C.registerTable('chSolo', ['Setup', 'LLM wall time', 'Tests passed', 'Trade-off test #17'], solo.map(function (r) { var b = r.badge.split(' · '); return [r.label, r.v.toFixed(1) + ' s', b[0], b[1].replace('#17 ', '')]; }));
      var tax = [
        { label: 'Injection header (per batch)', short: 'Header', a: 21, b: 9 },
        { label: 'Task label', short: 'Task label', a: 10, b: 6 },
        { label: 'JSON payload, 5 fields', short: 'JSON (5 fields)', a: 28, b: 21 },
        { label: 'Full task-assignment message', short: 'Full message', a: 52, b: 34 },
        { label: 'Markdown table (guide)', short: 'MD table', a: 38, b: 23, approx: true },
        { label: 'Unicode box diagram (guide)', short: 'Box diagram', a: 95, b: 18, approx: true }
      ];
      C.pairedH($('#chTax'), { rows: tax, colorA: cb, colorB: cp, splitAfter: 4 });
      C.registerTable('chTax', ['Item', 'Before', 'After', 'Saved'], tax.map(function (r) { var p = r.approx ? '~' : ''; return [r.label, p + r.a, p + r.b, p + (r.a - r.b) + ' (' + Math.round((1 - r.b / r.a) * 100) + '%)']; }));
    }
  }
  function renderCharts() { try { drawCharts2(); } catch (e) { if (window.console) console.error(e); } }
  var rz;
  window.addEventListener('resize', function () { clearTimeout(rz); rz = setTimeout(function () { renderCharts(); movePill(); }, 150); });
  if (window.matchMedia) window.matchMedia('(prefers-color-scheme: light)').addEventListener('change', function () { emit('pluto:theme'); renderCharts(); });

  buildPapersList();
  route();
  if (document.fonts && document.fonts.ready) document.fonts.ready.then(movePill);
})();
