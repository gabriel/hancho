const prompts = ["first", "short", "long"];
const speed = reply => (reply.output - 1) * 1e9 / reply.generationNs;
const gib = bytes => bytes / 2 ** 30;
const prompt = document.getElementById("prompt");
const limits = document.getElementById("limits");
const inputs = [...limits.querySelectorAll("input")];

// On smaller screens the sidebars become disclosures above the table.
const narrow = globalThis.matchMedia?.("(width < 80rem)");
function setPanels() {
  for (const panel of document.querySelectorAll(".panel")) {
    panel.open = !narrow.matches || !!panel.querySelector(":target");
  }
}
if (narrow) {
  setPanels();
  narrow.addEventListener("change", setPanels);
}

function stats(runs, measure, digits) {
  const values = runs.map(measure).sort((a, b) => a - b);
  const middle = Math.floor(values.length / 2);
  const median = (values[middle] + values[values.length - 1 - middle]) / 2;
  return {
    median: median.toFixed(digits),
    min: values[0].toFixed(digits), max: values.at(-1).toFixed(digits),
  };
}

function measurements({ model, runs }, runtime) {
  const samples = runs.filter(run => run.engine === runtime.toLowerCase());
  return {
    model: model.split("-").at(-2), runtime,
    load: stats(samples, run => run.loadNs / 1e9, 2),
    replies: prompts.map(key => ({
      key,
      ttft: stats(samples, run => run[key].ttftNs / 1e6, 0),
      rate: stats(samples, run => speed(run[key]), 1),
    })),
    before: stats(samples, run => gib(run.before.freeAndCached), 2),
    after: stats(samples, run => gib(run.after.freeAndCached), 2),
    warnings: samples.filter(run => run.after.pressure === "warning").length + " / " + samples.length,
  };
}

function row(result, cells, labels) {
  const tr = document.createElement("tr");
  for (const value of [result.model, result.runtime]) {
    const th = document.createElement("th");
    th.scope = "row";
    th.textContent = value;
    tr.append(th);
  }
  for (const value of cells) {
    const td = document.createElement("td");
    if (typeof value === "string") {
      td.textContent = value;
    } else {
      const range = document.createElement("small");
      range.append(value.min + "–", document.createElement("wbr"), value.max);
      td.append(value.median, range);
    }
    tr.append(td);
  }
  if (labels) {
    for (const [index, cell] of [...tr.children].entries()) cell.dataset.label = labels[index];
  }
  return tr;
}

function display(results) {
  const selected = key => prompt.value === "all" || prompt.value === key;
  for (const heading of document.querySelectorAll("[data-prompt]")) {
    heading.hidden = !selected(heading.dataset.prompt);
  }
  const times = document.querySelector("#times tbody");
  const memory = document.querySelector("#memory tbody");
  const labels = [...document.querySelectorAll("#times th[scope=col]:not([hidden])")].map(th => {
    if (!th.dataset.prompt) return th.textContent;
    const group = document.querySelector(`#times th[colspan][data-prompt="${th.dataset.prompt}"]`);
    return `${group.textContent} · ${th.textContent}`;
  });
  times.replaceChildren();
  memory.replaceChildren();

  // Apply limits to the rounded medians a reader sees, including at the boundary.
  const invalid = inputs.some(input => input.validity?.valid === false);
  const [wait, rate, room] = inputs.map(input => input.value === "" ? null : Number(input.value));
  for (const result of results) {
    const replies = result.replies.filter(reply => selected(reply.key));
    if (invalid || (room !== null && Number(result.after.median) < room)) continue;
    if (replies.some(reply => (wait !== null && Number(reply.ttft.median) > wait)
      || (rate !== null && Number(reply.rate.median) < rate))) continue;
    times.append(row(result, [result.load, ...replies.flatMap(reply => [reply.ttft, reply.rate])], labels));
    memory.append(row(result, [result.before, result.after, result.warnings]));
  }
  const count = times.children.length;
  const output = document.querySelector("output");
  if (invalid) output.textContent = "Enter zero or a positive number for each limit.";
  else if (!count) output.textContent = "No rows match these limits.";
  else if (inputs.some(input => input.value !== "")) output.textContent = count + " of " + results.length + " rows match the filters.";
  else output.textContent = "";
}

