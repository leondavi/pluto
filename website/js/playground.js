/* Coordination playground: step-by-step replays of Pluto's protocol between four agents. */
(function () {
  'use strict';
  var svg = document.getElementById('pgSvg');
  if (!svg) return;
  var NS = 'http://www.w3.org/2000/svg';
  var reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  var logEl = document.getElementById('pgLog'), capEl = document.getElementById('pgCaption');
  var barEl = document.getElementById('pgBar'), metEl = document.getElementById('pgMetrics');
  var playBtn = document.getElementById('pgPlay');

  var CORE = { x: 320, y: 196 };
  var AG = { w1: { x: 96, y: 84 }, w2: { x: 544, y: 84 }, w3: { x: 544, y: 300 }, w4: { x: 96, y: 300 } };
  var RES_POS = { one: { x: 320, y: 372 }, x: { x: 222, y: 372 }, y: { x: 418, y: 372 } };

  function el(tag, a, p) { var n = document.createElementNS(NS, tag); for (var k in a) n.setAttribute(k, a[k]); if (p) p.appendChild(n); return n; }
  function txt(p, x, y, s, cls) { var t = el('text', { x: x, y: y, class: cls || '' }, p); t.textContent = s; return t; }

  // ---------- static frame ----------
  var defs = el('defs', {}, svg);
  var rg = el('radialGradient', { id: 'coreGrad', cx: '35%', cy: '30%', r: '75%' }, defs);
  el('stop', { offset: '0', 'stop-color': '#6b8cff' }, rg); el('stop', { offset: '0.6', 'stop-color': '#2b3fa0' }, rg); el('stop', { offset: '1', 'stop-color': '#161d55' }, rg);
  var mk = el('marker', { id: 'pgArrow', viewBox: '0 0 10 10', refX: 9, refY: 5, markerWidth: 7, markerHeight: 7, orient: 'auto' }, defs);
  el('path', { d: 'M0,0L10,5L0,10z', fill: 'context-stroke' }, mk);
  var gLinks = el('g', {}, svg), gEdges = el('g', {}, svg), gRes = el('g', {}, svg), gAgents = el('g', {}, svg), gCore = el('g', { class: 'sv-core' }, svg), gPk = el('g', {}, svg);
  Object.keys(AG).forEach(function (k) { el('line', { x1: AG[k].x, y1: AG[k].y, x2: CORE.x, y2: CORE.y, class: 'sv-link' }, gLinks); });
  el('circle', { cx: CORE.x, cy: CORE.y, r: 50 }, gCore);
  txt(gCore, CORE.x, CORE.y - 2, 'Pluto');
  txt(gCore, CORE.x, CORE.y + 15, 'server', 'sub');

  // ---------- state ----------
  var st, sc, idx, timer, playing = !reduce;

  function fresh(cfg) {
    var s = { agents: {}, res: {}, edges: [], metrics: cfg.metrics.map(function (m) { return m.slice(); }) };
    Object.keys(AG).forEach(function (k) { s.agents[k] = { state: 'idle', status: cfg.status && cfg.status[k] || 'idle' }; });
    (cfg.res || []).forEach(function (r) { s.res[r.id] = { label: r.label, pos: RES_POS[r.pos], holder: null, queue: [], token: r.token || 0, sub: r.sub || '' }; });
    return s;
  }

  function render() {
    gAgents.innerHTML = ''; gRes.innerHTML = ''; gEdges.innerHTML = '';
    // holder / waiter lines
    Object.keys(st.res).forEach(function (id) {
      var r = st.res[id];
      if (r.holder) el('line', { x1: AG[r.holder].x, y1: AG[r.holder].y, x2: r.pos.x, y2: r.pos.y - 20, stroke: 'var(--teal)', 'stroke-width': 2, opacity: 0.85 }, gEdges);
      r.queue.forEach(function (w) { el('line', { x1: AG[w].x, y1: AG[w].y, x2: r.pos.x, y2: r.pos.y - 20, class: 'sv-edge' }, gEdges); });
    });
    st.edges.forEach(function (e) {
      var a = AG[e[0]], b = AG[e[1]];
      var mx = (a.x + b.x) / 2 + (e[2] || 0), my = (a.y + b.y) / 2 - 40;
      el('path', { d: 'M' + a.x + ',' + (a.y + 30) + ' Q' + mx + ',' + (my + 90) + ' ' + b.x + ',' + (b.y + 30), class: 'sv-edge' + (e[3] ? ' cycle' : ''), 'marker-end': 'url(#pgArrow)' }, gEdges);
    });
    Object.keys(st.res).forEach(function (id) {
      var r = st.res[id], g = el('g', { class: 'sv-res' + (r.holder ? ' locked' : '') }, gRes);
      el('rect', { x: r.pos.x - 78, y: r.pos.y - 20, width: 156, height: 40, rx: 10 }, g);
      txt(g, r.pos.x, r.pos.y - 2, r.label);
      txt(g, r.pos.x, r.pos.y + 13, r.holder ? 'held by ' + r.holder + ' · token ' + r.token : (r.sub || 'free'), 'sub');
      if (r.queue.length) txt(g, r.pos.x, r.pos.y + 36, 'queue: ' + r.queue.join(' → '), 'sub');
    });
    Object.keys(AG).forEach(function (k) {
      var a = st.agents[k], p = AG[k];
      var g = el('g', { class: 'sv-agent ' + a.state }, gAgents);
      el('circle', { cx: p.x, cy: p.y, r: 28, class: 'body' }, g);
      txt(g, p.x, p.y + 4, k);
      txt(g, p.x, p.y + 46, a.status, 'status');
    });
    metEl.innerHTML = st.metrics.map(function (m) { return '<div><b>' + m[1] + '</b><span>' + m[0] + '</span></div>'; }).join('');
  }

  function packet(from, to, color, via) {
    var a = from === 'core' ? CORE : AG[from] || st.res[from] && st.res[from].pos;
    var b = to === 'core' ? CORE : AG[to] || st.res[to] && st.res[to].pos;
    if (!a || !b) return;
    var c = el('circle', { r: 6, fill: color || '#9a8cff', class: 'sv-packet', style: 'color:' + (color || '#9a8cff') }, gPk);
    var pts = via ? [a, CORE, b] : [a, b];
    var dur = reduce ? 0 : (via ? 900 : 600), t0 = performance.now();
    function step(now) {
      var t = dur ? Math.max(0, Math.min(1, (now - t0) / dur)) : 1;
      var seg = pts.length - 1, f = t * seg, i = Math.min(seg - 1, Math.floor(f)), u = f - i;
      u = u < 0.5 ? 2 * u * u : 1 - Math.pow(-2 * u + 2, 2) / 2;
      c.setAttribute('cx', pts[i].x + (pts[i + 1].x - pts[i].x) * u);
      c.setAttribute('cy', pts[i].y + (pts[i + 1].y - pts[i].y) * u);
      if (t < 1) requestAnimationFrame(step); else setTimeout(function () { c.remove(); }, 120);
    }
    requestAnimationFrame(step);
  }

  var clock = 0;
  function log(lines) {
    lines.forEach(function (l) {
      var d = document.createElement('div');
      d.className = 'ln' + (l[2] ? ' hi' : '');
      d.innerHTML = '<span class="t">' + l[3] + '</span><span class="' + l[0] + '">' + l[1] + '</span>';
      logEl.appendChild(d);
    });
    logEl.scrollTop = logEl.scrollHeight;
  }

  function applyStep(i) {
    var s = sc.steps[i];
    if (s.t !== undefined) clock = s.t;
    s.do && s.do(st);
    render();
    (s.pk || []).forEach(function (p, j) { setTimeout(function () { packet(p[0], p[1], p[2], p[3]); }, reduce ? 0 : j * 140); });
    capEl.innerHTML = s.cap;
    log((s.log || []).map(function (l) { return [l[0], l[1], l[2], 't=' + clock + 's']; }));
    barEl.style.width = ((i + 1) / sc.steps.length * 100) + '%';
  }

  function next() {
    if (idx >= sc.steps.length - 1) { stop(); setIcon(); return; }
    idx++; applyStep(idx);
  }
  function schedule() { clearTimeout(timer); if (!playing) return; timer = setTimeout(function () { next(); if (idx < sc.steps.length - 1) schedule(); else { playing = false; setIcon(); } }, sc.steps[idx].wait || 2300); }
  function stop() { playing = false; clearTimeout(timer); }
  function setIcon() {
    playBtn.innerHTML = '<svg class="icon"><use href="#i-' + (playing ? 'pause' : 'play') + '"/></svg>';
    playBtn.setAttribute('aria-label', playing ? 'Pause' : 'Play');
  }
  function load(name) {
    clearTimeout(timer);
    sc = SCENARIOS[name]; st = fresh(sc); idx = 0; clock = 0;
    logEl.innerHTML = ''; gPk.innerHTML = '';
    applyStep(0);
    playing = !reduce; setIcon(); schedule();
  }

  playBtn.addEventListener('click', function () {
    if (idx >= sc.steps.length - 1) { load(current); return; }
    playing = !playing; setIcon(); if (playing) { next(); schedule(); } else clearTimeout(timer);
  });
  document.getElementById('pgStep').addEventListener('click', function () { stop(); setIcon(); next(); });
  document.getElementById('pgRestart').addEventListener('click', function () { load(current); });
  var current = 'contention';
  document.getElementById('pgTabs').addEventListener('click', function (e) {
    var b = e.target.closest('button[data-sc]'); if (!b) return;
    this.querySelectorAll('button').forEach(function (x) { x.setAttribute('aria-selected', x === b ? 'true' : 'false'); });
    current = b.getAttribute('data-sc'); load(current);
  });

  // ---------- scenarios ----------
  var P = '#9a8cff', T = '#3dd9c1', A = '#f5b543', B = '#f06a6a';
  function setM(s, i, v) { s.metrics[i][1] = v; }
  var SCENARIOS = {
    contention: {
      res: [{ id: 'L', label: 'file:ledger.json', pos: 'one', sub: 'free' }],
      metrics: [['entries written', '0 / 4'], ['lost updates', '0'], ['longest queue', '0']],
      steps: [
        { cap: '<b>Four workers</b> each need to append to <code>ledger.json</code> with a read, sleep, write. Without mutual exclusion, appends overwrite each other.', log: [['note', '# scenario S2: lock contention']] },
        { t: 1, cap: 'All four ask for the <b>write lock</b> at the same moment.', pk: [['w1', 'core', P], ['w2', 'core', P], ['w3', 'core', P], ['w4', 'core', P]],
          log: [['op', 'w1 → lock_acquire file:ledger.json write ttl=30000'], ['op', 'w2 → lock_acquire file:ledger.json write'], ['op', 'w3 → lock_acquire file:ledger.json write'], ['op', 'w4 → lock_acquire file:ledger.json write']] },
        { cap: 'The server grants <b>w1</b> with fencing token 1 and queues the rest in <b>FIFO</b> order. Nobody spins.', pk: [['core', 'w1', T]],
          do: function (s) { var r = s.res.L; r.holder = 'w1'; r.token = 1; r.queue = ['w2', 'w3', 'w4']; s.agents.w1.state = 'holding'; s.agents.w1.status = 'writing'; ['w2', 'w3', 'w4'].forEach(function (w, i) { s.agents[w].state = 'waiting'; s.agents[w].status = 'queued #' + (i + 1); }); setM(s, 2, '3'); },
          log: [['ok', '← w1 ok lock_ref=L-1 fencing_token=1', 1], ['note', '← w2 wait (position 1)'], ['note', '← w3 wait (position 2)'], ['note', '← w4 wait (position 3)']] },
        { t: 4, cap: '<b>w1</b> appends and releases. The server pushes <code>lock_granted</code> to the next waiter, <b>w2</b>.', pk: [['w1', 'core', P], ['core', 'w2', T]],
          do: function (s) { var r = s.res.L; r.holder = 'w2'; r.token = 2; r.queue = ['w3', 'w4']; s.agents.w1.state = 'idle'; s.agents.w1.status = 'done'; s.agents.w2.state = 'holding'; s.agents.w2.status = 'writing'; s.agents.w3.status = 'queued #1'; s.agents.w4.status = 'queued #2'; setM(s, 0, '1 / 4'); },
          log: [['op', 'w1 append ledger.json (token 1)'], ['op', 'w1 → lock_release L-1'], ['ok', '⇢ w2 event lock_granted fencing_token=2', 1]] },
        { t: 7, cap: '<b>w2</b> appends and releases; <b>w3</b> is granted.', pk: [['w2', 'core', P], ['core', 'w3', T]],
          do: function (s) { var r = s.res.L; r.holder = 'w3'; r.token = 3; r.queue = ['w4']; s.agents.w2.state = 'idle'; s.agents.w2.status = 'done'; s.agents.w3.state = 'holding'; s.agents.w3.status = 'writing'; s.agents.w4.status = 'queued #1'; setM(s, 0, '2 / 4'); },
          log: [['op', 'w2 append ledger.json (token 2)'], ['op', 'w2 → lock_release'], ['ok', '⇢ w3 event lock_granted fencing_token=3', 1]] },
        { t: 10, cap: '<b>w3</b> releases; <b>w4</b> is granted.', pk: [['w3', 'core', P], ['core', 'w4', T]],
          do: function (s) { var r = s.res.L; r.holder = 'w4'; r.token = 4; r.queue = []; s.agents.w3.state = 'idle'; s.agents.w3.status = 'done'; s.agents.w4.state = 'holding'; s.agents.w4.status = 'writing'; setM(s, 0, '3 / 4'); },
          log: [['op', 'w3 append ledger.json (token 3)'], ['op', 'w3 → lock_release'], ['ok', '⇢ w4 event lock_granted fencing_token=4', 1]] },
        { t: 13, cap: 'Every append landed, in arrival order. In Study 1 both conditions scored 20/20; the difference was <b>where</b> the lock lives and what waiting costs.', pk: [['w4', 'core', P]],
          do: function (s) { var r = s.res.L; r.holder = null; s.agents.w4.state = 'idle'; s.agents.w4.status = 'done'; setM(s, 0, '4 / 4'); },
          log: [['op', 'w4 append ledger.json (token 4)'], ['op', 'w4 → lock_release'], ['ok', '# 4/4 entries, 0 lost', 1]] }
      ]
    },
    fencing: {
      res: [{ id: 'R', label: 'lease:report', pos: 'one', sub: 'highest token accepted: 40', token: 40 }],
      metrics: [['writes accepted', '0'], ['stale writes rejected', '0'], ['highest token', '40']],
      steps: [
        { cap: 'A lease protects a shared record. The store accepts a write only if its <b>fencing token</b> is at least the highest it has seen.', log: [['note', '# scenario S3: stale lease holder']] },
        { t: 0, cap: '<b>w1</b> takes a 4-second lease and receives token <b>41</b>.', pk: [['w1', 'core', P], ['core', 'w1', T]],
          do: function (s) { s.res.R.holder = 'w1'; s.res.R.token = 41; s.agents.w1.state = 'holding'; s.agents.w1.status = 'lease 4 s'; },
          log: [['op', 'w1 → lock_acquire lease:report write ttl=4000'], ['ok', '← w1 ok fencing_token=41', 1]] },
        { t: 1, cap: 'Then <b>w1 stalls</b> for a minute: a long tool call, a slow model turn, a paused laptop.',
          do: function (s) { s.agents.w1.state = 'waiting'; s.agents.w1.status = 'stalled…'; },
          log: [['note', 'w1 stall 60 s (still believes it holds the lease)']] },
        { t: 4, cap: 'The lease <b>expires</b>. The server frees the resource without waiting for w1.', pk: [['core', 'w1', A]],
          do: function (s) { s.res.R.holder = null; s.res.R.sub = 'lease expired'; },
          log: [['note', '⇢ w1 event lock_expired lease:report', 1]] },
        { t: 5, cap: '<b>w2</b> takes the lease with token <b>42</b> and writes. The store now remembers 42.', pk: [['w2', 'core', P], ['core', 'w2', T], ['w2', 'R', T]],
          do: function (s) { s.res.R.holder = 'w2'; s.res.R.token = 42; s.agents.w2.state = 'holding'; s.agents.w2.status = 'wrote v=B'; setM(s, 0, '1'); setM(s, 2, '42'); },
          log: [['op', 'w2 → lock_acquire lease:report write'], ['ok', '← w2 ok fencing_token=42'], ['ok', 'w2 put report v=B --token 42 → accepted', 1]] },
        { t: 61, cap: '<b>w1</b> wakes and writes with its old token 41. The store <b>rejects</b> it: 41 is below 42. The fresh data survives.', pk: [['w1', 'R', B]],
          do: function (s) { s.agents.w1.state = 'stale'; s.agents.w1.status = 'write rejected'; setM(s, 1, '1'); },
          log: [['err', 'w1 put report v=A --token 41 → REJECTED (41 < 42)', 1]] },
        { t: 62, cap: 'Fencing turns a silent corruption into a visible error. In Study 1, Pluto teams solved this scenario in <b>134 s</b> against 236 s for teams that had to design a protocol first.',
          do: function (s) { s.res.R.holder = null; s.agents.w2.state = 'idle'; s.agents.w2.status = 'done'; },
          log: [['ok', '# stale write blocked, fresh data kept']] }
      ]
    },
    deadlock: {
      res: [{ id: 'X', label: 'file:api.py', pos: 'x' }, { id: 'Y', label: 'file:db.py', pos: 'y' }],
      metrics: [['wait-for edges', '0'], ['cycles found', '0'], ['victims', '0']],
      steps: [
        { cap: 'Two agents each need <b>both</b> files, but take them in opposite order: the classic recipe for a deadlock.', log: [['note', '# scenario: circular wait']] },
        { t: 0, cap: '<b>w1</b> holds <code>api.py</code>; <b>w4</b> holds <code>db.py</code>.', pk: [['core', 'w1', T], ['core', 'w4', T]],
          do: function (s) { s.res.X.holder = 'w1'; s.res.X.token = 7; s.res.Y.holder = 'w4'; s.res.Y.token = 8; s.agents.w1.state = 'holding'; s.agents.w1.status = 'holds api.py'; s.agents.w4.state = 'holding'; s.agents.w4.status = 'holds db.py'; },
          log: [['ok', '← w1 ok file:api.py fencing_token=7'], ['ok', '← w4 ok file:db.py fencing_token=8']] },
        { t: 2, cap: '<b>w1</b> asks for <code>db.py</code> and waits. The server adds an edge to its <b>wait-for graph</b>: w1 waits for w4.', pk: [['w1', 'core', P]],
          do: function (s) { s.res.Y.queue = ['w1']; s.agents.w1.state = 'waiting'; s.agents.w1.status = 'waits db.py'; s.edges = [['w1', 'w4', -60]]; setM(s, 0, '1'); },
          log: [['op', 'w1 → lock_acquire file:db.py write'], ['note', '← w1 wait · edge w1 → w4']] },
        { t: 3, cap: '<b>w4</b> asks for <code>api.py</code>. The new edge closes a <b>cycle</b>: w4 → w1 → w4. Neither could ever proceed.', pk: [['w4', 'core', P]],
          do: function (s) { s.res.X.queue = ['w4']; s.agents.w4.state = 'waiting'; s.agents.w4.status = 'waits api.py'; s.edges = [['w1', 'w4', -60, 1], ['w4', 'w1', 60, 1]]; setM(s, 0, '2'); setM(s, 1, '1'); },
          log: [['op', 'w4 → lock_acquire file:api.py write'], ['err', 'cycle detected [w4, w1]', 1]] },
        { t: 3, cap: 'The youngest waiter, <b>w4</b>, is the victim: its request fails with <code>deadlock</code>, and the others in the cycle are notified.', pk: [['core', 'w4', B], ['core', 'w1', A]],
          do: function (s) { s.res.X.queue = []; s.agents.w4.state = 'stale'; s.agents.w4.status = 'victim'; s.edges = [['w1', 'w4', -60]]; setM(s, 2, '1'); },
          log: [['err', '← w4 error deadlock', 1], ['note', '⇢ w1 event deadlock_detected victim=w4']] },
        { t: 4, cap: '<b>w4</b> backs off and releases <code>db.py</code>; <b>w1</b> is granted it and finishes. w4 retries afterwards.', pk: [['w4', 'core', P], ['core', 'w1', T]],
          do: function (s) { s.res.Y.holder = 'w1'; s.res.Y.token = 9; s.res.Y.queue = []; s.edges = []; s.agents.w4.state = 'idle'; s.agents.w4.status = 'will retry'; s.agents.w1.state = 'holding'; s.agents.w1.status = 'holds both'; setM(s, 0, '0'); },
          log: [['op', 'w4 → lock_release file:db.py'], ['ok', '⇢ w1 event lock_granted file:db.py fencing_token=9', 1]] }
      ]
    },
    relay: {
      res: [],
      metrics: [['hops', '0 / 5'], ['through orchestrator', '0'], ['measured hand-off', '6.0 s']],
      status: { w1: 'has token', w2: 'waiting', w3: 'waiting', w4: 'waiting' },
      steps: [
        { cap: 'A token must visit <b>w1 → w2 → w3 → w4 → w1</b>. Each worker is blocked on its inbox, costing nothing while it waits.', do: function (s) { s.agents.w1.state = 'holding'; }, log: [['note', '# scenario S1: ring relay']] },
        { t: 0, cap: '<b>w1</b> hands off with a single <code>pluto_send</code>. The receiver wakes at once.', pk: [['w1', 'w2', P, 1]],
          do: function (s) { s.agents.w1.state = 'idle'; s.agents.w1.status = 'sent'; s.agents.w2.state = 'holding'; s.agents.w2.status = 'has token'; setM(s, 0, '1 / 5'); },
          log: [['op', 'w1 → send to=w2 {"type":"token","hop":1}'], ['ok', '⇢ w2 message from=w1', 1]] },
        { t: 6, cap: 'No round trip through a parent agent, no cold start for a child: peer to peer through the server.', pk: [['w2', 'w3', P, 1]],
          do: function (s) { s.agents.w2.state = 'idle'; s.agents.w2.status = 'sent'; s.agents.w3.state = 'holding'; s.agents.w3.status = 'has token'; setM(s, 0, '2 / 5'); },
          log: [['op', 'w2 → send to=w3 {"type":"token","hop":2}'], ['ok', '⇢ w3 message from=w2', 1]] },
        { t: 12, pk: [['w3', 'w4', P, 1]], cap: 'Hand-offs in Study 1 took <b>6.0 ± 0.7 s</b> over Pluto and 10.0 ± 2.5 s through an orchestrator.',
          do: function (s) { s.agents.w3.state = 'idle'; s.agents.w3.status = 'sent'; s.agents.w4.state = 'holding'; s.agents.w4.status = 'has token'; setM(s, 0, '3 / 5'); },
          log: [['op', 'w3 → send to=w4 {"type":"token","hop":3}'], ['ok', '⇢ w4 message from=w3', 1]] },
        { t: 18, pk: [['w4', 'w1', P, 1]], cap: 'The lap closes. Run-to-run spread of the task span was <b>4 s</b> against 20 s: peer messaging is also more predictable.',
          do: function (s) { s.agents.w4.state = 'idle'; s.agents.w4.status = 'sent'; s.agents.w1.state = 'holding'; s.agents.w1.status = 'lap done'; setM(s, 0, '4 / 5'); },
          log: [['op', 'w4 → send to=w1 {"type":"token","hop":4}'], ['ok', '⇢ w1 message from=w4', 1]] },
        { t: 19, cap: 'The trade-off: resident agents re-read their context each turn, so the team used <b>1.6×</b> the tokens, at <b>1.26×</b> the cost thanks to caching.',
          do: function (s) { setM(s, 0, '5 / 5'); }, log: [['ok', '# lap complete, 0 hops via orchestrator']] }
      ]
    },
    crash: {
      res: [{ id: 'F', label: 'file:report.md', pos: 'one' }],
      metrics: [['heartbeat timeout', '30 s'], ['locks freed', '0'], ['tasks reassigned', '0']],
      status: { w1: 'orchestrator' },
      steps: [
        { cap: '<b>w3</b> holds the lock on <code>report.md</code>; <b>w4</b> waits behind it. <b>w1</b> orchestrates.', pk: [['core', 'w3', T]],
          do: function (s) { s.res.F.holder = 'w3'; s.res.F.token = 12; s.res.F.queue = ['w4']; s.agents.w3.state = 'holding'; s.agents.w3.status = 'task t-7'; s.agents.w4.state = 'waiting'; s.agents.w4.status = 'queued #1'; },
          log: [['note', '# scenario: agent crash'], ['ok', 'w3 holds file:report.md fencing_token=12'], ['note', 'w4 queued on file:report.md']] },
        { t: 3, cap: 'The process running <b>w3</b> dies mid-task. It cannot release anything.',
          do: function (s) { s.agents.w3.state = 'dead'; s.agents.w3.status = 'crashed'; },
          log: [['err', 'w3 process exited (no release sent)', 1]] },
        { t: 33, cap: 'With no message or ping for <b>30 s</b>, the heartbeat sweeper terminates the session. A reconnect grace period follows.', pk: [['core', 'w1', A]],
          do: function (s) { s.agents.w3.status = 'session closed'; },
          log: [['note', 'heartbeat timeout w3 → session terminated', 1], ['note', 'reconnect grace 30 s']] },
        { t: 63, cap: 'Grace expires: the server <b>releases w3\'s lock</b> and grants it to <b>w4</b> with a new token, so any late write from w3 would be fenced off.', pk: [['core', 'w4', T]],
          do: function (s) { s.res.F.holder = 'w4'; s.res.F.token = 13; s.res.F.queue = []; s.agents.w4.state = 'holding'; s.agents.w4.status = 'writing'; setM(s, 1, '1'); },
          log: [['ok', 'release file:report.md (holder w3 gone)'], ['ok', '⇢ w4 event lock_granted fencing_token=13', 1], ['note', '⇢ all event agent_left w3']] },
        { t: 64, cap: '<b>w1</b> sees w3 leave and reassigns its task. The team heals without a human.', pk: [['w1', 'w2', P, 1]],
          do: function (s) { s.agents.w2.state = 'holding'; s.agents.w2.status = 'task t-7'; setM(s, 2, '1'); },
          log: [['op', 'w1 → task_assign t-7 to=w2'], ['ok', '⇢ w2 message task_assign t-7', 1]] }
      ]
    }
  };

  // Start when the view first becomes visible.
  var started = false;
  function maybeStart() { if (!started && svg.getBoundingClientRect().width > 0) { started = true; load(current); } }
  document.addEventListener('pluto:view', function (e) { if (e.detail === 'multi-agent') { if (!started) maybeStart(); else load(current); } });
  maybeStart();
})();
