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

const filters = { q: '', type: '', tournament: '', prompt_version: '', resolution: '', repairs: '', sort: 'latest_recorded_at', dir: -1 };

// Stages of a post's latest run that recorded repairs, and how many had any.
// null when the run predates repair recording (run record schema 1).
function repairCounts(p) {
  if (!p.repairs) return null;
  const lists = Object.values(p.repairs);
  return { n: lists.length, repaired: lists.filter((l) => l.length).length };
}

const REPAIR_FILTERS = { 'has repairs': (c) => c && c.repaired > 0, 'no repairs': (c) => c && c.repaired === 0, 'not recorded': (c) => !c };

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
    (!filters.resolution || (filters.resolution === 'unresolved' ? !p.resolution_status : p.resolution_status === filters.resolution)) &&
    (!filters.repairs || REPAIR_FILTERS[filters.repairs](repairCounts(p))));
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
      select('resolution', 'resolutions', ['resolved', 'unresolved', 'annulled', 'ambiguous']),
      select('repairs', 'parser repairs', Object.keys(REPAIR_FILTERS))),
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
    repairTable(posts),
    h('h2', {}, 'Calibration (binary, resolved)'),
    calibration(posts.filter((p) => p.type === 'binary' && p.resolution_status === 'resolved' && isNum(p.submitted) && p.outcome != null)));
}

const sum = (xs) => xs.filter(isNum).reduce((a, b) => a + b, 0);

function tile(label, value, cls = '') {
  return h('div', { class: 'tile' }, h('div', { class: 'label' }, label), h('div', { class: `value ${cls}` }, value));
}

const COLUMNS = [
  { key: 'title', label: 'Question' },
  { key: 'type', label: 'Type' },
  { key: 'submitted', label: 'Submitted', sortValue: (p) => (p.type === 'binary' ? p.submitted : null) },
  { key: 'resolution_label', label: 'Resolution', sortValue: (p) => p.resolution_status || '' },
  { key: 'spot_peer_score', label: 'Peer', num: true },
  { key: 'spot_baseline_score', label: 'Baseline', num: true },
  { key: 'cost', label: 'Cost', num: true },
  { key: 'runs', label: 'Runs', num: true },
  { key: 'repairs', label: 'Repairs', num: true, sortValue: (p) => { const c = repairCounts(p); return c && c.repaired; } },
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
    h('td', { class: 'mono small' }, valueText(p.type, p.submitted)),
    h('td', {}, p.resolution_status && p.resolution_status !== 'resolved'
      ? statusBadge(p.resolution_status)
      : outcomeText(p.type, p.outcome, p.resolution_label)),
    h('td', { class: `num ${isNum(p.spot_peer_score) ? (p.spot_peer_score >= 0 ? 'good' : 'bad') : ''}` }, score(p.spot_peer_score)),
    h('td', { class: 'num' }, score(p.spot_baseline_score)),
    h('td', { class: 'num' }, money(p.cost)),
    h('td', { class: 'num' }, p.runs, p.failed_runs ? h('span', { class: 'bad small' }, ` (${p.failed_runs}✗)`) : null),
    h('td', { class: 'num' }, repairCell(p)),
    h('td', { class: 'mono small' }, (p.prompt_version || '–').slice(0, 8)),
    h('td', { class: 'small' }, date(p.latest_recorded_at))));
  return h('div', { class: 'scroll' }, h('table', {}, h('thead', {}, head), h('tbody', {}, rows)));
}

function repairCell(p) {
  const c = repairCounts(p);
  if (!c) return h('span', { class: 'muted', title: 'not recorded (run record schema 1)' }, '–');
  if (!c.repaired) return h('span', { class: 'muted' }, '0');
  const kinds = Object.entries(p.repairs).filter(([, l]) => l.length).map(([label, l]) => `${label}: ${l.join(', ')}`);
  return h('span', { class: 'warn', title: kinds.join('\n') }, c.repaired);
}

