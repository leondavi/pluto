/* Hero animation: agents orbit the Pluto server, exchange messages and take locks. */
(function () {
  'use strict';
  var canvas = document.getElementById('heroCanvas');
  if (!canvas) return;
  var ctx = canvas.getContext('2d');
  var reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  var W = 0, H = 0, DPR = 1, cx = 0, cy = 0, R = 0;
  var mouse = { x: 0, y: 0, tx: 0, ty: 0 };
  var colors = {};

  function readColors() {
    var s = getComputedStyle(document.documentElement);
    var g = function (n) { return s.getPropertyValue(n).trim(); };
    colors = {
      text: g('--text'), text2: g('--text-2'), muted: g('--muted'), border: g('--border-strong'),
      surface: g('--surface-2'), accent: '#9a8cff', teal: '#3dd9c1', warn: '#f5b543',
      light: document.documentElement.getAttribute('data-theme') === 'light' ||
        (!document.documentElement.getAttribute('data-theme') && window.matchMedia('(prefers-color-scheme: light)').matches)
    };
  }

  var agents = [
    { id: 'orchestrator', orbit: 1.0, a: 0.2, sp: 0.045 },
    { id: 'coder-1', orbit: 1.0, a: 2.3, sp: 0.045 },
    { id: 'coder-2', orbit: 1.0, a: 4.3, sp: 0.045 },
    { id: 'reviewer', orbit: 0.78, a: 1.1, sp: -0.06 },
    { id: 'qa', orbit: 0.78, a: 3.3, sp: -0.06 },
    { id: 'runner', orbit: 0.78, a: 5.2, sp: -0.06 }
  ];
  var resources = [
    { id: 'src/main.py', a: 0.6, holder: null, queue: [], until: 0, token: 41 },
    { id: 'ledger.json', a: 2.7, holder: null, queue: [], until: 0, token: 17 },
    { id: 'gpu:0', a: 4.8, holder: null, queue: [], until: 0, token: 8 }
  ];
  var packets = [];
  var t0 = performance.now(), last = t0, nextEvent = 0;

  function resize() {
    var r = canvas.getBoundingClientRect();
    DPR = Math.min(2, window.devicePixelRatio || 1);
    W = r.width; H = r.height;
    canvas.width = Math.round(W * DPR); canvas.height = Math.round(H * DPR);
    ctx.setTransform(DPR, 0, 0, DPR, 0, 0);
    cx = W / 2; cy = H * 0.48; R = Math.min(W * (W < 520 ? 0.39 : 0.44), H * 0.78);
  }

  var TILT = 0.56;
  function pos(orbit, a) {
    var rx = R * orbit, ry = R * orbit * TILT;
    var px = Math.cos(a) * rx, py = Math.sin(a) * ry;
    return { x: cx + px + mouse.x * 10 * orbit, y: cy + py + mouse.y * 6 * orbit, depth: Math.sin(a) };
  }
  function resPos(r) { return pos(0.5, r.a); }

  function ellipse(orbit) {
    ctx.beginPath();
    ctx.ellipse(cx + mouse.x * 10 * orbit, cy + mouse.y * 6 * orbit, R * orbit, R * orbit * TILT, 0, 0, Math.PI * 2);
    ctx.strokeStyle = colors.border; ctx.lineWidth = 1; ctx.setLineDash([2, 6]); ctx.stroke(); ctx.setLineDash([]);
  }

  function drawCore() {
    var r = R * 0.17;
    var glow = ctx.createRadialGradient(cx, cy, r * 0.2, cx, cy, r * 2.6);
    glow.addColorStop(0, 'rgba(124,107,255,0.35)'); glow.addColorStop(1, 'rgba(124,107,255,0)');
    ctx.fillStyle = glow; ctx.beginPath(); ctx.arc(cx, cy, r * 2.6, 0, Math.PI * 2); ctx.fill();
    var g = ctx.createRadialGradient(cx - r * 0.35, cy - r * 0.4, r * 0.1, cx, cy, r);
    g.addColorStop(0, '#5f86ff'); g.addColorStop(0.55, '#2a3f9e'); g.addColorStop(1, '#151d52');
    ctx.fillStyle = g; ctx.beginPath(); ctx.arc(cx, cy, r, 0, Math.PI * 2); ctx.fill();
    ctx.strokeStyle = 'rgba(180,170,255,0.55)'; ctx.lineWidth = 1.2; ctx.stroke();
    // latitude lines
    ctx.save(); ctx.beginPath(); ctx.arc(cx, cy, r, 0, Math.PI * 2); ctx.clip();
    ctx.strokeStyle = 'rgba(255,255,255,0.09)';
    for (var i = -2; i <= 2; i++) { ctx.beginPath(); ctx.ellipse(cx, cy + i * r * 0.35, r, r * 0.12, 0, 0, Math.PI * 2); ctx.stroke(); }
    ctx.restore();
    ctx.fillStyle = '#fff'; ctx.font = '700 ' + Math.max(12, r * 0.3) + 'px "Inter Tight", Inter, sans-serif';
    ctx.textAlign = 'center'; ctx.textBaseline = 'middle'; ctx.fillText('Pluto', cx, cy - r * 0.08);
    ctx.font = '500 ' + Math.max(9, r * 0.15) + 'px "JetBrains Mono", monospace'; ctx.fillStyle = 'rgba(255,255,255,0.7)';
    ctx.fillText('Erlang/OTP', cx, cy + r * 0.25);
  }

  function drawResource(r, now) {
    var p = resPos(r);
    var w = 86, h = 24;
    var held = !!r.holder;
    ctx.fillStyle = colors.light ? 'rgba(255,255,255,0.92)' : 'rgba(15,22,44,0.92)';
    ctx.strokeStyle = held ? colors.teal : colors.border; ctx.lineWidth = held ? 1.6 : 1;
    roundRect(p.x - w / 2, p.y - h / 2, w, h, 7); ctx.fill(); ctx.stroke();
    ctx.fillStyle = colors.text; ctx.font = '600 10.5px "JetBrains Mono", monospace'; ctx.textAlign = 'center'; ctx.textBaseline = 'middle';
    ctx.fillText(r.id, p.x, p.y + 0.5);
    if (held) {
      ctx.fillStyle = colors.teal; ctx.font = '600 9.5px "JetBrains Mono", monospace';
      ctx.fillText('token ' + r.token, p.x, p.y + h / 2 + 10);
    }
    return p;
  }

  function roundRect(x, y, w, h, r) {
    ctx.beginPath(); ctx.moveTo(x + r, y); ctx.arcTo(x + w, y, x + w, y + h, r); ctx.arcTo(x + w, y + h, x, y + h, r);
    ctx.arcTo(x, y + h, x, y, r); ctx.arcTo(x, y, x + w, y, r); ctx.closePath();
  }

  function drawAgent(ag) {
    var p = ag.p;
    var s = 0.82 + (p.depth + 1) * 0.12;
    var r = 15 * s;
    var holding = resources.some(function (x) { return x.holder === ag; });
    var waiting = resources.some(function (x) { return x.queue.indexOf(ag) >= 0; });
    ctx.globalAlpha = 0.55 + (p.depth + 1) * 0.225;
    ctx.fillStyle = colors.light ? '#ffffff' : '#141d38';
    ctx.strokeStyle = holding ? colors.teal : waiting ? colors.warn : colors.accent;
    ctx.lineWidth = 1.6;
    ctx.beginPath(); ctx.arc(p.x, p.y, r, 0, Math.PI * 2); ctx.fill(); ctx.stroke();
    // small glyph: two eyes = an agent
    ctx.fillStyle = ctx.strokeStyle;
    ctx.beginPath(); ctx.arc(p.x - r * 0.3, p.y - r * 0.05, r * 0.12, 0, Math.PI * 2); ctx.arc(p.x + r * 0.3, p.y - r * 0.05, r * 0.12, 0, Math.PI * 2); ctx.fill();
    ctx.fillStyle = colors.text2; ctx.font = '600 ' + (10.5 * s).toFixed(1) + 'px "JetBrains Mono", monospace';
    ctx.textAlign = 'center'; ctx.textBaseline = 'top';
    ctx.fillText(ag.id, p.x, p.y + r + 5);
    ctx.globalAlpha = 1;
  }

  function lerp(a, b, t) { return a + (b - a) * t; }
  function ease(t) { return t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2; }

  function event(now) {
    var roll = Math.random();
    if (roll < 0.55) {
      var a = agents[Math.floor(Math.random() * agents.length)], b;
      do { b = agents[Math.floor(Math.random() * agents.length)]; } while (b === a);
      packets.push({ from: a, to: b, start: now, dur: 1500 });
    } else {
      var res = resources[Math.floor(Math.random() * resources.length)];
      var ag = agents[Math.floor(Math.random() * agents.length)];
      if (res.holder === ag || res.queue.indexOf(ag) >= 0) return;
      if (!res.holder) { res.holder = ag; res.token++; res.until = now + 2600 + Math.random() * 2200; }
      else if (res.queue.length < 2) res.queue.push(ag);
    }
  }

  function updateLocks(now) {
    resources.forEach(function (r) {
      if (r.holder && now > r.until) {
        r.holder = r.queue.shift() || null;
        if (r.holder) { r.token++; r.until = now + 2400 + Math.random() * 2000; }
      }
    });
  }

  function frame(now) {
    var dt = Math.min(64, now - last) / 1000; last = now;
    mouse.x += (mouse.tx - mouse.x) * 0.05; mouse.y += (mouse.ty - mouse.y) * 0.05;
    ctx.clearRect(0, 0, W, H);
    agents.forEach(function (ag) { ag.a += ag.sp * dt * (reduce ? 0 : 1); ag.p = pos(ag.orbit, ag.a); });
    resources.forEach(function (r) { r.a += 0.02 * dt * (reduce ? 0 : 1); });
    if (!reduce && now > nextEvent) { event(now); nextEvent = now + 520 + Math.random() * 600; }
    updateLocks(now);

    ellipse(1.0); ellipse(0.78); ellipse(0.5);
    var back = agents.filter(function (a) { return a.p.depth < 0; });
    var front = agents.filter(function (a) { return a.p.depth >= 0; });

    // lock lines
    resources.forEach(function (r) {
      var rp = resPos(r);
      if (r.holder) {
        ctx.strokeStyle = colors.teal; ctx.lineWidth = 1.6; ctx.globalAlpha = 0.8;
        ctx.beginPath(); ctx.moveTo(r.holder.p.x, r.holder.p.y); ctx.lineTo(rp.x, rp.y); ctx.stroke();
      }
      r.queue.forEach(function (ag) {
        ctx.strokeStyle = colors.warn; ctx.lineWidth = 1.2; ctx.setLineDash([4, 5]); ctx.lineDashOffset = -now / 60; ctx.globalAlpha = 0.85;
        ctx.beginPath(); ctx.moveTo(ag.p.x, ag.p.y); ctx.lineTo(rp.x, rp.y); ctx.stroke(); ctx.setLineDash([]);
      });
      ctx.globalAlpha = 1;
    });

    back.forEach(drawAgent);
    resources.filter(function (r) { return Math.sin(r.a) < 0; }).forEach(function (r) { drawResource(r, now); });
    drawCore();
    resources.filter(function (r) { return Math.sin(r.a) >= 0; }).forEach(function (r) { drawResource(r, now); });
    front.forEach(drawAgent);

    // message packets: sender -> core -> receiver
    packets = packets.filter(function (pk) { return now - pk.start < pk.dur; });
    packets.forEach(function (pk) {
      var t = Math.max(0, (now - pk.start) / pk.dur), x, y;
      if (t < 0.5) { var u = ease(t * 2); x = lerp(pk.from.p.x, cx, u); y = lerp(pk.from.p.y, cy, u); }
      else { var v = ease((t - 0.5) * 2); x = lerp(cx, pk.to.p.x, v); y = lerp(cy, pk.to.p.y, v); }
      var g = ctx.createRadialGradient(x, y, 0, x, y, 12);
      g.addColorStop(0, 'rgba(180,168,255,0.95)'); g.addColorStop(1, 'rgba(154,140,255,0)');
      ctx.fillStyle = g; ctx.beginPath(); ctx.arc(x, y, 12, 0, Math.PI * 2); ctx.fill();
      ctx.fillStyle = '#fff'; ctx.beginPath(); ctx.arc(x, y, 2.6, 0, Math.PI * 2); ctx.fill();
    });

    if (!reduce && visible) requestAnimationFrame(frame); else running = false;
  }
  var running = false;
  function start() { if (running || reduce) return; running = true; last = performance.now(); requestAnimationFrame(frame); }

  var visible = true;
  var io = new IntersectionObserver(function (es) {
    var was = visible; visible = es[0].isIntersecting;
    if (visible && !was) start();
  });
  io.observe(canvas);

  window.addEventListener('mousemove', function (e) {
    mouse.tx = (e.clientX / window.innerWidth - 0.5) * 2;
    mouse.ty = (e.clientY / window.innerHeight - 0.5) * 2;
  });
  window.addEventListener('resize', function () { resize(); if (reduce) frame(performance.now()); });
  document.addEventListener('pluto:theme', function () { readColors(); if (reduce) frame(performance.now()); });
  document.addEventListener('pluto:view', function (e) {
    if (e.detail === 'home') { resize(); if (reduce) frame(performance.now()); else start(); }
  });

  readColors(); resize();
  if (reduce) {
    // Static, informative frame: one lock held, one waiting, one message in flight.
    resources[0].holder = agents[1]; resources[1].holder = agents[3]; resources[1].queue.push(agents[4]);
    packets.push({ from: agents[0], to: agents[2], start: performance.now() - 450, dur: 1e9 });
    frame(performance.now());
  } else {
    start();
  }
})();
