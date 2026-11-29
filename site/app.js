// Static analysis site for the run store. Built by site.rb (lib/site_builder.rb),
// which writes data/index.json and data/posts/{post_id}.json next to this file.
// No dependencies and no build step: charts are plain SVG.
'use strict';

const app = document.getElementById('app');
const SVGNS = 'http://www.w3.org/2000/svg';
const COLORS = ['--c1', '--c2', '--c3', '--c4', '--c5', '--c6', '--c7', '--c8'].map((v) => `var(${v})`);
const PCTS = ['5', '10', '20', '30', '40', '50', '60', '70', '80', '90', '95'];
let indexData = null;

// ---------- DOM helpers ----------

function h(tag, attrs, ...children) {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs || {})) {
    if (v == null || v === false) continue;
    if (k === 'class') el.className = v;
    else if (k.startsWith('on')) el.addEventListener(k.slice(2), v);
    else el.setAttribute(k, v === true ? '' : v);
  }
  append(el, children);
  return el;
}

function append(el, children) {
  for (const c of children.flat(Infinity)) {
    if (c == null || c === false) continue;
    el.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return el;
}

function s(tag, attrs, ...children) {
  const el = document.createElementNS(SVGNS, tag);
  for (const [k, v] of Object.entries(attrs || {})) if (v != null) el.setAttribute(k, v);
  for (const c of children.flat(Infinity)) {
    if (c == null) continue;
    el.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return el;
}

async function fetchJSON(path) {
  const res = await fetch(path, { cache: 'no-cache' });
  if (!res.ok) throw new Error(`${path}: HTTP ${res.status}`);
  return res.json();
}

// ---------- formatting ----------

const isNum = (x) => typeof x === 'number' && Number.isFinite(x);
const pct = (p, digits = 1) => (isNum(p) ? `${(p * 100).toFixed(digits)}%` : '–');
const money = (c) => (isNum(c) ? `$${c < 1 ? c.toFixed(3) : c.toFixed(2)}` : '–');
const score = (x) => (isNum(x) ? x.toFixed(1) : '–');
const date = (iso) => (iso ? iso.replace('T', ' ').replace(/:\d\dZ$/, 'Z') : '–');

function num(x) {
  if (!isNum(x)) return '–';
  const a = Math.abs(x);
  if (a >= 1e6) return x.toExponential(3);
  if (a >= 100) return x.toFixed(0);
  if (a >= 1) return x.toFixed(2).replace(/\.?0+$/, '');
  return x.toPrecision(3);
}

function topOption(value) {
  const entries = Object.entries(value || {}).filter(([, p]) => isNum(p));
  if (!entries.length) return null;
  return entries.reduce((a, b) => (b[1] > a[1] ? b : a));
}

// Short text for a normalized forecast value of the given type.
function valueText(type, value) {
  if (value == null) return '–';
  if (type === 'binary') return pct(value);
  if (type === 'multiple_choice') {
    const top = topOption(value);
    return top ? `${top[0]} ${pct(top[1], 0)}` : '–';
  }
  if (value['50'] == null) return '–';
  return `${num(value['50'])} [${num(value['10'])}–${num(value['90'])}]`;
}

function outcomeText(type, outcome, label) {
  if (outcome == null) return label || '–';
  if (type === 'binary') return outcome === 1 ? 'Yes' : 'No';
  if (type === 'multiple_choice') return outcome;
  return num(outcome);
}

function statusBadge(status) {
  const cls = { submitted: 'good', resolved: 'good', failed: 'bad', annulled: 'warn', ambiguous: 'warn' }[status];
  return h('span', { class: `badge ${cls || ''}` }, status || 'unresolved');
}

function runLink(run) {
  if (!run || !run.repository || !run.run_id) return null;
  return h('a', { href: `https://github.com/${run.repository}/actions/runs/${run.run_id}`, target: '_blank', rel: 'noopener' },
    `run ${run.run_id}${run.run_attempt && run.run_attempt !== '1' ? `#${run.run_attempt}` : ''}`);
}

const mean = (xs) => (xs.length ? xs.reduce((a, b) => a + b, 0) / xs.length : null);

function setTheme() {
  try {
    const t = localStorage.getItem('theme');
    if (t) document.documentElement.dataset.theme = t;
  } catch (e) { /* storage blocked */ }
}

// ---------- index view ----------

const filters = { q: '', type: '', tournament: '', prompt_version: '', resolution: '', sort: 'latest_recorded_at', dir: -1 };

async function loadIndex() {
  if (!indexData) indexData = await fetchJSON('data/index.json');
  document.getElementById('built').textContent =
    `built ${date(indexData.built_at)} from ${indexData.store}` +
    (indexData.include_tests ? ' (incl. test questions)'
      : indexData.counts && indexData.counts.test_posts_excluded ? ` (${indexData.counts.test_posts_excluded} test posts hidden)` : '');
  return indexData;
}

function filtered(posts) {
  const q = filters.q.toLowerCase();
  return posts.filter((p) =>
    (!q || `${p.title} ${p.post_id}`.toLowerCase().includes(q)) &&
    (!filters.type || p.type === filters.type) &&
    (!filters.tournament || (p.tournaments || []).includes(filters.tournament)) &&
    (!filters.prompt_version || p.prompt_version === filters.prompt_version) &&
    (!filters.resolution || (filters.resolution === 'unresolved' ? !p.resolution_status : p.resolution_status === filters.resolution)));
}

function select(name, label, values) {
  const el = h('select', { 'aria-label': label, onchange: (e) => { filters[name] = e.target.value; renderIndexBody(); } },
    h('option', { value: '' }, `All ${label}`),
    values.map((v) => h('option', { value: v, selected: filters[name] === v }, v)));
  return el;
}

async function renderIndex() {
  const data = await loadIndex();
  const posts = data.posts;
  const uniq = (f) => [...new Set(posts.flatMap(f).filter(Boolean))].sort();
  app.replaceChildren(
    h('div', { class: 'filters' },
      h('input', { type: 'search', placeholder: 'Search title or post id', value: filters.q,
        oninput: (e) => { filters.q = e.target.value; renderIndexBody(); } }),
      select('type', 'types', uniq((p) => [p.type])),
      select('tournament', 'tournaments', uniq((p) => p.tournaments || [])),
      select('prompt_version', 'prompt versions', uniq((p) => [p.prompt_version])),
      select('resolution', 'resolutions', ['resolved', 'unresolved', 'annulled', 'ambiguous'])),
    h('div', { id: 'index-body' }));
  renderIndexBody();
}

function renderIndexBody() {
  const body = document.getElementById('index-body');
  if (!body) return;
  const posts = filtered(indexData.posts);
  if (!indexData.posts.length) {
    const c = indexData.counts || {};
    body.replaceChildren(c.test_posts_excluded
      ? h('p', { class: 'muted' }, `All ${c.run_records} run records are for test questions (${c.test_posts_excluded} posts), which are hidden by default. Rebuild with `,
        h('code', {}, 'ruby site.rb --include-tests'), ' to see them.')
      : h('p', { class: 'muted' }, `No run records in ${indexData.store}/runs. Run `, h('code', {}, 'ruby site.rb --sync'),
        ' to fetch them, or set RUN_STORE_DIR to where they are.'));
    return;
  }
  const resolved = posts.filter((p) => p.resolution_status === 'resolved');
  const peer = resolved.map((p) => p.spot_peer_score).filter(isNum);
  const costs = posts.map((p) => p.cost).filter(isNum);
  const failedOnly = posts.filter((p) => !p.submitted_at).length;
  body.replaceChildren(
    h('div', { class: 'tiles' },
      tile('Posts', posts.length),
      tile('Submitted', posts.length - failedOnly),
      tile('Never submitted', failedOnly, failedOnly ? 'bad' : ''),
      tile('Runs (failed)', `${sum(posts.map((p) => p.runs))} (${sum(posts.map((p) => p.failed_runs))})`),
      tile('Resolved', resolved.length),
      tile('Mean spot peer', score(mean(peer)), isNum(mean(peer)) ? (mean(peer) >= 0 ? 'good' : 'bad') : ''),
      tile('Mean cost / post', money(mean(costs))),
      tile('Total cost', money(sum(costs)))),
    postTable(posts),
    h('h2', {}, 'Across questions'),
    h('p', { class: 'muted small' },
      'Scores are Metaculus’s own (score_data from the resolution backfill), for the final submitted forecast. ',
      'Per-forecaster scores and whether revision and consensus beat plain pooling need lib/scoring.rb (#293).'),
    h('div', { class: 'two' },
      h('div', {}, groupTable('By question type', posts, (p) => [p.type])),
      h('div', {}, groupTable('By tournament', posts, (p) => (p.tournaments && p.tournaments.length ? p.tournaments : ['(unknown)'])))),
    groupTable('By prompt version', posts, (p) => [p.prompt_version || '(none)']),
    h('h2', {}, 'Calibration (binary, resolved)'),
    calibration(posts.filter((p) => p.type === 'binary' && p.resolution_status === 'resolved' && isNum(p.consensus) && p.outcome != null)));
}

const sum = (xs) => xs.filter(isNum).reduce((a, b) => a + b, 0);

function tile(label, value, cls = '') {
  return h('div', { class: 'tile' }, h('div', { class: 'label' }, label), h('div', { class: `value ${cls}` }, value));
}

const COLUMNS = [
  { key: 'title', label: 'Question' },
  { key: 'type', label: 'Type' },
  { key: 'consensus', label: 'Consensus', sortValue: (p) => (p.type === 'binary' ? p.consensus : null) },
  { key: 'resolution_label', label: 'Resolution', sortValue: (p) => p.resolution_status || '' },
  { key: 'spot_peer_score', label: 'Peer', num: true },
  { key: 'spot_baseline_score', label: 'Baseline', num: true },
  { key: 'cost', label: 'Cost', num: true },
  { key: 'runs', label: 'Runs', num: true },
  { key: 'prompt_version', label: 'Prompt' },
  { key: 'latest_recorded_at', label: 'Latest run' }
];

function postTable(posts) {
  const col = COLUMNS.find((c) => c.key === filters.sort) || COLUMNS[COLUMNS.length - 1];
  const val = col.sortValue || ((p) => p[col.key]);
  const sorted = [...posts].sort((a, b) => {
    const x = val(a); const y = val(b);
    if (x == null && y == null) return 0;
    if (x == null) return 1;
    if (y == null) return -1;
    return (x < y ? -1 : x > y ? 1 : 0) * filters.dir;
  });
  const head = h('tr', {}, COLUMNS.map((c) => h('th', {
    class: `sortable ${c.num ? 'num' : ''}`,
    onclick: () => {
      filters.dir = filters.sort === c.key ? -filters.dir : (c.num ? -1 : 1);
      filters.sort = c.key;
      renderIndexBody();
    }
  }, c.label, filters.sort === c.key ? (filters.dir > 0 ? ' ▲' : ' ▼') : '')));
  const rows = sorted.map((p) => h('tr', {},
    h('td', { class: 'title' },
      h('a', { href: `#/post/${p.post_id}` }, p.title || `Post ${p.post_id}`),
      ' ', h('span', { class: 'muted small' }, p.post_id),
      p.test_question ? [' ', h('span', { class: 'badge' }, 'test')] : null,
      !p.submitted_at ? [' ', statusBadge('failed')] : null),
    h('td', {}, p.type || '–'),
    h('td', { class: 'mono small' }, valueText(p.type, p.consensus)),
    h('td', {}, p.resolution_status && p.resolution_status !== 'resolved'
      ? statusBadge(p.resolution_status)
      : outcomeText(p.type, p.outcome, p.resolution_label)),
    h('td', { class: `num ${isNum(p.spot_peer_score) ? (p.spot_peer_score >= 0 ? 'good' : 'bad') : ''}` }, score(p.spot_peer_score)),
    h('td', { class: 'num' }, score(p.spot_baseline_score)),
    h('td', { class: 'num' }, money(p.cost)),
    h('td', { class: 'num' }, p.runs, p.failed_runs ? h('span', { class: 'bad small' }, ` (${p.failed_runs}✗)`) : null),
    h('td', { class: 'mono small' }, (p.prompt_version || '–').slice(0, 8)),
    h('td', { class: 'small' }, date(p.latest_recorded_at))));
  return h('div', { class: 'scroll' }, h('table', {}, h('thead', {}, head), h('tbody', {}, rows)));
}

function groupTable(title, posts, keysOf) {
  const groups = new Map();
  for (const p of posts) for (const k of keysOf(p)) {
    if (!groups.has(k)) groups.set(k, []);
    groups.get(k).push(p);
  }
  const rows = [...groups.entries()].sort((a, b) => b[1].length - a[1].length).map(([k, ps]) => {
    const res = ps.filter((p) => p.resolution_status === 'resolved');
    const peer = mean(res.map((p) => p.spot_peer_score).filter(isNum));
    return h('tr', {},
      h('td', { class: 'mono small' }, k),
      h('td', { class: 'num' }, ps.length),
      h('td', { class: 'num' }, ps.filter((p) => p.submitted_at).length),
      h('td', { class: 'num' }, res.length),
      h('td', { class: `num ${isNum(peer) ? (peer >= 0 ? 'good' : 'bad') : ''}` }, score(peer)),
      h('td', { class: 'num' }, score(mean(res.map((p) => p.spot_baseline_score).filter(isNum)))),
      h('td', { class: 'num' }, money(mean(ps.map((p) => p.cost).filter(isNum)))));
  });
  return h('div', {},
    h('h2', {}, title),
    h('div', { class: 'scroll' }, h('table', {},
      h('thead', {}, h('tr', {}, ['', 'Posts', 'Submitted', 'Resolved', 'Mean peer', 'Mean baseline', 'Cost / post']
        .map((l, i) => h('th', { class: i ? 'num' : '' }, l)))),
      h('tbody', {}, rows))));
}

// Reliability plot: consensus probability binned in tenths vs. observed frequency.
function calibration(posts) {
  if (!posts.length) return h('p', { class: 'muted' }, 'No resolved binary questions yet.');
  const bins = Array.from({ length: 10 }, () => []);
  for (const p of posts) bins[Math.min(9, Math.floor(p.consensus * 10))].push(p);
  const W = 360; const H = 300; const m = { l: 40, r: 12, t: 10, b: 36 };
  const x = (v) => m.l + v * (W - m.l - m.r);
  const y = (v) => H - m.b - v * (H - m.t - m.b);
  const maxN = Math.max(...bins.map((b) => b.length));
  const ticks = [0, 0.25, 0.5, 0.75, 1];
  const brier = mean(posts.map((p) => (p.consensus - p.outcome) ** 2));
  const svg = s('svg', { viewBox: `0 0 ${W} ${H}`, role: 'img', 'aria-label': 'Calibration plot', style: 'max-width:420px' },
    ticks.map((t) => [
      s('line', { class: 'gridline', x1: x(t), x2: x(t), y1: y(0), y2: y(1) }),
      s('line', { class: 'gridline', x1: x(0), x2: x(1), y1: y(t), y2: y(t) }),
      s('g', { class: 'axis' },
        s('text', { x: x(t), y: H - m.b + 14, 'text-anchor': 'middle' }, `${t * 100}%`),
        s('text', { x: m.l - 6, y: y(t) + 4, 'text-anchor': 'end' }, `${t * 100}%`))]),
    s('line', { x1: x(0), y1: y(0), x2: x(1), y2: y(1), stroke: 'var(--muted)', 'stroke-dasharray': '4 3' }),
    s('text', { x: x(0.5), y: H - 4, 'text-anchor': 'middle', class: 'axis' }, 'consensus probability'),
    bins.map((b) => {
      if (!b.length) return null;
      const px = mean(b.map((p) => p.consensus)); const py = mean(b.map((p) => p.outcome));
      return s('circle', { cx: x(px), cy: y(py), r: 3 + 9 * Math.sqrt(b.length / maxN), fill: COLORS[0], 'fill-opacity': 0.7 },
        s('title', {}, `${b.length} questions: mean forecast ${pct(px)}, resolved yes ${pct(py)}`));
    }));
  return h('div', { class: 'chart' }, svg,
    h('div', { class: 'legend muted' }, `${posts.length} questions · Brier ${brier.toFixed(3)} · dot area ∝ count · y = share resolved Yes`));
}

// ---------- post view ----------

async function renderPost(postId) {
  app.replaceChildren(h('p', { class: 'muted' }, 'Loading…'));
  loadIndex().catch(() => {});
  let data;
  try {
    data = await fetchJSON(`data/posts/${encodeURIComponent(postId)}.json`);
  } catch (e) {
    app.replaceChildren(h('p', {}, `No data for post ${postId}. `, h('a', { href: '#/' }, 'Back to the list')));
    return;
  }
  const { summary: sm, latest: lt, resolution: res, runs } = data;
  const type = sm.type;
  const parts = [
    h('p', { class: 'small' }, h('a', { href: '#/' }, '← All questions')),
    h('h1', {}, sm.title || `Post ${sm.post_id}`),
    h('div', { class: 'meta' },
      h('span', {}, h('a', { href: lt ? lt.question.url : `https://www.metaculus.com/questions/${sm.post_id}/`, target: '_blank', rel: 'noopener' },
        `Metaculus ${sm.post_id}`)),
      h('span', {}, 'type ', h('b', {}, type || '–')),
      sm.tournaments && sm.tournaments.length ? h('span', {}, 'tournament ', h('b', {}, sm.tournaments.join(', '))) : null,
      h('span', {}, 'prompt ', h('b', { class: 'mono' }, sm.prompt_version || '–')),
      h('span', {}, 'cost ', h('b', {}, money(sm.cost))),
      lt ? h('span', {}, 'submitted ', h('b', {}, date(lt.recorded_at)), ' ', runLink(lt.run)) : statusBadge('failed'),
      sm.test_question ? h('span', { class: 'badge' }, 'test question') : null)
  ];

  parts.push(resolutionBlock(type, res));

  if (!lt) {
    parts.push(h('p', { class: 'bad' }, 'No run of this post reached submission. See the run history below.'));
  } else {
    parts.push(h('h2', {}, 'Forecasts'), forecastChart(type, chartRows(type, lt, res), res && res.outcome, lt.question));
    parts.push(movementTable(type, lt));
    parts.push(comparisonTable(type, lt, res));
    parts.push(h('h2', {}, 'Pipeline'), timeline(type, lt));
    parts.push(questionBlock(lt.question));
  }
  parts.push(h('h2', {}, 'Run history'), runsTable(type, runs));
  app.replaceChildren(...parts);
  window.scrollTo(0, 0);
}

function resolutionBlock(type, res) {
  if (!res) return h('div', { class: 'tiles' }, tile('Resolution', 'not yet'));
  const sd = res.score_data || {};
  return h('div', { class: 'tiles' },
    tile('Resolution', res.status === 'resolved' ? outcomeText(type, res.outcome, res.label) : res.status,
      res.status === 'resolved' ? '' : 'warn'),
    tile('Spot peer score', score(sd.spot_peer_score), isNum(sd.spot_peer_score) ? (sd.spot_peer_score >= 0 ? 'good' : 'bad') : ''),
    tile('Spot baseline score', score(sd.spot_baseline_score)),
    tile('Resolved', date(res.actual_resolve_time)));
}

// Rows for the forecast chart: each forecaster's forecast → revision, then the pooled and final values.
function chartRows(type, lt, res) {
  const rows = [];
  const providers = [...new Set([...Object.keys(lt.stages.forecast || {}), ...Object.keys(lt.stages.revision || {})])];
  for (const p of providers) {
    const f = lt.stages.forecast[p]; const r = lt.stages.revision[p];
    // Without a revision, the first forecast is the row's value.
    rows.push({ label: p, value: r ? r.value : f && f.value, from: r && f ? f.value : null });
  }
  if (lt.baseline && lt.baseline.value != null) rows.push({ label: 'pooled revisions', value: lt.baseline.value, kind: 'pool' });
  if (lt.stages.consensus) rows.push({ label: 'consensus', value: lt.stages.consensus.value, kind: 'consensus' });
  if (lt.community) rows.push({ label: `community (${lt.community.forecaster_count ?? '?'})`, value: lt.community.value, kind: 'community' });
  if (res && res.my_forecast != null) rows.push({ label: 'final on Metaculus', value: res.my_forecast, kind: 'final' });
  return rows;
}

function forecastChart(type, rows, outcome, question) {
  if (type === 'multiple_choice') return mcChart(rows, outcome, question);
  if (type === 'binary') return lineChart(rows, outcome, { min: 0, max: 1, fmt: (v) => pct(v, 0), binary: true });
  const all = rows.flatMap((r) => [r.value, r.from].filter(Boolean).flatMap((v) => [v['5'], v['95']])).filter(isNum);
  if (isNum(outcome)) all.push(outcome);
  if (!all.length) return h('p', { class: 'muted' }, 'No parsed forecast values.');
  let min = Math.min(...all); let max = Math.max(...all);
  const pad = (max - min || Math.abs(max) || 1) * 0.05;
  min -= pad; max += pad;
  return lineChart(rows, outcome, { min, max, fmt: num, unit: question && question.unit });
}

// One row per stage on a shared x axis. Binary: a dot (with an arrow from the first forecast);
// numeric/discrete: P5–P95 line, P20–P80 bar and a P50 tick.
function lineChart(rows, outcome, { min, max, fmt, binary, unit }) {
  const W = 760; const rowH = 28; const m = { l: 150, r: 20, t: 8, b: 30 };
  const H = m.t + m.b + rows.length * rowH;
  const x = (v) => m.l + ((v - min) / (max - min)) * (W - m.l - m.r);
  const yc = (i) => m.t + i * rowH + rowH / 2;
  const ticks = niceTicks(min, max, 6);
  const color = (r, i) => (r.kind === 'consensus' ? 'var(--text)' : r.kind ? 'var(--muted)' : COLORS[i % COLORS.length]);
  const svg = s('svg', { viewBox: `0 0 ${W} ${H}`, role: 'img', 'aria-label': 'Forecasts by stage' },
    ticks.map((t) => [
      s('line', { class: 'gridline', x1: x(t), x2: x(t), y1: m.t, y2: H - m.b }),
      s('text', { class: 'axis', x: x(t), y: H - m.b + 16, 'text-anchor': 'middle' }, fmt(t))]),
    unit ? s('text', { class: 'axis', x: W - m.r, y: H - 2, 'text-anchor': 'end' }, unit) : null,
    rows.map((r, i) => {
      const c = color(r, i); const y = yc(i);
      const g = [s('text', { x: m.l - 8, y: y + 4, 'text-anchor': 'end', 'font-weight': r.kind === 'consensus' ? 600 : null }, r.label)];
      if (binary) {
        if (isNum(r.from) && isNum(r.value) && Math.abs(x(r.from) - x(r.value)) > 2) {
          g.push(s('line', { x1: x(r.from), x2: x(r.value), y1: y, y2: y, stroke: c, 'stroke-width': 1.5, 'stroke-opacity': 0.6 }));
          g.push(s('circle', { cx: x(r.from), cy: y, r: 3.5, fill: 'none', stroke: c, 'stroke-width': 1.5 }, s('title', {}, `forecast ${pct(r.from)}`)));
        }
        if (isNum(r.value)) {
          g.push(s('circle', { cx: x(r.value), cy: y, r: 5.5, fill: c }, s('title', {}, `${r.label}: ${pct(r.value)}`)));
          g.push(s('text', { x: x(r.value) + (r.value > 0.85 ? -10 : 10), y: y + 4, 'text-anchor': r.value > 0.85 ? 'end' : 'start', class: 'axis' }, pct(r.value)));
        }
      } else {
        if (r.from && r.from['50'] != null) {
          g.push(s('line', { x1: x(r.from['10']), x2: x(r.from['90']), y1: y - 7, y2: y - 7, stroke: c, 'stroke-width': 1, 'stroke-opacity': 0.5, 'stroke-dasharray': '3 2' }, s('title', {}, `forecast P10–P90 ${fmt(r.from['10'])}–${fmt(r.from['90'])}, P50 ${fmt(r.from['50'])}`)));
          g.push(s('circle', { cx: x(r.from['50']), cy: y - 7, r: 2.5, fill: 'none', stroke: c }));
        }
        const v = r.value;
        if (v && v['50'] != null) {
          g.push(s('line', { x1: x(v['5']), x2: x(v['95']), y1: y, y2: y, stroke: c, 'stroke-width': 1.5 }));
          g.push(s('rect', { x: x(v['20']), y: y - 5, width: Math.max(1, x(v['80']) - x(v['20'])), height: 10, fill: c, 'fill-opacity': 0.35, stroke: c }));
          g.push(s('line', { x1: x(v['50']), x2: x(v['50']), y1: y - 7, y2: y + 7, stroke: c, 'stroke-width': 2.5 }));
          g.push(s('title', {}, PCTS.map((k) => `P${k}: ${fmt(v[k])}`).join('\n')));
        }
      }
      return s('g', {}, g);
    }),
    outcomeMarker(outcome, binary, x, m, H));
  return h('div', { class: 'chart' }, svg,
    h('div', { class: 'legend muted' }, binary
      ? 'open dot = first forecast, filled = revision · dashed line = resolution'
      : 'dashed = first forecast P10–P90 · solid = P5–P95, box = P20–P80, tick = P50 · dashed vertical = resolution'));
}

function outcomeMarker(outcome, binary, x, m, H) {
  if (!isNum(outcome)) return null;
  const xo = x(outcome);
  return s('g', {},
    s('line', { x1: xo, x2: xo, y1: m.t, y2: H - m.b, stroke: 'var(--good)', 'stroke-width': 2, 'stroke-dasharray': '5 3' }),
    s('text', { x: xo + (binary && outcome === 1 ? -4 : 4), y: m.t + 10, fill: 'var(--good)', 'text-anchor': binary && outcome === 1 ? 'end' : 'start' },
      binary ? `resolved ${outcome === 1 ? 'Yes' : 'No'}` : `resolved ${num(outcome)}`));
}

function niceTicks(min, max, n) {
  const span = max - min;
  const step0 = span / n;
  const mag = 10 ** Math.floor(Math.log10(step0));
  const step = [1, 2, 2.5, 5, 10].map((f) => f * mag).find((st) => span / st <= n) || 10 * mag;
  const ticks = [];
  for (let t = Math.ceil(min / step) * step; t <= max + 1e-9; t += step) ticks.push(+t.toPrecision(12));
  return ticks;
}

// Stacked horizontal bars, one per stage, one color per option.
function mcChart(rows, outcome, question) {
  const options = (question && question.options) || [...new Set(rows.flatMap((r) => Object.keys(r.value || {})))];
  const W = 760; const rowH = 26; const m = { l: 150, r: 20, t: 8, b: 24 };
  const H = m.t + m.b + rows.length * rowH;
  const x = (v) => m.l + v * (W - m.l - m.r);
  const optColor = (i) => COLORS[i % COLORS.length];
  const svg = s('svg', { viewBox: `0 0 ${W} ${H}`, role: 'img', 'aria-label': 'Option probabilities by stage' },
    [0, 0.25, 0.5, 0.75, 1].map((t) => [
      s('line', { class: 'gridline', x1: x(t), x2: x(t), y1: m.t, y2: H - m.b }),
      s('text', { class: 'axis', x: x(t), y: H - m.b + 16, 'text-anchor': 'middle' }, pct(t, 0))]),
    rows.map((r, i) => {
      const y = m.t + i * rowH + 4;
      let acc = 0;
      const g = [s('text', { x: m.l - 8, y: y + 13, 'text-anchor': 'end', 'font-weight': r.kind === 'consensus' ? 600 : null }, r.label)];
      options.forEach((opt, j) => {
        const p = r.value && r.value[opt];
        if (!isNum(p)) return;
        g.push(s('rect', { x: x(acc), y, width: Math.max(0, x(acc + p) - x(acc)), height: rowH - 8, fill: optColor(j),
          stroke: 'var(--surface)', 'stroke-width': 1 }, s('title', {}, `${r.label} — ${opt}: ${pct(p)}`)));
        if (p >= 0.08) g.push(s('text', { x: x(acc + p / 2), y: y + 13, 'text-anchor': 'middle', fill: '#fff', 'font-size': 10 }, pct(p, 0)));
        acc += p;
      });
      return s('g', {}, g);
    }));
  return h('div', { class: 'chart' }, svg,
    h('div', { class: 'legend' }, options.map((opt, j) => h('span', { class: opt === outcome ? 'good' : '' },
      h('span', { class: 'sw', style: `background:${optColor(j)}` }), opt, opt === outcome ? ' ✓ resolved' : ''))));
}

// How far a forecaster moved between forecast and revision.
function shift(type, a, b) {
  if (a == null || b == null) return null;
  if (type === 'binary') return `${b >= a ? '+' : ''}${((b - a) * 100).toFixed(1)} pp`;
  if (type === 'multiple_choice') {
    const keys = new Set([...Object.keys(a), ...Object.keys(b)]);
    const tv = [...keys].reduce((acc, k) => acc + Math.abs((b[k] || 0) - (a[k] || 0)), 0) / 2;
    return `${(tv * 100).toFixed(1)} pp moved`;
  }
  if (a['50'] == null || b['50'] == null) return null;
  const d = b['50'] - a['50'];
  return `P50 ${d >= 0 ? '+' : ''}${num(d)}`;
}

function movementTable(type, lt) {
  const providers = [...new Set([...Object.keys(lt.stages.forecast || {}), ...Object.keys(lt.stages.revision || {})])];
  if (!providers.length) return null;
  return h('div', {},
    h('h2', {}, 'Forecast → revision'),
    h('div', { class: 'scroll' }, h('table', {},
      h('thead', {}, h('tr', {}, ['Forecaster', 'Model', 'Forecast', 'Revision', 'Change'].map((l) => h('th', {}, l)))),
      h('tbody', {}, providers.map((p) => {
        const f = lt.stages.forecast[p]; const r = lt.stages.revision[p];
        return h('tr', {},
          h('td', {}, p),
          h('td', { class: 'mono small' }, (r || f).model || '–'),
          h('td', { class: 'mono small' }, valueText(type, f && f.value)),
          h('td', { class: 'mono small' }, valueText(type, r && r.value)),
          h('td', { class: 'mono small' }, shift(type, f && f.value, r && r.value) || '–'));
      })))));
}

function comparisonTable(type, lt, res) {
  const cons = lt.stages.consensus && lt.stages.consensus.value;
  const rows = [
    ['Consensus (submitted)', cons],
    ['Pooled revisions (mechanical baseline)', lt.baseline && lt.baseline.value],
    ['Community at forecast time', lt.community && lt.community.value],
    ['Final forecast on Metaculus', res && res.my_forecast]
  ];
  return h('div', {},
    h('h2', {}, 'Consensus vs. baseline and community'),
    h('div', { class: 'scroll' }, h('table', {},
      h('thead', {}, h('tr', {}, ['', 'Value', 'Consensus minus this'].map((l) => h('th', {}, l)))),
      h('tbody', {}, rows.map(([label, v], i) => h('tr', {},
        h('td', {}, label),
        h('td', { class: 'mono small' }, v == null ? (i === 2 ? 'hidden from the bot' : '–') : valueText(type, v)),
        h('td', { class: 'mono small' }, i === 0 || v == null ? '' : shift(type, v, cons) || '–')))))),
    lt.baseline && lt.baseline.text ? h('details', { class: 'inner' }, h('summary', {}, 'Baseline as shown to consensus'), h('pre', { class: 'text' }, lt.baseline.text)) : null);
}

function stageDetails(name, type, e, open = false) {
  if (!e) return null;
  const tokens = isNum(e.prompt_tokens) ? `${e.prompt_tokens.toLocaleString()} → ${(e.completion_tokens || 0).toLocaleString()} tok` : null;
  return h('details', { class: 'stage', open },
    h('summary', {},
      h('span', { class: 'name' }, name),
      e.value !== undefined ? h('span', { class: 'val mono' }, valueText(type, e.value)) : null,
      h('span', { class: 'muted small' }, [e.model, e.host && `via ${e.host}`, money(e.cost), tokens,
        e.prompt_version && `prompt ${e.prompt_version.slice(0, 8)}`].filter(Boolean).join(' · '))),
    h('div', { class: 'stage-body' },
      e.reasoning ? h('details', { class: 'inner' }, h('summary', {}, 'Model reasoning'), h('pre', { class: 'text' }, e.reasoning)) : null,
      h('pre', { class: 'text' }, e.content || '(empty)')));
}

function timeline(type, lt) {
  const st = lt.stages;
  const news = lt.news;
  return h('div', {},
    h('div', { class: 'timeline-step' }, '1 · News'),
    news ? h('details', { class: 'stage' },
      h('summary', {}, h('span', { class: 'name' }, 'News'), h('span', { class: 'muted small' }, `${(news.articles || []).length} article${(news.articles || []).length === 1 ? '' : 's'}`)),
      h('div', { class: 'stage-body' },
        news.summary ? h('pre', { class: 'text' }, news.summary) : h('p', { class: 'muted' }, 'No summary.'),
        h('ul', { class: 'articles' }, (news.articles || []).map((a) => h('li', {},
          a.url ? h('a', { href: a.url, target: '_blank', rel: 'noopener noreferrer' }, a.title || a.url) : (a.title || '–'),
          h('div', { class: 'muted small' }, [a.source, a.pub_date, a.block].filter(Boolean).join(' · '))))))) : h('p', { class: 'muted' }, 'No news.'),
    h('div', { class: 'timeline-step' }, '2 · Research'),
    lt.research ? stageDetails('Research', type, { ...lt.research, value: undefined }) : h('p', { class: 'muted' }, 'No research.'),
    h('div', { class: 'timeline-step' }, '3 · Forecasts'),
    Object.entries(st.forecast || {}).map(([p, e]) => stageDetails(p, type, e)),
    h('div', { class: 'timeline-step' }, '4 · Revisions'),
    Object.entries(st.revision || {}).map(([p, e]) => stageDetails(p, type, e)),
    h('div', { class: 'timeline-step' }, '5 · Consensus'),
    stageDetails('Consensus', type, st.consensus),
    lt.submission && lt.submission.comment
      ? h('details', { class: 'stage' }, h('summary', {}, h('span', { class: 'name' }, 'Submitted comment')),
        h('div', { class: 'stage-body' }, h('pre', { class: 'text' }, lt.submission.comment)))
      : null);
}

function questionBlock(q) {
  const parts = [['Description', q.description], ['Resolution criteria', q.resolution_criteria], ['Fine print', q.fine_print]]
    .filter(([, t]) => t);
  if (!parts.length) return null;
  return h('div', {},
    h('h2', {}, 'Question'),
    parts.map(([label, text]) => h('details', { class: 'stage' }, h('summary', {}, h('span', { class: 'name' }, label)),
      h('div', { class: 'stage-body' }, h('pre', { class: 'text' }, text)))));
}

function runsTable(type, runs) {
  return h('div', { class: 'scroll' }, h('table', {},
    h('thead', {}, h('tr', {}, ['Recorded', 'Status', 'Consensus', 'Cost', 'Prompt', 'Run', 'Failure'].map((l) => h('th', {}, l)))),
    h('tbody', {}, [...runs].reverse().map((r) => h('tr', {},
      h('td', { class: 'small' }, date(r.recorded_at)),
      h('td', {}, statusBadge(r.status)),
      h('td', { class: 'mono small' }, valueText(type, r.consensus)),
      h('td', { class: 'num' }, money(r.cost)),
      h('td', { class: 'mono small' }, (r.prompt_version || '–').slice(0, 8)),
      h('td', { class: 'small' }, runLink(r.run) || '–'),
      h('td', { class: 'small bad' }, [r.failed_stages && r.failed_stages.join(', '), r.error].filter(Boolean).join(': ')))))));
}

// ---------- routing ----------

async function route() {
  const m = location.hash.match(/^#\/post\/([^/?#]+)/);
  try {
    if (m) await renderPost(decodeURIComponent(m[1]));
    else await renderIndex();
  } catch (e) {
    app.replaceChildren(h('p', { class: 'bad' }, `Failed to load: ${e.message}`),
      location.protocol === 'file:'
        ? h('p', {}, 'The data is loaded with fetch(), which browsers block over file://. Serve the folder instead: ',
          h('code', {}, 'ruby -run -e httpd tmp/site'))
        : null);
  }
}

setTheme();
window.addEventListener('hashchange', route);
route();
