const ENGINES = [
  { id: "lj", label: "lj default", color: "#5aa9ff" },
  { id: "lj-rbo", label: "lj RBO", color: "#3fb6c9" },
  { id: "lj-int", label: "lj interp", color: "#a8ccf5" },
  { id: "luajit", label: "LuaJIT", color: "#f0a35e" },
  { id: "luajit-int", label: "LuaJIT interp", color: "#f7d29a" },
  { id: "lua", label: "Lua 5.4", color: "#b58cff" },
];
const ENGINE_BY_ID = new Map(ENGINES.map((e) => [e.id, e]));

const state = {
  run: null,
  cases: [],
  index: [],
  query: "",
  group: "all",
  metric: "time",
  selected: null,
  source: "base",
};

const els = {
  runMeta: document.getElementById("run-meta"),
  search: document.getElementById("search"),
  group: document.getElementById("group"),
  metric: document.getElementById("metric"),
  count: document.getElementById("count"),
  legend: document.getElementById("legend"),
  head: document.getElementById("chart-head"),
  scroll: document.getElementById("chart-scroll"),
  body: document.getElementById("chart-body"),
  empty: document.getElementById("chart-empty"),
  detail: document.getElementById("detail"),
  tooltip: document.getElementById("tooltip"),
};

const CASE_BY_ID = new Map();
const RESULT_BY_KEY = new Map();