// Share of stage outputs the parser had to repair, per forecaster and stage,
// over the latest run of each post that recorded repairs. Feeds the
// decision on stricter output formats (#120); scores.rb has repaired vs clean scores.
function repairTable(posts) {
  const stats = new Map();
  let runs = 0;
  for (const p of posts) {
    if (!p.repairs) continue;
    runs += 1;
    for (const [label, kinds] of Object.entries(p.repairs)) {
      const [stage, provider] = label.includes(':') ? label.split(':') : [label, '(consensus)'];
      if (!stats.has(provider)) stats.set(provider, {});
      const st = stats.get(provider);
      st[stage] = st[stage] || { n: 0, repaired: 0, kinds: {} };
      st[stage].n += 1;
      if (kinds.length) st[stage].repaired += 1;
      for (const k of kinds) st[stage].kinds[k] = (st[stage].kinds[k] || 0) + 1;
    }
  }
  const head = h('h2', {}, 'Parser repairs');
  if (!runs) return h('div', {}, head, h('p', { class: 'muted' }, 'No run in view recorded repairs (they are recorded from run record schema 2).'));
  const cell = (st) => {
    if (!st) return h('td', { class: 'num muted' }, '–');
    const rate = st.repaired / st.n;
    return h('td', { class: `num ${st.repaired ? 'warn' : ''}`, title: Object.entries(st.kinds).map(([k, n]) => `${k}: ${n}`).join('\n') || null },
      `${st.repaired}/${st.n} (${(rate * 100).toFixed(0)}%)`);
  };
  const allKinds = (st) => Object.values(st).flatMap((x) => Object.entries(x.kinds));
  return h('div', {}, head,
    h('p', { class: 'muted small' }, `Stage outputs the parser had to fix, in the latest run of ${runs} post${runs === 1 ? '' : 's'}. `,
      'Hover a cell for the kinds; ', h('code', {}, 'ruby scores.rb'), ' compares scores of repaired and clean outputs.'),
    h('div', { class: 'scroll' }, h('table', {},
      h('thead', {}, h('tr', {}, ['Forecaster', 'Forecast', 'Revision', 'Consensus', 'Kinds'].map((l, i) => h('th', { class: i && i < 4 ? 'num' : '' }, l)))),
      h('tbody', {}, [...stats.entries()].sort((a, b) => (a[0] < b[0] ? -1 : 1)).map(([provider, st]) => {
        const kinds = {};
        for (const [k, n] of allKinds(st)) kinds[k] = (kinds[k] || 0) + n;
        return h('tr', {},
          h('td', {}, provider),
          cell(st.forecast), cell(st.revision), cell(st.consensus),
          h('td', { class: 'mono small' }, Object.entries(kinds).map(([k, n]) => `${k} ×${n}`).join(', ') || '–'));
      })))));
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

// Reliability plot: submitted probability binned in tenths vs. observed frequency.
function calibration(posts) {
  if (!posts.length) return h('p', { class: 'muted' }, 'No resolved binary questions yet.');
  const bins = Array.from({ length: 10 }, () => []);
  for (const p of posts) bins[Math.min(9, Math.floor(p.submitted * 10))].push(p);
  const W = 360; const H = 300; const m = { l: 40, r: 12, t: 10, b: 36 };
  const x = (v) => m.l + v * (W - m.l - m.r);
  const y = (v) => H - m.b - v * (H - m.t - m.b);
  const maxN = Math.max(...bins.map((b) => b.length));
  const ticks = [0, 0.25, 0.5, 0.75, 1];
  const brier = mean(posts.map((p) => (p.submitted - p.outcome) ** 2));
  const svg = s('svg', { viewBox: `0 0 ${W} ${H}`, role: 'img', 'aria-label': 'Calibration plot', style: 'max-width:420px' },
    ticks.map((t) => [
      s('line', { class: 'gridline', x1: x(t), x2: x(t), y1: y(0), y2: y(1) }),
      s('line', { class: 'gridline', x1: x(0), x2: x(1), y1: y(t), y2: y(t) }),
      s('g', { class: 'axis' },
        s('text', { x: x(t), y: H - m.b + 14, 'text-anchor': 'middle' }, `${t * 100}%`),
        s('text', { x: m.l - 6, y: y(t) + 4, 'text-anchor': 'end' }, `${t * 100}%`))]),
    s('line', { x1: x(0), y1: y(0), x2: x(1), y2: y(1), stroke: 'var(--muted)', 'stroke-dasharray': '4 3' }),
    s('text', { x: x(0.5), y: H - 4, 'text-anchor': 'middle', class: 'axis' }, 'submitted probability'),
    bins.map((b) => {
      if (!b.length) return null;
      const px = mean(b.map((p) => p.submitted)); const py = mean(b.map((p) => p.outcome));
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
  systemPrompts = (lt && lt.system_prompts) || {};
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
  parts.push(h('h2', {}, 'Run history'), runsTable(type, runs), promptDiff(runs, data.prompt_texts || {}));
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
    rows.push({ label: p, value: r ? r.value : f && f.value, from: r && f ? f.value : null,
      repairs: [...repairList(f, 'forecast'), ...repairList(r, 'revision')] });
  }
  if (lt.baseline && lt.baseline.value != null) rows.push({ label: 'pooled revisions', value: lt.baseline.value, kind: 'pool' });
  if (lt.stages.consensus) rows.push({ label: 'consensus', value: lt.stages.consensus.value, kind: 'consensus', repairs: repairList(lt.stages.consensus) });
  if (lt.community) rows.push({ label: `community (${lt.community.forecaster_count ?? '?'})`, value: lt.community.value, kind: 'community' });
  if (res && res.my_forecast != null) rows.push({ label: 'final on Metaculus', value: res.my_forecast, kind: 'final' });
  return rows;
}

// A stage's repairs as readable lines, prefixed with the stage name when given.
function repairList(e, prefix) {
  return ((e && e.repairs) || []).map((r) => `${prefix ? `${prefix}: ` : ''}${repairText(r)}`);
}

function repairText(r) {
  const d = r.detail;
  const detail = d == null ? '' : typeof d === 'object' ? JSON.stringify(d) : String(d);
  return `${(REPAIR_LABELS[r.kind] || r.kind)}${detail ? ` (${detail})` : ''}`;
}

const REPAIR_LABELS = {
  probability_clamped: 'probability clamped',
  percent_inferred: 'bare number read as a percentage',
  missing_percentiles: 'percentiles missing',
  monotonic_enforced: 'percentiles: monotonicity enforced',
  probabilities_sum: 'probabilities don’t sum to 100%'
};

// A chart row's label, flagged when the parser repaired a value it shows.
function rowLabel(r, y, x) {
  const repaired = r.repairs && r.repairs.length;
  return s('text', { x, y, 'text-anchor': 'end', 'font-weight': r.kind === 'consensus' ? 600 : null },
    repaired ? s('tspan', { class: 'repair-flag' }, '⚑ ') : null, r.label,
    repaired ? s('title', {}, `Parser repairs:\n${r.repairs.join('\n')}`) : null);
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
      const g = [rowLabel(r, y + 4, m.l - 8)];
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
    h('div', { class: 'legend muted' }, (binary
      ? 'open dot = first forecast, filled = revision · dashed line = resolution'
      : 'dashed = first forecast P10–P90 · solid = P5–P95, box = P20–P80, tick = P50 · dashed vertical = resolution') +
      (rows.some((r) => r.repairs && r.repairs.length) ? ' · ⚑ = parser repaired the value' : '')));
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
      const g = [rowLabel(r, y + 13, m.l - 8)];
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
      h('span', { class: 'sw', style: `background:${optColor(j)}` }), opt, opt === outcome ? ' ✓ resolved' : '')),
      rows.some((r) => r.repairs && r.repairs.length) ? h('span', { class: 'muted' }, '⚑ = parser repaired the value') : null));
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
    [lt.submitted_from === 'pool' ? 'Consensus (not submitted)' : 'Consensus (submitted)', cons],
    [lt.submitted_from === 'pool' ? 'Pooled revisions (submitted)' : 'Pooled revisions (mechanical baseline)', lt.baseline && lt.baseline.value],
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

