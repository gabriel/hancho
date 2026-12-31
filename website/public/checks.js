const byId = id => document.getElementById(id);
const labels = {
  pass: "Passed", mismatch: "Different reply", truncated: "Token limit", empty: "No text",
  memory: "Memory limit", load_error: "Load error", load_crash: "Load crash", generation_error: "Generation error",
};
const gib = bytes => (bytes / 2 ** 30).toFixed(2);
const number = value => value?.toLocaleString("en-US") ?? "—";
const search = byId("check-search");
const method = byId("check-method-filter");
const outcome = byId("check-outcome");
const order = byId("check-order");
const latestOnly = byId("check-latest");
const hardware = byId("check-hardware");
const runPicker = byId("check-run");
const columns = [...document.querySelectorAll("#checks thead th")].map(th => th.textContent);
const params = new URLSearchParams(globalThis.location?.search);
search.value = params.get("model") ?? "";

function element(tag, text) {
  const node = document.createElement(tag);
  node.textContent = text;
  return node;
}

function filesCell(row) {
  const cell = document.createElement("td");
  const details = document.createElement("details");
  details.append(element("summary", row.quantization));
  for (const file of row.files) {
    details.append(element("div", `${file.filename} · ${gib(file.size_bytes)} GiB`));
  }
  const link = element("a", row.model_id);
  link.href = "?run=" + encodeURIComponent(row.runId) + "&model=" + encodeURIComponent(row.model_id) + "#checks";
  const identity = document.createElement("div");
  identity.append(link);
  details.append(identity);
  cell.append(details);
  return cell;
}

function outcomeCell(row) {
  const cell = document.createElement("td");
  const label = labels[row.status];
  let detail = row.answer;
  if (row.crash_signal) detail = `The native host exited with ${row.crash_signal} while loading. No reply or completed measurements were available.`;
  if (row.status === "truncated" && !row.answer) detail = "The model reached the token limit before returning visible text.";
  if (row.resource === "pressure") detail = "Memory pressure prevented loading.";
  if (row.attempted_context_tokens != null) {
    const metal = `Metal needed ${gib(row.required_metal_bytes)} GiB with a ${gib(row.metal_limit_bytes)} GiB budget.`;
    const system = `Unified memory needed ${gib(row.required_system_bytes)} GiB with a ${gib(row.system_limit_bytes)} GiB budget.`;
    const budgets = row.resource === "metal" ? [metal, system] : [system, metal];
    detail = `${budgets.join(" ")} These limits overlap at the attempted ${number(row.attempted_context_tokens)}-token context.`;
  }
  if (detail) {
    const details = document.createElement("details");
    details.append(element("summary", label), element("div", detail));
    cell.append(details);
  } else cell.textContent = label;
  return cell;
}

function resultRow(row) {
  const tr = document.createElement("tr");
  tr.dataset.modelId = row.model_id;
  const name = element("th", row.display_name);
  name.scope = "row";
  name.title = row.model_id;
  const publisher = row.repository.startsWith("library/") ? "Ollama registry" : row.repository.split("/")[0];
  const source = row.load_method === "file" ? " · Open GGUF" : "";
  name.append(element("span", publisher + source + (row.archived ? " · Archived" : "")));
  if (row.attempt) name.append(element("span", row.attempt + " · " + row.tested_at.slice(11, 16) + " UTC"));
  tr.append(name, filesCell(row), outcomeCell(row),
    element("td", row.load_ns == null ? "—" : (row.load_ns / 1e9).toFixed(2)),
    element("td", row.ttft_ns == null ? "—" : number(Math.round(row.ttft_ns / 1e6))),
    element("td", number(row.context_tokens)),
    element("td", row.kv_cache === "q8_0" ? "8-bit" : row.kv_cache === "standard" ? "Standard" : "—"),
    element("td", row.min_available_bytes == null ? "—" : gib(row.min_available_bytes)), element("td", row.peak_pressure ?? "—"));
  for (const [index, cell] of [...tr.children].entries()) cell.dataset.label = columns[index];
  return tr;
}