const escapeHtml = (value) =>
  String(value === null || value === undefined ? "" : value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");

function dedent(text) {
  const lines = String(text === null || text === undefined ? "" : text)
    .replace(/\r\n?/g, "\n")
    .split("\n");
  while (lines.length && lines[0].trim() === "") lines.shift();
  while (lines.length && lines[lines.length - 1].trim() === "") lines.pop();
  let indent = Infinity;
  for (const line of lines) {
    if (!line.trim()) continue;
    const match = line.match(/^[\t ]*/);
    indent = Math.min(indent, match ? match[0].length : 0);
  }
  if (!Number.isFinite(indent)) indent = 0;
  return lines.map((line) => line.slice(indent)).join("\n");
}

function key(caseId, variant, platform) {
  return `${caseId}\u0000${variant}\u0000${platform}`;
}

function resultFor(caseId, variant, platform) {
  return RESULT_BY_KEY.get(key(caseId, variant, platform)) || null;
}

function usable(row) {
  return (
    row &&
    (row.status === "ok" || row.status === "known-divergence") &&
    row.per_unit !== null &&
    row.per_unit !== undefined
  );
}

function metricValue(row, metric) {
  if (!usable(row)) return null;
  if (metric === "instructions") {
    const value = row.perf && row.perf.instructions_per_unit;
    return typeof value === "number" && Number.isFinite(value) && value >= 0.5 ? value : null;
  }
  const value = typeof row.per_unit === "number" ? row.per_unit * 1e6 : null;
  // A sub-0.05 ns/op reading is below the clock resolution for the calibrated
  // loop lengths used here; it is bad data, not a fast engine.
  return value && value >= 0.05 ? value : null;
}

function trimZeros(value) {
  return String(value).replace(/(\.\d*?)0+$/, "$1").replace(/\.$/, "");
}

function formatTime(ns) {
  if (ns >= 1e6) return `${trimZeros((ns / 1e6).toFixed(2))} ms`;
  if (ns >= 1e3) return `${trimZeros((ns / 1e3).toFixed(2))} µs`;
  if (ns >= 10) return `${trimZeros(ns.toFixed(1))} ns`;
  if (ns >= 1) return `${trimZeros(ns.toFixed(2))} ns`;
  if (ns >= 0.1) return `${trimZeros(ns.toFixed(2))} ns`;
  if (ns >= 0.001) return `${trimZeros((ns * 1000).toFixed(0))} ps`;
  return `${ns.toExponential(1)} ns`;
}

function formatInstructions(value) {
  if (value >= 1e6) return `${trimZeros((value / 1e6).toFixed(2))}M`;
  if (value >= 1e3) return `${trimZeros((value / 1e3).toFixed(2))}k`;
  if (value >= 10) return value.toFixed(0);
  if (value >= 1) return trimZeros(value.toFixed(1));
  return value.toFixed(2);
}

function formatValue(value, metric) {
  return metric === "instructions" ? formatInstructions(value) : formatTime(value);
}

function formatTick(value, metric) {
  return formatValue(value, metric);
}

function engine(id) {
  return ENGINE_BY_ID.get(id) || { id, label: id, color: "#9aa7b8" };
}

function caseWithData() {
  const out = [];
  for (const c of state.cases) {
    if (!c || !Array.isArray(c.variants) || c.group === "smoke") continue;
    const variants = c.variants.filter((v) =>
      ENGINES.some((e) => {
        const row = resultFor(c.id, v.id, e.id);
        return row && (row.status === "ok" || row.status === "known-divergence");
      }),
    );
    if (variants.length) out.push({ ...c, variants });
  }
  return out;
}

function visibleRows() {
  const query = state.query.trim().toLowerCase();
  const rows = [];
  for (const c of caseWithData()) {
    if (state.group !== "all" && c.group !== state.group) continue;
    const caseMatches =
      !query ||
      String(c.id).toLowerCase().includes(query) ||
      String(c.title || "").toLowerCase().includes(query) ||
      String(c.use_case || "").toLowerCase().includes(query);
    const variants = [];
    for (const v of c.variants) {
      const variantMatches =
        caseMatches ||
        String(v.id).toLowerCase().includes(query) ||
        String(v.label || "").toLowerCase().includes(query);
      if (variantMatches) variants.push(v);
    }
    if (variants.length) rows.push({ case: c, variants });
  }
  return rows;
}

function allValues(rows, metric) {
  const values = [];
  for (const group of rows) {
    for (const v of group.variants) {
      for (const e of ENGINES) {
        const value = metricValue(resultFor(group.case.id, v.id, e.id), metric);
        if (value !== null) values.push(value);
      }
    }
  }
  return values;
}

function logDomain(values) {
  if (!values.length) return { min: 1, max: 10, lo: 0, hi: 1 };
  let min = Math.min(...values);
  let max = Math.max(...values);
  if (!(min > 0)) min = max / 10 || 1;
  if (!(max > min)) {
    min = min / 10;
    max = max * 10;
  }
  const lo = Math.floor(Math.log10(min));
  const hi = Math.ceil(Math.log10(max));
  const pad = 0.04;
  return {
    min: 10 ** (lo - pad),
    max: 10 ** (hi + pad),
    lo,
    hi,
  };
}

function ticksFor(domain, metric) {
  let ticks = [];
  for (let i = domain.lo; i <= domain.hi; i += 1) ticks.push(10 ** i);
  if (ticks.length < 3) ticks.push(Math.sqrt(domain.min * domain.max));
  ticks = ticks.filter((v) => v >= domain.min && v <= domain.max);
  if (ticks.length > 7) {
    const keep = [];
    for (let i = 0; i < ticks.length; i += 2) keep.push(ticks[i]);
    if (keep[keep.length - 1] !== ticks[ticks.length - 1]) keep.push(ticks[ticks.length - 1]);
    ticks = keep;
  }
  return ticks;
}

function position(value, domain) {
  const span = Math.log10(domain.max) - Math.log10(domain.min);
  if (!(span > 0)) return 50;
  return Math.max(0.4, Math.min(99.6, ((Math.log10(value) - Math.log10(domain.min)) / span) * 100));
}

function renderLegend() {
  els.legend.innerHTML = ENGINES.map(
    (e) => `<li><span class="swatch" style="background:${e.color}"></span>${escapeHtml(e.label)}</li>`,
  ).join("");
}

function renderChartHead(ticks, domain, metric) {
  const tickHtml = ticks
    .map((value) => {
      const pct = position(value, domain);
      return `<span class="tick" style="left:${pct.toFixed(3)}%">${escapeHtml(formatTick(value, metric))}</span>`;
    })
    .join("");
  els.head.innerHTML = `<div class="spacer"></div><div class="ticks">${tickHtml}</div>`;
}

function tooltipFor(row, value, metric, fastest) {
  const label = engine(row.platform).label;
  const ratio = fastest && value > 0 ? value / fastest : 1;
  const units = metric === "instructions" ? "instr / op" : "/ op";
  const ratioText = ratio <= 1.0001 ? "fastest" : `${ratio.toFixed(2)}× fastest`;
  const status = row.status === "known-divergence" ? " · known divergence" : "";
  return `<strong>${escapeHtml(label)}</strong><br><span class="muted">${escapeHtml(formatValue(value, metric))} ${units} · ${ratioText}${status}</span>`;
}

function showTooltip(event, html) {
  els.tooltip.innerHTML = html;
  els.tooltip.hidden = false;
  const pad = 14;
  const width = els.tooltip.offsetWidth;
  const height = els.tooltip.offsetHeight;
  let x = event.clientX + pad;
  let y = event.clientY + pad;
  if (x + width > window.innerWidth - 8) x = event.clientX - width - pad;
  if (y + height > window.innerHeight - 8) y = event.clientY - height - pad;
  els.tooltip.style.left = `${Math.max(8, x)}px`;
  els.tooltip.style.top = `${Math.max(8, y)}px`;
}

function hideTooltip() {
  els.tooltip.hidden = true;
}

function renderChart() {
  const rows = visibleRows();
  const values = allValues(rows, state.metric);
  const domain = logDomain(values);
  const ticks = ticksFor(domain, state.metric);
  let variants = 0;
  for (const group of rows) variants += group.variants.length;
  els.count.textContent = `${variants} variant${variants === 1 ? "" : "s"} · ${rows.length} case${rows.length === 1 ? "" : "s"}`;
  renderChartHead(ticks, domain, state.metric);

  if (!rows.length || !values.length) {
    els.body.innerHTML = "";
    els.empty.hidden = false;
    els.empty.textContent = state.run
      ? "No successful measurements match these filters."
      : "No benchmark run loaded. Run `just bench` and reload this page.";
    return;
  }
  els.empty.hidden = true;

  const grid = ticks
    .map((value) => `<span class="grid-line" style="left:${position(value, domain).toFixed(3)}%"></span>`)
    .join("");
  const parts = [`<div class="grid" aria-hidden="true">${grid}</div>`];

  for (const group of rows) {
    const c = group.case;
    parts.push(
      `<div class="case-header"><span class="case-title">${escapeHtml(c.title || c.id)}</span>` +
        `<span class="case-id">${escapeHtml(c.id)}</span>` +
        (c.group ? `<span class="case-group">${escapeHtml(c.group)}</span>` : "") +
        `</div>`,
    );
    for (const v of group.variants) {
      const selected =
        state.selected && state.selected.caseId === c.id && state.selected.variantId === v.id;
      const row = [`<button type="button" class="bench-row${selected ? " is-selected" : ""}"` +
        ` data-case="${escapeHtml(c.id)}" data-variant="${escapeHtml(v.id)}"` +
        ` aria-label="${escapeHtml(c.title || c.id)}: ${escapeHtml(v.label || v.id)}">`];
      row.push(
        `<span class="row-label" title="${escapeHtml(v.label || v.id)}">` +
          `<span class="variant">${escapeHtml(v.label || v.id)}</span>` +
          `<span class="variant-id">${escapeHtml(v.id)}</span></span><span class="track">`,
      );
      const valuesHere = [];
      for (const e of ENGINES) {
        const result = resultFor(c.id, v.id, e.id);
        const value = metricValue(result, state.metric);
        if (value !== null) valuesHere.push({ row: result, value });
      }
      const fastest = valuesHere.length ? Math.min(...valuesHere.map((x) => x.value)) : null;
      for (const e of ENGINES) {
        const result = resultFor(c.id, v.id, e.id);
        const value = metricValue(result, state.metric);
        if (value === null) continue;
        const pct = position(value, domain);
        const known = result.status === "known-divergence" ? " is-known" : "";
        row.push(
          `<span class="dot${known}" style="left:${pct.toFixed(3)}%;background:${e.color}"` +
            ` data-tip="${escapeHtml(tooltipFor(result, value, state.metric, fastest))}"` +
            ` data-engine="${escapeHtml(e.id)}"></span>`,
        );
      }
      row.push("</span></button>");
      parts.push(row.join(""));
    }
  }
  els.body.innerHTML = parts.join("");
}

function overrideFor(caseRecord, variant, platformId) {
  const exact = (variant.platforms && variant.platforms[platformId]) ||
    (caseRecord.platforms && caseRecord.platforms[platformId]);
  if (exact) return exact;
  if (platformId === "lj-rbo" || platformId === "lj-int") {
    return (variant.platforms && variant.platforms.lj) || (caseRecord.platforms && caseRecord.platforms.lj);
  }
  if (platformId === "luajit-int") {
    return (variant.platforms && variant.platforms.luajit) ||
      (caseRecord.platforms && caseRecord.platforms.luajit);
  }
  return null;
}

function sourceFor(caseRecord, variant, source) {
  if (source === "base") {
    return {
      setup: variant.setup !== undefined ? variant.setup : caseRecord.setup || "",
      code: variant.code || "",
    };
  }
  const over = overrideFor(caseRecord, variant, source);
  if (!over) {
    return {
      setup: variant.setup !== undefined ? variant.setup : caseRecord.setup || "",
      code: variant.code || "",
    };
  }
  return {
    setup: over.setup !== undefined ? over.setup : (variant.setup !== undefined ? variant.setup : caseRecord.setup || ""),
    code: over.code !== undefined ? over.code : variant.code || "",
  };
}

function sourceTabs(caseRecord, variant) {
  const tabs = [{ id: "base", label: "base" }];
  for (const e of ENGINES) {
    if (overrideFor(caseRecord, variant, e.id)) tabs.push({ id: e.id, label: e.label });
  }
  return tabs;
}

function codePanel(label, text) {
  if (text === undefined || text === null || String(text).trim() === "") return "";
  return `<div class="code-block"><h3>${escapeHtml(label)}</h3><pre><code>${escapeHtml(dedent(text))}</code></pre></div>`;
}

function renderDetail() {
  if (!state.selected) {
    els.detail.hidden = true;
    return;
  }
  const c = CASE_BY_ID.get(state.selected.caseId);
  if (!c) {
    els.detail.hidden = true;
    return;
  }
  const v = (c.variants || []).find((x) => x.id === state.selected.variantId);
  if (!v) {
    els.detail.hidden = true;
    return;
  }
  const rows = ENGINES.map((e) => ({ e, row: resultFor(c.id, v.id, e.id), value: metricValue(resultFor(c.id, v.id, e.id), state.metric) }))
    .filter((x) => x.row && (x.row.status === "ok" || x.row.status === "known-divergence"));
  const fastest = rows.length ? Math.min(...rows.filter((x) => x.value !== null).map((x) => x.value)) : null;
  const values = rows
    .map(({ e, row, value }) => {
      const stat = row.static && row.static.bytecode_ops;
      const meta = [
        value === null ? "no " + (state.metric === "time" ? "time" : "instructions") : null,
        value !== null && fastest ? `${(value / fastest).toFixed(2)}×` : null,
        stat ? `${stat} bytecode ops` : null,
      ].filter(Boolean).join(" · ");
      return `<li><span class="swatch" style="background:${e.color}"></span>` +
        `<span>${escapeHtml(e.label)}</span>` +
        `<strong>${value === null ? "—" : escapeHtml(formatValue(value, state.metric))}</strong>` +
        (meta ? `<span class="meta">${escapeHtml(meta)}</span>` : "") +
        `</li>`;
    })
    .join("");
  const tabs = sourceTabs(c, v);
  if (!tabs.some((t) => t.id === state.source)) state.source = "base";
  const source = sourceFor(c, v, state.source);
  const tabHtml = tabs.length > 1
    ? `<div class="code-tabs" role="group" aria-label="Source variant">` +
      tabs.map((t) => `<button type="button" data-source="${escapeHtml(t.id)}" aria-pressed="${state.source === t.id}">${escapeHtml(t.label)}</button>`).join("") +
      `</div>`
    : "";
  const question = c.question ? `<p class="detail-question">${escapeHtml(c.question)}</p>` : "";
  const useCase = c.use_case ? `<p class="detail-question">${escapeHtml(c.use_case)}</p>` : "";
  els.detail.innerHTML =
    `<div class="detail-head"><h2>${escapeHtml(v.label || v.id)}</h2>` +
    `<span class="detail-id">${escapeHtml(c.id)}</span>` +
    `<button type="button" class="detail-close" data-close>Close</button></div>` +
    question + useCase +
    `<ul class="detail-values">${values || "<li>No successful measurements.</li>"}</ul>` +
    tabHtml +
    codePanel("setup", source.setup) +
    codePanel("measured body", source.code);
  els.detail.hidden = false;
}

function selectRow(caseId, variantId, pushHash = true) {
  const c = CASE_BY_ID.get(caseId);
  if (!c || !(c.variants || []).some((v) => v.id === variantId)) return;
  state.selected = { caseId, variantId };
  state.source = "base";
  if (pushHash) {
    history.replaceState(null, "", `#/case/${encodeURIComponent(caseId)}/${encodeURIComponent(variantId)}`);
  }
  renderChart();
  renderDetail();
  els.detail.scrollIntoView({ block: "nearest" });
}

function clearSelection(pushHash = true) {
  state.selected = null;
  if (pushHash) history.replaceState(null, "", "#/");
  els.detail.hidden = true;
  renderChart();
}

function renderGroupOptions() {
  const groups = [...new Set(caseWithData().map((c) => c.group).filter(Boolean))].sort();
  els.group.innerHTML =
    `<option value="all">all groups</option>` +
    groups.map((g) => `<option value="${escapeHtml(g)}">${escapeHtml(g)}</option>`).join("");
  if (!groups.includes(state.group)) state.group = "all";
  els.group.value = state.group;
}

function renderMeta() {
  const run = state.run;
  if (!run) {
    els.runMeta.textContent = "no run";
    return;
  }
  const platforms = (run.platforms || []).filter((p) => p.status !== "unavailable").length;
  const started = run.started_at ? String(run.started_at).slice(0, 10) : "";
  els.runMeta.textContent = [run.run_id, started, `${platforms} runtimes`].filter(Boolean).join(" · ");
}

function routeFromHash() {
  const match = location.hash.match(/^#\/case\/([^/]+)\/([^/]+)/);
  if (!match) return null;
  return {
    caseId: decodeURIComponent(match[1]),
    variantId: decodeURIComponent(match[2]),
  };
}

async function loadJson(path) {
  const response = await fetch(path, { cache: "no-store" });
  if (!response.ok) throw new Error(`${path}: ${response.status}`);
  return response.json();
}

function attachEvents() {
  els.search.addEventListener("input", () => {
    state.query = els.search.value;
    renderChart();
  });
  els.group.addEventListener("change", () => {
    state.group = els.group.value;
    renderChart();
  });
  els.metric.addEventListener("change", () => {
    state.metric = els.metric.value;
    renderChart();
    renderDetail();
  });
  els.body.addEventListener("click", (event) => {
    const row = event.target.closest(".bench-row");
    if (!row) return;
    selectRow(row.dataset.case, row.dataset.variant);
  });
  els.body.addEventListener("mouseover", (event) => {
    const dot = event.target.closest(".dot");
    if (!dot) return;
    showTooltip(event, dot.dataset.tip || "");
  });
  els.body.addEventListener("mousemove", (event) => {
    if (!els.tooltip.hidden) {
      const dot = event.target.closest(".dot");
      if (dot) showTooltip(event, dot.dataset.tip || "");
    }
  });
  els.body.addEventListener("mouseout", (event) => {
    if (event.target.closest(".dot")) hideTooltip();
  });
  els.detail.addEventListener("click", (event) => {
    if (event.target.closest("[data-close]")) {
      clearSelection();
      return;
    }
    const source = event.target.closest("[data-source]");
    if (!source) return;
    state.source = source.dataset.source;
    renderDetail();
  });
  window.addEventListener("hashchange", () => {
    const route = routeFromHash();
    if (route) {
      state.group = "all";
      els.group.value = "all";
      state.query = "";
      els.search.value = "";
      selectRow(route.caseId, route.variantId, false);
    } else {
      state.selected = null;
      els.detail.hidden = true;
      renderChart();
    }
  });
}

async function main() {
  attachEvents();
  renderLegend();
  try {
    let latest = await loadJson("data/latest.json");
    if (latest && !latest.results && latest.run_id) {
      latest = await loadJson(`data/runs/${encodeURIComponent(latest.run_id)}.json`);
    }
    const catalog = await loadJson("data/cases.json");
    state.run = latest;
    state.cases = Array.isArray(catalog.cases) ? catalog.cases : [];
    for (const c of state.cases) CASE_BY_ID.set(c.id, c);
    for (const row of state.run.results || []) {
      RESULT_BY_KEY.set(key(row.case, row.variant, row.platform), row);
    }
    try {
      const index = await loadJson("data/index.json");
      state.index = Array.isArray(index.runs) ? index.runs : [];
    } catch {
      state.index = [];
    }
    renderMeta();
    renderGroupOptions();
    const route = routeFromHash();
    if (route) {
      state.selected = route;
    }
    renderChart();
    if (state.selected) renderDetail();
  } catch (error) {
    els.empty.hidden = false;
    els.empty.textContent = `Could not load benchmark data: ${error.message}`;
    els.count.textContent = "";
    els.runMeta.textContent = "data unavailable";
  }
}

main();