// The latest run's system prompt texts by sha, set when a post is rendered.
let systemPrompts = {};

function stageDetails(name, type, e, open = false, id = null) {
  if (!e) return null;
  const tokens = isNum(e.prompt_tokens) ? `${e.prompt_tokens.toLocaleString()} → ${(e.completion_tokens || 0).toLocaleString()} tok` : null;
  const repairs = repairList(e);
  return h('details', { class: 'stage', open, id },
    h('summary', {},
      h('span', { class: 'name' }, name),
      e.value !== undefined ? h('span', { class: 'val mono' }, valueText(type, e.value)) : null,
      repairs.length ? h('span', { class: 'badge warn', title: repairs.join('\n') }, `${repairs.length} repair${repairs.length === 1 ? '' : 's'}`) : null,
      h('span', { class: 'muted small' }, [e.model, e.host && `via ${e.host}`, money(e.cost), tokens,
        e.prompt_version && `prompt ${e.prompt_version.slice(0, 8)}`].filter(Boolean).join(' · '))),
    h('div', { class: 'stage-body' },
      repairs.length ? h('div', { class: 'repairs' }, h('b', {}, 'Parser repairs: '),
        h('ul', {}, repairs.map((r) => h('li', { class: 'mono small' }, r)))) : null,
      promptBlock(e.prompt),
      e.reasoning ? h('details', { class: 'inner' }, h('summary', {}, 'Model reasoning'), h('pre', { class: 'text' }, e.reasoning)) : null,
      h('div', { class: 'label muted small' }, 'Response'),
      h('pre', { class: 'text' }, e.content || '(empty)')));
}