function showChecks({ schema_version, machine, run, test, results, not_run = [] }, ...rechecks) {
  if (schema_version !== 1 || run.machine_id !== machine.id || run.test_id !== test.id || !results.length) {
    throw new Error("Invalid report");
  }
  if (rechecks.some(batch => batch.schema_version !== schema_version || batch.machine.id !== machine.id ||
      batch.test.id !== test.id || batch.run.machine_id !== machine.id || batch.run.test_id !== test.id ||
      batch.run.hancho_revision !== run.hancho_revision)) {
    throw new Error("Incompatible rechecks");
  }
  const repeats = rechecks.flatMap((batch, index) =>
    batch.results.map(row => ({ ...row, runId: batch.run.id, attempt: "Recheck " + (index + 1) })));
  const retried = new Set(repeats.map(row => row.model_id));
  const trials = [
    ...results.map(row => ({ ...row, runId: run.id, attempt: retried.has(row.model_id) ? "First attempt" : "" })),
    ...repeats,
  ].sort((a, b) => Date.parse(a.tested_at) - Date.parse(b.tested_at));
  const lastById = new Map(trials.map(row => [row.model_id, row]));
  const latest = trials.filter(row => lastById.get(row.model_id) === row);
  latestOnly.disabled = !retried.size;
  latestOnly.checked = false;
  const distinct = rows => new Set(rows.map(row => row.model_id)).size;
  const passed = distinct(trials.filter(row => row.status === "pass"));
  const loaded = distinct(trials.filter(row => row.context_tokens));
  const builtIn = results.filter(row => row.load_method === "catalog").length;
  const memory = machine.memory_bytes / 2 ** 30;
  const sources = [builtIn && `${builtIn} built-in variant${builtIn === 1 ? "" : "s"}`,
    results.length > builtIn && `${results.length - builtIn} standalone GGUF${results.length - builtIn === 1 ? "" : "s"}`];
  byId("check-summary").textContent =
    `Hancho tried ${sources.filter(Boolean).join(" and ")} on ${machine.chip} with ${memory} GiB of memory. ${loaded} loaded and ${passed} passed the chat check.`;
  const recovered = distinct(repeats.filter(row => row.status === "pass"));
  byId("check-repeat-summary").hidden = !retried.size;
  byId("check-repeat-summary").textContent =
    `${retried.size} ${retried.size === 1 ? "variant was" : "variants were"} retested after hitting a memory limit. ${recovered} passed on a later attempt. Totals above count each variant once.`;
  byId("check-prompt").textContent =
    `“${test.prompt}” A pass requires exactly “${test.expected}” after trimming whitespace and a normal stop within ${test.max_tokens} tokens.`;
  byId("check-machine").textContent =
    `${machine.id} · ${machine.model} · ${machine.chip} · ${machine.cpu_cores} CPU cores (${machine.performance_cores} performance, ${machine.efficiency_cores} efficiency) · ${machine.gpu_cores} GPU cores · ${memory} GiB · macOS ${run.macos} (${run.macos_build})`;
  const build = element("a", "Hancho " + run.hancho_revision.slice(0, 7));
  build.href = "https://github.com/gabriel/hancho/tree/" + run.hancho_revision;
  const imports = run.import_catalog_version ? ` · Shared catalog ${run.import_catalog_version}` : "";
  byId("check-build").replaceChildren(build,
    ` · Release build · Bundled catalog ${run.catalog_version}${imports} · ${results[0].tested_at.slice(0, 10)} UTC · Thinking requested ${test.think ? "on" : "off"} · Memory sampled every ${run.memory_interval_ms} ms`);
  byId("check-exclusions").hidden = !not_run.length;
  byId("check-exclusions").open = false;
  byId("check-excluded-list").replaceChildren();
  if (not_run.length) {
    byId("check-excluded-count").textContent = `${not_run.length} additional registry ${not_run.length === 1 ? "file was" : "files were"} screened out by size`;
    for (const { file, model_id } of not_run) {
      const item = element("li", `${file.filename} · ${gib(file.size_bytes)} GiB`);
      item.id = "excluded-" + model_id;
      byId("check-excluded-list").append(item);
    }
  }
  const all = element("option", "All results");
  all.value = "all";
  all.selected = true;
  outcome.replaceChildren(all);
  method.options[0].selected = true;
  order.options[0].selected = true;
  for (const [key, label] of Object.entries(labels)) {
    if (!trials.some(row => row.status === key)) continue;
    const option = element("option", label);
    option.value = key;
    outcome.append(option);
  }

  const body = document.querySelector("#checks tbody");
  const countOutcomes = () => {
    const attempts = latestOnly.checked ? latest : trials;
    for (const option of outcome.options) {
      if (option.value === "all") continue;
      const count = attempts.filter(row => row.status === option.value).length;
      option.textContent = `${labels[option.value]} (${count})`;
    }
  };
  const filter = () => {
    const count = byId("check-count");
    // A sticky filter can be changed hundreds of rows down the page.
    if (count.getBoundingClientRect().top < 0) count.scrollIntoView({ behavior: "instant" });
    const attempts = latestOnly.checked ? latest : trials;
    const query = search.value.trim().toLowerCase();
    const exact = results.some(row => row.model_id.toLowerCase() === query);
    const rows = attempts.filter(row =>
      (method.value === "all" || row.load_method === method.value) &&
      (outcome.value === "all" || row.status === outcome.value) &&
      (exact ? row.model_id.toLowerCase() === query :
        [row.display_name, row.model_id, row.repository, row.quantization, ...row.files.map(file => file.filename)]
          .some(text => text.toLowerCase().includes(query))));
    if (order.value === "name") rows.sort((a, b) => a.display_name.localeCompare(b.display_name, "en", { numeric: true }));
    if (order.value === "wait") rows.sort((a, b) => (a.ttft_ns ?? Infinity) - (b.ttft_ns ?? Infinity));
    if (order.value === "room") {
      // A refused load can leave more memory free than any successful one.
      const remaining = row => row.context_tokens ? row.min_available_bytes : -1;
      rows.sort((a, b) => remaining(b) - remaining(a));
    }
    body.replaceChildren(...rows.map(resultRow));
    const variants = distinct(rows);
    const passes = distinct(rows.filter(row => row.status === "pass"));
    const total = rows.length === attempts.length ? attempts.length : `${rows.length} of ${attempts.length}`;
    count.textContent = rows.length
      ? `${total} ${attempts.length === 1 ? "attempt" : "attempts"} · ${variants} ${variants === 1 ? "variant" : "variants"} · ${passes} passed`
      : "No variants match.";
  };
  search.oninput = filter;
  method.onchange = filter;
  latestOnly.onchange = () => { countOutcomes(); filter(); };
  outcome.onchange = filter;
  order.onchange = filter;
  byId("check-reset").onclick = () => {
    search.value = "";
    latestOnly.checked = false;
    countOutcomes();
    method.options[0].selected = true;
    outcome.options[0].selected = true;
    order.options[0].selected = true;
    filter();
  };
  countOutcomes();
  filter();
  byId("check-results").hidden = false;
  const target = globalThis.location?.hash?.slice(1);
  if (target?.startsWith("excluded-") && byId(target)) {
    byId("check-info").open = true;
    byId("check-exclusions").open = true;
    byId(target).scrollIntoView({ block: "center" });
  }
}