// One row per load, including all three requests regardless of the table filters.
function csv(reports) {
  const rows = [[
    "model", "runtime", "pair", "load_s", "context_tokens",
    ...prompts.flatMap(key => ["input_tokens", "output_tokens", "ttft_ms", "tokens_per_s"].map(metric => key + "_" + metric)),
    "free_cached_before_gib", "free_cached_after_gib", "pressure_before", "pressure_after",
    "chip", "gpu_cores", "memory_gib", "macos", "hancho_revision", "ollama_version", "batch_utc",
  ]];
  for (const report of reports) {
    for (const run of report.runs) {
      rows.push([
        report.model, run.engine, run.pair, run.loadNs / 1e9, report.context,
        ...prompts.flatMap(key => [run[key].input, run[key].output, run[key].ttftNs / 1e6, speed(run[key])]),
        gib(run.before.freeAndCached), gib(run.after.freeAndCached), run.before.pressure, run.after.pressure,
        report.chip, report.gpuCores, gib(report.memoryBytes), report.macOS, report.hancho, report.ollama, report.date,
      ]);
    }
  }
  return rows.map(fields => fields.join(",")).join("\r\n") + "\r\n";
}

const sets = [...document.querySelectorAll("#method dl[data-model][data-hardware]")];
const model = document.getElementById("model");
const hardware = document.getElementById("hardware");
const download = document.getElementById("csv");
const info = document.getElementById("run-info");
const tables = document.querySelectorAll("#results, #memory, #csv");
let results = [];
let currentRequest;

// Only offer hardware with measurements for the chosen model family.
function setOptions(select, groups) {
  const names = [...new Set(groups.map(group => group.dataset[select.id]))];
  const selected = names.includes(select.value) ? select.value : names[0];
  select.replaceChildren(...names.map(name => {
    const option = document.createElement("option");
    option.value = name;
    option.textContent = name;
    option.selected = name === selected;
    return option;
  }));
}

function selectModel() {
  setOptions(hardware, sets.filter(set => set.dataset.model === model.value));
  return loadSelection();
}

function showSetup({ date, gpuCores, macOS, model, context, runs }) {
  const day = new Date(date).toLocaleDateString("en-US", { dateStyle: "medium", timeZone: "UTC" });
  info.textContent = `${gpuCores} GPU cores · macOS ${macOS} · ${day} (UTC)`;
  document.getElementById("settings").textContent = [
    model.split("-").at(-1).replace(/\.gguf$/, ""),
    `${context.toLocaleString("en-US")}-token context`,
    `${runs[0].first.output} output tokens per reply`,
    `Medians of ${runs.length / 2} runs`,
  ].join(" · ");

  // Token counts for the same prompts can vary between model families.
  for (const option of prompt.querySelectorAll("[data-label]")) {
    const count = runs[0][option.value].input.toLocaleString("en-US");
    option.textContent = `${option.dataset.label} · ${count} tokens`;
    document.querySelector(`th[colspan][data-prompt="${option.value}"]`).textContent = option.textContent;
  }
}

async function loadSelection() {
  const set = sets.find(set => set.dataset.model === model.value && set.dataset.hardware === hardware.value);
  for (const group of sets) group.hidden = group !== set;
  currentRequest?.abort();
  currentRequest = new AbortController();
  const { signal } = currentRequest;
  const status = document.getElementById("status");
  status.hidden = true;
  info.textContent = "Loading measurements…";
  for (const element of tables) element.hidden = true;
  if (download.href) URL.revokeObjectURL(download.href);

  try {
    const reports = await Promise.all([...set.querySelectorAll(".files a[download]")].map(async link => {
      const response = await fetch(link.href, { signal });
      if (!response.ok) throw new Error("Missing results");
      return response.json();
    }));
    if (signal.aborted) return;
    results = reports.flatMap(report => ["Hancho", "Ollama"].map(name => measurements(report, name)));
    showSetup(reports[0]);
    display(results);

    const count = reports.reduce((sum, report) => sum + report.runs.length, 0);
    download.textContent = `Download all ${count} runs (CSV)`;
    download.setAttribute("download", set.dataset.csv);
    download.href = URL.createObjectURL(new Blob([csv(reports)], { type: "text/csv;charset=utf-8" }));
    for (const element of tables) element.hidden = false;
  } catch {
    if (signal.aborted) return;
    info.textContent = "";
    status.hidden = false;
  }
}

if (globalThis.matchMedia?.("(max-width: 50rem)").matches) prompt.value = "short";
prompt.addEventListener("change", () => display(results));
limits.addEventListener("input", () => display(results));
const filters = document.getElementById("filters");
filters.addEventListener("click", () => {
  limits.hidden = !limits.hidden;
  filters.setAttribute("aria-expanded", String(!limits.hidden));
});
document.getElementById("clear").addEventListener("click", () => {
  for (const input of inputs) input.value = "";
  display(results);
});

setOptions(model, sets);
model.addEventListener("change", selectModel);
hardware.addEventListener("change", loadSelection);
document.getElementById("selection").hidden = false;
await selectModel();