// What the model was asked: system prompt, messages and request parameters
// (run record schema 2). Older stages say the prompt wasn't recorded.
function promptBlock(prompt) {
  if (!prompt) return h('p', { class: 'muted small' }, 'Prompt not recorded (run record schema 1, or a stage cached before prompts were recorded).');
  const sha = prompt.system_prompt_sha;
  const system = sha && systemPrompts[sha];
  const req = prompt.request || {};
  const params = Object.entries(req).filter(([k]) => k !== 'model')
    .map(([k, v]) => `${k}=${typeof v === 'object' ? JSON.stringify(v) : v}`);
  return h('details', { class: 'inner' },
    h('summary', {}, 'Prompt', params.length || req.model
      ? h('span', { class: 'mono small' }, ` · ${[req.model, ...params].filter(Boolean).join(' · ')}`) : null),
    h('div', { class: 'label muted small' }, 'System', sha ? h('span', { class: 'mono' }, ` ${sha.slice(0, 12)}`) : null),
    system ? h('pre', { class: 'text' }, system)
      : h('p', { class: 'muted small' }, sha ? `The text of system prompt ${sha} isn’t in this run record.` : 'No system prompt recorded.'),
    (prompt.messages || []).map((m) => [
      h('div', { class: 'label muted small' }, m.role || 'message'),
      h('pre', { class: 'text' }, messageContent(m))]));
}

const RESEARCH_MARKER = '[[research brief: see the Research stage]]';