async function readReport(path) {
  const response = await fetch(path);
  if (!response.ok) throw new Error("Missing report");
  return response.json();
}

function option(value, label, selected) {
  const node = element("option", label);
  node.value = value;
  node.selected = selected;
  return node;
}

let request = 0;
async function loadRun(item, updateURL = true) {
  const pending = ++request;
  byId("check-results").hidden = true;
  byId("check-error").hidden = true;
  byId("check-summary").textContent = "Loading chat checks…";
  const ids = [item.id, ...(item.rechecks ?? [])];
  const links = ids.map((id, i) => {
    const link = element("a", i ? `Recheck ${i} JSON` : "Run JSON");
    link.href = `/evals/${encodeURIComponent(id)}.json`;
    link.download = "";
    return link;
  });
  byId("check-downloads").replaceChildren(...links);
  if (updateURL) {
    params.set("run", item.id);
    if (search.value) params.set("model", search.value);
    else params.delete("model");
    globalThis.history?.replaceState(null, "", "?" + params + "#checks");
  }
  try {
    const batches = await Promise.all(links.map(link => readReport(link.href)));
    if (pending !== request) return;
    for (const [i, { run, machine }] of batches.entries()) {
      if (run.id !== ids[i] || machine.id !== item.machine_id || machine.chip !== item.chip ||
          machine.memory_bytes !== item.memory_bytes || run.test_id !== item.test_id ||
          run.hancho_revision !== item.hancho_revision) throw new Error("Wrong report");
    }
    showChecks(...batches);
  } catch {
    if (pending !== request) return;
    byId("check-summary").textContent = "";
    byId("check-error").hidden = false;
  }
}

try {
  const { schema_version, runs } = await readReport("/evals/chat-runs.json");
  if (schema_version !== 1 || !runs.length) throw new Error("Missing run index");
  const requested = params.get("run");
  const initial = requested === null ? runs[0] : runs.find(r => r.id === requested || r.rechecks?.includes(requested));
  const machines = new Map(runs.map(r => [r.machine_id, r]));
  const choices = selected => {
    const available = runs.filter(r => r.machine_id === selected.machine_id);
    runPicker.replaceChildren(...available.map(r => option(r.id,
      `${r.date} · ${r.hancho_revision.slice(0, 7)} · ${r.id}`, r.id === selected.id)));
    runPicker.disabled = available.length === 1;
  };
  for (const [id, row] of machines) {
    hardware.append(option(id, `${row.chip} · ${row.memory_bytes / 2 ** 30} GiB · ${id}`, id === initial?.machine_id));
  }
  hardware.disabled = machines.size === 1;
  hardware.onchange = () => {
    const selected = runs.find(r => r.machine_id === hardware.value);
    choices(selected);
    return loadRun(selected);
  };
  runPicker.onchange = () => loadRun(runs.find(r => r.id === runPicker.value));
  byId("check-selection").hidden = runs.length === 1;
  if (!initial) throw new Error("Unknown run");
  choices(initial);
  await loadRun(initial, false);
} catch {
  byId("check-summary").textContent = "";
  byId("check-error").hidden = false;
}
