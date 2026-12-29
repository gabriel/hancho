const prompts = ["first", "short", "long"];
const speed = reply => (reply.output - 1) * 1e9 / reply.generationNs;
const gib = bytes => bytes / 2 ** 30;
const prompt = document.getElementById("prompt");
const limits = document.getElementById("limits");
const inputs = [...limits.querySelectorAll("input")];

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
    model: model.split("-")[1], runtime,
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

function row(result, cells) {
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
  return tr;
}

function display(results) {
  const selected = key => prompt.value === "all" || prompt.value === key;
  for (const heading of document.querySelectorAll("[data-prompt]")) {
    heading.hidden = !selected(heading.dataset.prompt);
  }
  const times = document.querySelector("#times tbody");
  const memory = document.querySelector("#memory tbody");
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
    times.append(row(result, [result.load, ...replies.flatMap(reply => [reply.ttft, reply.rate])]));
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

function showTables(reports) {
  const results = reports.flatMap(report => ["Hancho", "Ollama"].map(name => measurements(report, name)));
  if (globalThis.matchMedia?.("(max-width: 50rem)").matches) prompt.value = "short";
  display(results);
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

  const link = document.getElementById("csv");
  link.href = URL.createObjectURL(new Blob([csv(reports)], { type: "text/csv;charset=utf-8" }));
  link.hidden = false;
  document.getElementById("results").hidden = false;
  document.getElementById("memory").hidden = false;
}

async function readModel(link) {
  const response = await fetch(link.href);
  if (!response.ok) throw new Error("Missing results");
  return response.json();
}

try {
  showTables(await Promise.all([...document.querySelectorAll(".files a[download]")].map(readModel)));
} catch {
  document.getElementById("status").hidden = false;
}