// Message text with the elided research brief as a link to the Research stage.
function messageContent(m) {
  if (!m.research_elided) return m.content;
  return m.content.split(RESEARCH_MARKER).flatMap((part, i) => (i ? [h('a', {
    href: '#', class: 'research-ref',
    onclick: (ev) => {
      ev.preventDefault();
      const el = document.getElementById('stage-research');
      if (el) { el.open = true; el.scrollIntoView({ behavior: 'smooth', block: 'start' }); }
    }
  }, '[research brief, quoted verbatim: see the Research stage]'), part] : [part]));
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
    lt.research ? stageDetails('Research', type, { ...lt.research, value: undefined }, false, 'stage-research') : h('p', { class: 'muted' }, 'No research.'),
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

// Line diff of one stage's prompt between two runs under different prompt
// versions. The builder writes prompt texts only when there are such runs.
function promptDiff(runs, texts) {
  const withPrompts = runs.map((r, i) => ({ ...r, i })).filter((r) => r.prompts && Object.keys(r.prompts).length);
  if (!Object.keys(texts).length || withPrompts.length < 2) return null;
  const runLabel = (r) => `${date(r.recorded_at)} · prompt ${(r.prompt_version || '–').slice(0, 8)}`;
  const newest = withPrompts[withPrompts.length - 1];
  const older = [...withPrompts].reverse().find((r) => r.prompt_version !== newest.prompt_version) || withPrompts[0];
  const state = { a: older.i, b: newest.i, stage: 'consensus' };
  const out = h('div', {});
  const stages = () => [...new Set([state.a, state.b].flatMap((i) => Object.keys(runs[i].prompts || {})))];
  const runSelect = (key) => h('select', { 'aria-label': key === 'a' ? 'Older run' : 'Newer run', onchange: (e) => { state[key] = +e.target.value; draw(); } },
    withPrompts.map((r) => h('option', { value: r.i, selected: r.i === state[key] }, runLabel(r))));
  const stageSelect = h('select', { 'aria-label': 'Stage', onchange: (e) => { state.stage = e.target.value; draw(); } });
  function draw() {
    const names = stages();
    if (!names.includes(state.stage)) state.stage = names.includes('consensus') ? 'consensus' : names[0];
    stageSelect.replaceChildren(...names.map((n) => h('option', { value: n, selected: n === state.stage }, n)));
    const ka = runs[state.a].prompts[state.stage]; const kb = runs[state.b].prompts[state.stage];
    if (!ka || !kb) { out.replaceChildren(h('p', { class: 'muted' }, 'This stage’s prompt isn’t recorded in both runs.')); return; }
    if (ka === kb) { out.replaceChildren(h('p', { class: 'muted' }, 'Identical prompts.')); return; }
    out.replaceChildren(diffView(texts[ka] || '', texts[kb] || ''));
  }
  draw();
  return h('details', { class: 'stage' },
    h('summary', {}, h('span', { class: 'name' }, 'Compare prompts'), h('span', { class: 'muted small' }, 'line diff of a stage’s prompt between runs')),
    h('div', { class: 'stage-body' },
      h('div', { class: 'filters' }, runSelect('a'), '→', runSelect('b'), stageSelect),
      out));
}

// Plain LCS line diff; unchanged runs longer than 6 lines are collapsed.
function diffView(a, b) {
  const x = a.split('\n'); const y = b.split('\n');
  const n = x.length; const m = y.length;
  const lcs = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
  for (let i = n - 1; i >= 0; i -= 1) for (let j = m - 1; j >= 0; j -= 1) {
    lcs[i][j] = x[i] === y[j] ? lcs[i + 1][j + 1] + 1 : Math.max(lcs[i + 1][j], lcs[i][j + 1]);
  }
  const ops = [];
  let i = 0; let j = 0;
  while (i < n || j < m) {
    if (i < n && j < m && x[i] === y[j]) { ops.push([' ', x[i]]); i += 1; j += 1; }
    else if (j < m && (i >= n || lcs[i][j + 1] >= lcs[i + 1][j])) { ops.push(['+', y[j]]); j += 1; }
    else { ops.push(['-', x[i]]); i += 1; }
  }
  const lines = [];
  for (let k = 0; k < ops.length;) {
    let e = k;
    while (e < ops.length && ops[e][0] === ' ') e += 1;
    if (e - k > 6) {
      lines.push(...ops.slice(k, k + 3), ['…', `${e - k - 6} unchanged lines`], ...ops.slice(e - 3, e));
      k = e;
    } else if (e > k) {
      lines.push(...ops.slice(k, e));
      k = e;
    } else {
      lines.push(ops[k]);
      k += 1;
    }
  }
  const cls = { '+': 'add', '-': 'del', '…': 'muted', ' ': '' };
  return h('pre', { class: 'text diff' }, lines.map(([op, t]) => h('span', { class: cls[op] }, `${op === '…' ? '  ' : `${op} `}${t}\n`)));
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
          h('code', {}, 'rake site'))
        : null);
  }
}

setTheme();
window.addEventListener('hashchange', route);
route();
