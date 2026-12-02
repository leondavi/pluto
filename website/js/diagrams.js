/* Diagrams: architecture explorer, topology, push sequence, job lifecycle, roles, jobs simulator. */
(function () {
  'use strict';
  var NS = 'http://www.w3.org/2000/svg';
  function el(tag, a, p) { var n = document.createElementNS(NS, tag); for (var k in a) n.setAttribute(k, a[k]); if (p) p.appendChild(n); return n; }
  function txt(p, x, y, s, cls, anchor, style) { var t = el('text', { x: x, y: y, class: cls || '', 'text-anchor': anchor || 'middle' }, p); if (style) t.setAttribute('style', style); t.textContent = s; return t; }
  function arrowDefs(svg, id, color) {
    var d = el('defs', {}, svg), m = el('marker', { id: id, viewBox: '0 0 10 10', refX: 9, refY: 5, markerWidth: 7, markerHeight: 7, orient: 'auto-start-reverse' }, d);
    el('path', { d: 'M0,0L10,5L0,10z', style: 'fill:' + color }, m);
  }

  // ---------------- Architecture ----------------
  var ARCH = {
    mcp: { t: 'MCP adapter', s: 'PlutoMCPFriend', d: 'Exposes Pluto as native tools inside Claude Code. It holds the session token, renews locks at half their TTL, and delivers inbox messages with tool results or as push wake-ups.', kv: [['Tools', 'pluto_send · pluto_lock_acquire · pluto_task_update'], ['Launch', './PlutoMCPFriend.sh --agent-id coder-1 --role specialist']] },
    pty: { t: 'Terminal wrapper', s: 'PlutoAgentFriend', d: 'Wraps any terminal agent in a PTY proxy and types compact coordination messages into its input when the agent is idle. No MCP support needed.', kv: [['Works with', 'Copilot CLI · Aider · Cursor · custom CLIs'], ['Launch', './PlutoAgentFriend.sh --agent-id coder-2']] },
    pst: { t: 'pst', s: 'PlutoSmartTasks CLI', d: 'One shell command for durable jobs: run, wait, tail, grep, each, follow, give. A temporary join link lets any agent install its own pst and key.', kv: [['Example', "pst run -n sweep -e k=1-12 'bin/sim --seed {k}'"], ['Share', './PlutoSmartTasks.sh']] },
    sdk: { t: 'SDK and protocol', s: 'TCP · HTTP · Python', d: 'Newline-delimited JSON over TCP, or HTTP endpoints, for agents and harnesses in any language. The Python SDK wraps both.', kv: [['Import', 'from pluto_client import PlutoClient'], ['HTTP', '/agents · /locks · /events · /health']] },
    listen: { t: 'Listeners', s: 'TCP :9200 · HTTP :9202', d: 'Accept connections from agents. Each connection becomes its own isolated Erlang process, so one misbehaving agent cannot affect another.', kv: [['Config', 'config/pluto_config.json']] },
    session: { t: 'Sessions', s: 'one process per agent', d: 'Hold an agent\'s identity, inbox and liveness. A session silent for 30 seconds is terminated and enters a reconnect grace period.', kv: [['Heartbeat', 'ping every 15 s; timeout 30 s']] },
    locks: { t: 'Lock manager', s: 'pluto_lock_mgr', d: 'Exclusive write and shared read locks with FIFO wait queues and TTL leases. Every grant carries a monotonic fencing token, so writes from an expired holder can be rejected.', kv: [['Events', 'lock_granted · lock_expired · wait_timeout']] },
    deadlock: { t: 'Deadlock detector', s: 'wait-for graph', d: 'Each new wait adds an edge to a wait-for graph and triggers a depth-first search for a cycle. The youngest waiter becomes the victim; the others are notified.', kv: [['Event', 'deadlock_detected']] },
    msg: { t: 'Message hub', s: 'pluto_msg_hub', d: 'Direct messages, broadcast, topic publish/subscribe, and inboxes that keep messages until they are read.', kv: [['Tools', 'pluto_send · pluto_broadcast · pluto_publish']] },
    hb: { t: 'Heartbeat', s: 'pluto_heartbeat', d: 'Sweeps session liveness and terminates silent sessions, which frees their locks after the grace period so the team does not wait on a dead agent.', kv: [] },
    tasks: { t: 'Task registry', s: 'assign · update · list', d: 'Server-side record of task assignment, ownership, progress and status, visible to the whole team.', kv: [['Tools', 'pluto_task_assign · pluto_task_update']] },
    events: { t: 'Event log', s: 'pluto_event_log', d: 'An append-only, timestamped record of every operation. It is the ground truth for experiments: latency, contention and correctness come from here, not from what agents report.', kv: [['Read', 'GET /events?since_token=0&limit=50']] },
    jobs: { t: 'SmartTasks', s: 'own supervisor', d: 'Owns the processes agents launch, each in its own process group with output kept on the server. Applies standing rules and enforces slots, barriers and locks across agents. A failing job can never take down locks or messaging.', kv: [['Lifecycle', 'queued · running · succeeded · failed · …']] },
    persist: { t: 'Persistence', s: 'durable state', d: 'Durable storage beneath the core, so job records and agent snapshots survive restarts.', kv: [['Tools', 'pluto_snapshot_self · pluto_restore_from_snapshot']] }
  };
  function buildArch() {
    var svg = document.getElementById('archSvg'), detail = document.getElementById('archDetail');
    if (!svg) return;
    var nodes = {};
    function node(id, x, y, w, h) {
      var g = el('g', { class: 'arch-node', tabindex: 0, role: 'button', 'aria-label': ARCH[id].t }, svg);
      el('rect', { x: x, y: y, width: w, height: h, rx: 10 }, g);
      txt(g, x + w / 2, y + h / 2 - 2, ARCH[id].t);
      txt(g, x + w / 2, y + h / 2 + 14, ARCH[id].s, 'sub');
      g.addEventListener('click', function () { select(id); });
      g.addEventListener('keydown', function (e) { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); select(id); } });
      nodes[id] = g;
      return { x: x, y: y, w: w, h: h };
    }
    // frames
    el('rect', { x: 222, y: 12, width: 530, height: 446, rx: 16, class: 'arch-core', 'stroke-width': 1 }, svg);
    txt(svg, 240, 34, 'PLUTO SERVER · ERLANG/OTP SUPERVISION', 'arch-frame-label', 'start');
    txt(svg, 14, 34, 'AGENTS', 'arch-frame-label', 'start');
    el('rect', { x: 240, y: 168, width: 494, height: 168, rx: 12, class: 'arch-frame' }, svg);
    txt(svg, 254, 186, 'COORDINATION CORE', 'arch-frame-label', 'start');
    // flows (drawn first so nodes cover them)
    var agentsY = [56, 150, 244, 338];
    agentsY.forEach(function (y) {
      el('path', { d: 'M184,' + (y + 29) + ' C220,' + (y + 29) + ' 220,85 262,85', class: 'arch-link' }, svg);
      el('path', { d: 'M184,' + (y + 29) + ' C220,' + (y + 29) + ' 220,85 262,85', class: 'arch-flow' }, svg);
    });
    var a = [['mcp'], ['pty'], ['pst'], ['sdk']];
    a.forEach(function (id, i) { node(id[0], 14, agentsY[i], 170, 58); });
    node('listen', 262, 54, 220, 62);
    node('session', 500, 54, 234, 62);
    el('path', { d: 'M482,85 L500,85', class: 'arch-link' }, svg);
    el('path', { d: 'M617,116 L617,168', class: 'arch-link' }, svg);
    var cw = 152, gx = 254, gy = 198;
    [['locks', 'deadlock', 'msg'], ['hb', 'tasks', 'events']].forEach(function (rowIds, r) {
      rowIds.forEach(function (id, c) { node(id, gx + c * (cw + 12), gy + r * 66, cw, 56); });
    });
    node('jobs', 240, 350, 494, 46);
    node('persist', 240, 404, 494, 40);
    function select(id) {
      Object.keys(nodes).forEach(function (k) { nodes[k].classList.toggle('on', k === id); });
      var n = ARCH[id];
      detail.innerHTML = '<span class="eyebrow">' + n.s + '</span><h3>' + n.t + '</h3><p>' + n.d + '</p><div class="kv">' +
        n.kv.map(function (k) { return '<div><span class="muted" style="min-width:70px">' + k[0] + '</span><code>' + k[1] + '</code></div>'; }).join('') + '</div>' +
        '<p class="small muted" style="margin-top:18px">Select another component in the diagram.</p>';
    }
    select('locks');
  }

  // ---------------- Topology ----------------
  function buildTopo() {
    var svg = document.getElementById('topoSvg'); if (!svg) return;
    arrowDefs(svg, 'tpA', 'var(--c-base)'); arrowDefs(svg, 'tpB', 'var(--c-pluto)');
    function agent(x, y, label, cls) { el('circle', { cx: x, cy: y, r: 18, style: 'fill:var(--surface-2);stroke:var(--border-strong);stroke-width:1.5' }, svg); txt(svg, x, y + 4, label, '', 'middle', 'fill:var(--text);font:600 10.5px var(--font-mono)'); }
    // left: hub
    txt(svg, 140, 22, 'Orchestrator as router', '', 'middle', 'fill:var(--text);font:600 14px var(--font-display)');
    var O = { x: 140, y: 80 }, W = [{ x: 50, y: 200 }, { x: 110, y: 230 }, { x: 170, y: 230 }, { x: 230, y: 200 }];
    W.forEach(function (w) { el('path', { d: 'M' + O.x + ',' + (O.y + 18) + ' L' + w.x + ',' + (w.y - 18), style: 'stroke:var(--c-base);stroke-width:1.6;fill:none', 'marker-end': 'url(#tpA)', 'marker-start': 'url(#tpA)' }, svg); });
    el('circle', { cx: O.x, cy: O.y, r: 22, style: 'fill:color-mix(in srgb,var(--c-base) 18%,var(--surface));stroke:var(--c-base);stroke-width:1.5' }, svg);
    txt(svg, O.x, O.y + 4, 'orch', '', 'middle', 'fill:var(--text);font:600 11px var(--font-mono)');
    W.forEach(function (w, i) { agent(w.x, w.y, 'w' + (i + 1)); });
    txt(svg, 140, 272, 'every hand-off: a parent turn + a cold child', '', 'middle', 'fill:var(--muted);font:500 11px var(--font)');
    txt(svg, 140, 290, '10.0 s per hand-off', '', 'middle', 'fill:var(--text);font:700 13px var(--font-display)');
    // divider
    el('line', { x1: 280, x2: 280, y1: 20, y2: 280, style: 'stroke:var(--border)' }, svg);
    // right: peers + pluto
    txt(svg, 420, 22, 'Peers with Pluto', '', 'middle', 'fill:var(--text);font:600 14px var(--font-display)');
    var C = { x: 420, y: 150 }, Q = [{ x: 340, y: 80 }, { x: 500, y: 80 }, { x: 500, y: 220 }, { x: 340, y: 220 }];
    Q.forEach(function (q) { el('line', { x1: q.x, y1: q.y, x2: C.x, y2: C.y, style: 'stroke:var(--border-strong);stroke-dasharray:3 4' }, svg); });
    for (var i = 0; i < 4; i++) {
      var a = Q[i], b = Q[(i + 1) % 4];
      var mx = (a.x + b.x) / 2 + (a.y === b.y ? 0 : (a.x > C.x ? 34 : -34)), my = (a.y + b.y) / 2 + (a.x === b.x ? 0 : (a.y < C.y ? -30 : 30));
      el('path', { d: 'M' + a.x + ',' + a.y + ' Q' + mx + ',' + my + ' ' + b.x + ',' + b.y, style: 'stroke:var(--c-pluto);stroke-width:1.8;fill:none', 'marker-end': 'url(#tpB)' }, svg);
    }
    el('circle', { cx: C.x, cy: C.y, r: 26, fill: 'url(#coreGradTopo)', style: 'stroke:var(--accent)' }, svg);
    var d = el('defs', {}, svg), rg = el('radialGradient', { id: 'coreGradTopo', cx: '35%', cy: '30%', r: '75%' }, d);
    el('stop', { offset: '0', 'stop-color': '#6b8cff' }, rg); el('stop', { offset: '1', 'stop-color': '#1b2468' }, rg);
    txt(svg, C.x, C.y + 4, 'Pluto', '', 'middle', 'fill:#fff;font:700 11px var(--font-display)');
    Q.forEach(function (q, i) { agent(q.x, q.y, 'w' + (i + 1)); });
    txt(svg, 420, 272, 'one tool call; receiver already waiting', '', 'middle', 'fill:var(--muted);font:500 11px var(--font)');
    txt(svg, 420, 290, '6.0 s per hand-off', '', 'middle', 'fill:var(--text);font:700 13px var(--font-display)');
  }

  // ---------------- Push sequence ----------------
  function buildPush() {
    var svg = document.getElementById('pushSvg'); if (!svg) return;
    arrowDefs(svg, 'puA', 'var(--text-2)');
    var L = [{ x: 90, t: 'Pluto server' }, { x: 300, t: 'Inbox adapter' }, { x: 510, t: 'Claude Code session' }];
    L.forEach(function (l, i) {
      el('rect', { x: l.x - 78, y: 8, width: 156, height: 34, rx: 9, style: 'fill:var(--surface-2);stroke:' + (i === 1 ? 'var(--teal)' : 'var(--border-strong)') }, svg);
      txt(svg, l.x, 30, l.t, '', 'middle', 'fill:var(--text);font:600 12.5px var(--font)');
      el('line', { x1: l.x, x2: l.x, y1: 42, y2: 290, style: 'stroke:var(--border-strong);stroke-dasharray:3 4' }, svg);
    });
    txt(svg, 300, 58, 'no model turn', '', 'middle', 'fill:var(--teal);font:500 10.5px var(--font-mono)');
    function msg(y, from, to, n, label, color) {
      var a = L[from].x, b = L[to].x, dir = b > a ? 1 : -1;
      el('line', { x1: a + dir * 4, x2: b - dir * 6, y1: y, y2: y, style: 'stroke:' + (color || 'var(--text-2)') + ';stroke-width:1.6', 'marker-end': 'url(#puA)' }, svg);
      var mx = (a + b) / 2;
      var bx = mx + 10 - label.length * 3.4 - 16;
      el('circle', { cx: bx, cy: y - 13, r: 9, style: 'fill:var(--accent)' }, svg);
      txt(svg, bx, y - 9.5, n, '', 'middle', 'fill:var(--accent-ink);font:700 10px var(--font)');
      txt(svg, mx + 10, y - 9, label, '', 'middle', 'fill:var(--text-2);font:500 12px var(--font)');
    }
    el('rect', { x: 80, y: 82, width: 20, height: 26, rx: 4, style: 'fill:var(--accent)' }, svg);
    txt(svg, 112, 100, 'message queued', '', 'start', 'fill:var(--muted);font:500 11px var(--font)');
    msg(132, 0, 1, '1', 'new work detected');
    msg(184, 1, 2, '2', 'wake-up, metadata only');
    msg(236, 2, 0, '3', 'pluto_recv');
    msg(280, 0, 2, '4', 'queued messages returned');
  }

  // ---------------- Lifecycle ----------------
  function buildLifecycle() {
    var svg = document.getElementById('lcSvg'); if (!svg) return;
    arrowDefs(svg, 'lcA', 'var(--border-strong)');
    function n(x, y, w, label, cls) { var g = el('g', { class: 'lc-node ' + (cls || '') }, svg); el('rect', { x: x, y: y, width: w, height: 32, rx: 8 }, g); txt(g, x + w / 2, y + 20, label); return { x: x, y: y, w: w }; }
    function e(d) { el('path', { d: d, class: 'lc-edge', 'marker-end': 'url(#lcA)' }, svg); }
    var q = n(10, 40, 84, 'queued'), s = n(10, 104, 84, 'starting'), r = n(10, 168, 84, 'running', 'run'), p = n(10, 240, 84, 'paused');
    e('M52,72 L52,102'); e('M52,136 L52,166'); e('M42,200 L42,238'); e('M62,238 L62,202');
    txt(svg, 102, 92, '--slot · --after · --lock', '', 'start', 'fill:var(--muted);font:500 10px var(--font-mono)');
    var ends = [['succeeded', 'good'], ['failed', 'bad'], ['cancelled', 'bad'], ['signaled', 'bad'], ['timed_out', 'bad'], ['output_limit', 'bad']];
    ends.forEach(function (en, i) {
      var y = 20 + i * 42;
      n(300, y, 130, en[0], 'end ' + en[1]);
      e('M94,184 C190,184 200,' + (y + 16) + ' 298,' + (y + 16));
    });
    n(450, 60, 100, 'orphaned', 'end');
    n(450, 130, 100, 'lost', 'end');
    txt(svg, 500, 186, 'runner gone or', '', 'middle', 'fill:var(--muted);font:500 10.5px var(--font)');
    txt(svg, 500, 200, 'server restarted', '', 'middle', 'fill:var(--muted);font:500 10.5px var(--font)');
    txt(svg, 112, 292, 'rules act here: stop · pause · input · append · tell', '', 'start', 'fill:var(--teal);font:500 10.5px var(--font-mono)');
  }

  // ---------------- Roles ----------------
  var ROLES = [
    ['orchestrator', 'Orchestrator', 'i-route', 'Decomposition, task list, assignments', 'Splits the goal into tasks that never conflict on the same file at the same time, assigns them, answers clarifications, and merges results. It plans; it does not do the work.', ['task_assigned', 'pluto_task_assign', 'spec_contract', 'pluto_list_agents']],
    ['specialist', 'Specialist', 'i-code', 'Implementing assigned code changes', 'Takes write locks on its files before editing, implements the assigned change, releases the locks and reports back. Asks instead of guessing when the task is ambiguous.', ['pluto_lock_acquire', 'task_result', 'task_clarification_request', 'scope_mismatch']],
    ['reviewer', 'Reviewer', 'i-review', 'Static review and design sanity', 'Reviews a diff or output against the task\'s definition of done and returns a verdict. In the logistics benchmark, the reviewer caught a bug the passing tests missed.', ['review', 'approved', 'needs_changes', 'decomposition_feedback']],
    ['qa', 'QA / Tester', 'i-check', 'Running tests', 'Runs the test suite for completed tasks, using each task\'s verification hint, and reports the result.', ['qa_result', 'pst run', 'pst wait']],
    ['experiment-runner', 'Experiment runner', 'i-flask', 'Reproducible runs, metrics, artifacts', 'Launches experiments as durable jobs, records seeds, metrics and artifacts, and reports results that others can reproduce.', ['experiment_result', 'pst run -e', '--slot gpu:N']],
    ['evaluator', 'Evaluator', 'i-scale', 'Baseline vs. candidate comparisons', 'Compares a candidate against a baseline on agreed metrics and writes an evaluation report.', ['evaluation_report']],
    ['data-steward', 'Data steward', 'i-db', 'Dataset versioning and schemas', 'Owns datasets: versions, schemas and the locks that keep concurrent writers from corrupting them.', ['pluto_lock_acquire', 'file:data/…']],
    ['deployer', 'Deployer', 'i-rocket', 'Staging, canary, production, rollback', 'Promotes a build from staging to canary to production and rolls back on failure.', ['deploy_result']],
    ['ssh-bridge', 'SSH bridge', 'i-bridge', 'Safely executing remote commands', 'Runs commands on remote hosts on the team\'s behalf, with an explicit request and result for each.', ['remote_task', 'remote_result']]
  ];
  function buildRoles() {
    var list = document.getElementById('roleList'), panel = document.getElementById('rolePanel'); if (!list) return;
    ROLES.forEach(function (r, i) {
      var b = document.createElement('button');
      b.setAttribute('role', 'tab'); b.setAttribute('aria-selected', i === 0 ? 'true' : 'false');
      b.innerHTML = '<svg class="icon"><use href="#' + r[2] + '"/></svg>' + r[1];
      b.addEventListener('click', function () { show(i); });
      list.appendChild(b);
    });
    function show(i) {
      var r = ROLES[i];
      list.querySelectorAll('button').forEach(function (b, j) { b.setAttribute('aria-selected', j === i ? 'true' : 'false'); });
      panel.innerHTML = '<div class="icon-tile"><svg class="icon"><use href="#' + r[2] + '"/></svg></div><h3>' + r[1] + '</h3><div class="owns">owns: ' + r[3] + '</div><p>' + r[4] + '</p>' +
        '<div class="chips">' + r[5].map(function (c) { return '<span class="chip">' + c + '</span>'; }).join('') + '</div>' +
        '<p class="small muted" style="margin:18px 0 0">Load it: <code>--role ' + r[0] + '</code> · <a href="https://github.com/leondavi/pluto/blob/master/library/roles/' + r[0] + '.md" target="_blank" rel="noopener">read the prompt</a></p>';
    }
    show(0);
  }

  // ---------------- SmartTasks jobs simulator ----------------
  function buildJobs() {
    var grid = document.getElementById('jobsGrid'); if (!grid) return;
    var logEl = document.getElementById('jobsLog'), cmd = document.getElementById('jobsCmd');
    var slotR = document.getElementById('slotRange'), pollR = document.getElementById('pollRange');
    var runBtn = document.getElementById('jobsRun'), clockEl = document.getElementById('jobsClock');
    var shellEl = document.getElementById('stepsShell'), pstEl = document.getElementById('stepsPst');
    var jobs = [], t = 0, timer = null, steps = { shell: 0, pst: 0 }, lastPoll = 0;
    function renderCmd() {
      cmd.innerHTML = 'pst run <span class="k">-n</span> <span class="s">m</span> <span class="k">-e</span> <span class="s">k=1-12</span> <span class="s">\'bin/model --member {k}\'</span> <span class="k">--slot</span> <span class="s">cpu:' + slotR.value + '</span> <span class="k">--on</span> <span class="s">\'UNSTABLE\'</span> <span class="k">--stop --tell</span>';
      document.getElementById('slotVal').textContent = slotR.value;
      document.getElementById('pollVal').textContent = pollR.value;
    }
    function reset() {
      clearInterval(timer); timer = null; t = 0; lastPoll = 0; steps = { shell: 1, pst: 1 };
      grid.innerHTML = ''; logEl.innerHTML = '';
      jobs = [];
      for (var i = 1; i <= 12; i++) {
        var dur = 14 + Math.round(Math.random() * 26);
        var bad = Math.random() < 0.2;
        jobs.push({ id: 'm/' + i, dur: dur, fault: bad ? Math.round(dur * (0.3 + Math.random() * 0.4)) : -1, state: 'queued', p: 0, el: null });
      }
      jobs.forEach(function (j) {
        var d = document.createElement('div'); d.className = 'job queued';
        d.innerHTML = '<div class="jn">' + j.id + '</div><div class="js">queued</div><span class="bar"></span>';
        grid.appendChild(d); j.el = d;
      });
      update();
    }
    function note(cls, s) {
      var d = document.createElement('div'); d.className = 'ln';
      d.innerHTML = '<span class="t">' + t + 's</span><span class="' + cls + '">' + s + '</span>';
      logEl.appendChild(d); logEl.scrollTop = logEl.scrollHeight;
    }
    function update() {
      jobs.forEach(function (j) {
        j.el.className = 'job ' + j.state;
        j.el.querySelector('.js').textContent = j.state === 'stopped' ? 'stopped by rule' : j.state;
        j.el.querySelector('.bar').style.width = Math.round(j.p * 100) + '%';
      });
      clockEl.textContent = 't = ' + t + ' s';
      shellEl.textContent = steps.shell; pstEl.textContent = steps.pst;
    }
    function tick() {
      t += 1;
      var running = jobs.filter(function (j) { return j.state === 'running'; });
      running.forEach(function (j) {
        j.elapsed = (j.elapsed || 0) + 1; j.p = Math.min(1, j.elapsed / j.dur);
        if (j.fault > 0 && j.elapsed >= j.fault) {
          j.state = 'stopped';
          note('err', 'rule fired on ' + j.id + ': line matched UNSTABLE → stopped');
          note('op', 'notice → agent (one wake-up)');
          steps.pst += 2; // wake, then one rerun command
          note('ok', 'agent reruns ' + j.id + ' with a smaller time step (1 command)');
          var rerun = { id: j.id + "'", dur: j.dur, fault: -1, state: 'queued', p: 0, el: null };
          var d = document.createElement('div'); d.className = 'job queued';
          d.innerHTML = '<div class="jn">' + rerun.id + '</div><div class="js">queued</div><span class="bar"></span>';
          grid.appendChild(d); rerun.el = d; jobs.push(rerun);
        } else if (j.p >= 1) { j.state = 'succeeded'; }
      });
      var slots = +slotR.value;
      var active = jobs.filter(function (j) { return j.state === 'running'; }).length;
      jobs.forEach(function (j) { if (j.state === 'queued' && active < slots) { j.state = 'running'; j.elapsed = 0; active++; } });
      // shell loop: one paid step per poll interval while anything is unfinished
      if (t - lastPoll >= +pollR.value) { steps.shell += 1; lastPoll = t; }
      var left = jobs.filter(function (j) { return j.state === 'queued' || j.state === 'running'; }).length;
      if (!left) {
        clearInterval(timer); timer = null; steps.pst += 1;
        note('ok', 'pst wait m → all jobs ended (' + jobs.filter(function (j) { return j.state === 'succeeded'; }).length + ' succeeded)');
        runBtn.innerHTML = '<svg class="icon icon-sm"><use href="#i-restart"/></svg>Run again';
      }
      update();
    }
    function run() {
      reset(); renderCmd();
      note('op', 'agent: pst run … (12 jobs, 1 command)');
      note('op', 'agent: pst wait m -t 600  (sleeps, no polling)');
      runBtn.innerHTML = '<svg class="icon icon-sm"><use href="#i-restart"/></svg>Restart';
      var slots = +slotR.value;
      jobs.slice(0, slots).forEach(function (j) { j.state = 'running'; j.elapsed = 0; });
      update();
      timer = setInterval(tick, window.matchMedia('(prefers-reduced-motion: reduce)').matches ? 30 : 160);
    }
    runBtn.addEventListener('click', run);
    slotR.addEventListener('input', renderCmd); pollR.addEventListener('input', renderCmd);
    renderCmd(); reset();
    note('note', 'Press "Run sweep" to start the simulation.');
  }

  buildArch(); buildTopo(); buildPush(); buildLifecycle(); buildRoles(); buildJobs();
})();
