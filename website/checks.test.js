import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { parseHTML } from "linkedom";

const read = name => readFileSync(new URL("./public/" + name, import.meta.url), "utf8");
const { document: page } = parseHTML(read("evals.html"));
const urls = [...page.querySelectorAll("#checks a[data-report]")].map(link => link.href);
const reports = urls.map(url => JSON.parse(read(url.slice(1))));
const [report, ...rechecks] = reports;
const trials = reports.flatMap(batch => batch.results).sort((a, b) => Date.parse(a.tested_at) - Date.parse(b.tested_at));

test("the M2 Pro sweep accounts for every chat download in catalog 57 exactly once", () => {
  const { run, results, not_run } = report;
  assert.equal(run.catalog_version, 56);
  assert.equal(run.import_catalog_version, 57);
  const bundled = results.filter(row => row.load_method === "catalog");
  assert.equal(bundled.length, 147);
  assert.equal(bundled.filter(row => row.archived).length, 6);
  assert.equal(results.filter(row => row.load_method === "file").length, 135);
  assert.equal(not_run.length, 22);
  assert.equal(new Set([...results, ...not_run].map(row => row.model_id)).size, 304);
  assert.equal(trials.length, 305);
  const latest = [...new Map(trials.map(row => [row.model_id, row])).values()];
  assert.equal(latest.filter(r => r.context_tokens).length, 258);
  const passed = latest.filter(r => r.status === "pass");
  assert.equal(passed.length, 204);
  assert.equal(passed.filter(r => r.peak_pressure === "normal").length, 170);
  const blocked = latest.filter(r => r.status === "memory");
  assert.equal(blocked.length, 21);
  assert.ok(blocked.every(r => r.required_metal_bytes > report.machine.metal_working_set_bytes * .85));
});

test("each chat result identifies its files, test, machine and actual outcome", () => {
  const { test, run, results, machine } = report;
  assert.equal(run.machine_id, machine.id);
  assert.equal(run.test_id, test.id);
  assert.equal(machine.performance_cores + machine.efficiency_cores, machine.cpu_cores);
  assert.equal(new Set(results.map(row => row.model_id)).size, results.length);
  for (const entry of report.not_run) {
    assert.equal(entry.reason, "larger_than_memory");
    assert.ok(entry.file.size_bytes > machine.memory_bytes);
    assert.ok(!results.some(row => row.model_id === entry.model_id));
  }
  assert.ok(results.some(row => row.files.length > 1));
  assert.equal(new Set(reports.map(batch => batch.run.id)).size, reports.length);
  const previous = new Map(results.map(row => [row.model_id, row]));
  for (const repeat of rechecks) {
    assert.deepEqual(repeat.machine, machine);
    assert.deepEqual(repeat.test, test);
    assert.deepEqual({ ...repeat.run, id: run.id }, run);
    assert.equal(new Set(repeat.results.map(row => row.model_id)).size, repeat.results.length);
    for (const retry of repeat.results) {
      const last = previous.get(retry.model_id);
      assert.equal(last.status, "memory");
      assert.deepEqual(retry.files, last.files);
      assert.ok(Date.parse(retry.tested_at) > Date.parse(last.tested_at));
      previous.set(retry.model_id, retry);
    }
  }
  assert.deepEqual(results, [...results].sort((a, b) => Date.parse(a.tested_at) - Date.parse(b.tested_at)));
  for (const row of trials) {
    const at = Date.parse(row.tested_at);
    assert.ok(Number.isFinite(at));
    if (row.status === "load_crash") {
      assert.ok(row.crash_signal);
      for (const key of ["load_ns", "memory_samples", "context_tokens", "answer", "ttft_ns", "peak_pressure"]) {
        assert.ok(!(key in row));
      }
      continue;
    }
    assert.ok(row.start_available_bytes <= machine.memory_bytes);
    assert.ok(row.min_available_bytes <= row.start_available_bytes);
    assert.ok(row.min_free_cached_bytes <= row.min_available_bytes);
    assert.ok(row.min_free_cached_bytes <= row.start_free_cached_bytes);
    assert.ok(row.start_free_cached_bytes <= row.start_available_bytes);
    if (row.attempted_context_tokens != null) {
      assert.ok(row[`required_${row.resource}_bytes`] > row[`${row.resource}_limit_bytes`]);
      assert.ok(row.required_system_bytes >= row.required_metal_bytes);
    }
    if (row.answer == null) continue;
    assert.equal(row.answer, row.answer.trim());
    if (row.status !== "truncated") {
      assert.equal(row.status, !row.answer ? "empty" : row.answer === test.expected ? "pass" : "mismatch");
    }
    assert.ok(row.output_tokens <= test.max_tokens);
    assert.equal(row.ttft_ns === null, !row.answer);
    if (row.ttft_ns) assert.ok(row.reply_ns >= row.ttft_ns);
  }
});

async function checks(t, name, data, search = "", hash = "") {
  const { document, Event, HTMLElement } = parseHTML(read("evals.html"));
  globalThis.document = document;
  globalThis.location = { search, hash };
  if (hash) {
    const prototype = HTMLElement.prototype;
    prototype.scrollIntoView = function () { this.dataset.scrolled = "true"; };
    t.after(() => { delete prototype.scrollIntoView; });
  }
  t.after(() => { delete globalThis.document; delete globalThis.location; });
  const fetch = t.mock.method(globalThis, "fetch", async path => {
    const batch = reports[urls.indexOf(path)];
    return Response.json(batch === report ? data : data === report ? batch : { ...batch, results: [] });
  });
  await import("./public/checks.js?" + name);
  assert.deepEqual(fetch.mock.calls.map(call => call.arguments[0]), urls);
  return { get: id => document.getElementById("check-" + id), Event,
    rows: () => [...document.querySelectorAll("#checks tbody tr")] };
}

test("model links, result filters, sorting and reset work on the published report", async t => {
  const { machine } = report;
  const results = trials;
  const { get, Event, rows } = await checks(t, "published", report, "?model=" + encodeURIComponent(results[0].model_id));
  assert.equal(get("results").hidden, false);
  assert.ok(get("machine").textContent.includes(machine.id));
  assert.ok(get("prompt").textContent.includes(report.test.prompt));
  assert.equal(get("excluded-list").children.length, report.not_run.length);
  assert.deepEqual(rows().map(tr => tr.dataset.modelId), [results[0].model_id]);
  get("search").value = "";
  get("search").dispatchEvent(new Event("input"));
  assert.equal(rows().length, results.length);
  const split = results.find(row => row.files.length > 1);
  const files = rows().find(tr => tr.dataset.modelId === split.model_id).children[1];
  for (const part of split.files) assert.ok(files.textContent.includes(part.filename));
  assert.equal(files.querySelector("a").href, "?model=" + encodeURIComponent(split.model_id) + "#checks");
  const select = (id, value) => {
    get(id).querySelector(`option[value="${value}"]`).selected = true;
    get(id).dispatchEvent(new Event("change"));
  };
  for (const method of ["file", "catalog"]) {
    select("method-filter", method);
    assert.deepEqual(rows().map(tr => tr.dataset.modelId),
      results.filter(row => row.load_method === method).map(row => row.model_id));
  }
  select("method-filter", "all");
  select("order", "room");
  const loaded = results.filter(row => row.context_tokens).sort((a, b) => b.min_available_bytes - a.min_available_bytes);
  assert.deepEqual(rows().slice(0, loaded.length).map(row => row.dataset.modelId), loaded.map(row => row.model_id));
  select("outcome", "mismatch");
  select("order", "wait");
  const misses = results.filter(row => row.status === "mismatch").sort((a, b) => a.ttft_ns - b.ttft_ns);
  assert.deepEqual(rows().map(tr => tr.querySelector("td:nth-child(3) details div").textContent), misses.map(row => row.answer));
  get("search").value = "nothing like this";
  get("search").dispatchEvent(new Event("input"));
  assert.equal(rows().length, 0);
  assert.match(get("count").textContent, /No variants/);
  get("reset").click();
  assert.deepEqual(rows().map(tr => tr.dataset.modelId), results.map(row => row.model_id));
});

test("a model link can show both a refusal and the successful recheck", async t => {
  const retry = rechecks[0].results.find(r => r.status === "pass");
  const { rows, get } = await checks(t, "repeat", report, "?model=" + retry.model_id);
  assert.equal(rows().length, 2);
  assert.match(rows()[0].textContent, /First attempt.*Memory limit/s);
  assert.match(rows()[1].textContent, /Recheck.*Passed/s);
  assert.ok(get("repeat-summary").textContent.includes("retested"));
  assert.match(get("count").textContent, /1 variant · 1 passed/);
});

test("a third attempt is visible and still counts as one variant", async t => {
  const retry = rechecks[1].results.find(r => r.status === "pass");
  const { rows, get } = await checks(t, "third", report, "?model=" + retry.model_id);
  assert.equal(rows().length, 3);
  assert.match(rows()[0].textContent, /First attempt.*Memory limit/s);
  assert.match(rows()[1].textContent, /Recheck 1.*Memory limit/s);
  assert.match(rows()[2].textContent, /Recheck 2.*Passed/s);
  assert.match(get("count").textContent, /1 variant · 1 passed/);
  const distinct = new Set(trials.filter(r => r.status === "pass").map(r => r.model_id));
  assert.ok(get("summary").textContent.includes(distinct.size + " passed"));
});

test("the latest attempt filter counts remaining refusals and resets to the complete history", async t => {
  const { get, rows, Event } = await checks(t, "latest", report);
  const last = new Map(trials.map(r => [r.model_id, r]));
  const declined = [...last.values()].filter(r => r.status === "memory");
  const memory = get("outcome").querySelector('option[value="memory"]');
  const latest = get("latest");
  latest.checked = true;
  latest.dispatchEvent(new Event("change"));
  assert.equal(rows().length, report.results.length);
  assert.equal(new Set(rows().map(row => row.dataset.modelId)).size, last.size);
  assert.equal(memory.textContent, `Memory limit (${declined.length})`);
  memory.selected = true;
  get("outcome").dispatchEvent(new Event("change"));
  assert.deepEqual(rows().map(row => row.dataset.modelId).sort(), declined.map(r => r.model_id).sort());
  get("reset").click();
  assert.equal(latest.checked, false);
  assert.equal(rows().length, trials.length);
  assert.equal(memory.textContent, `Memory limit (${trials.filter(r => r.status === "memory").length})`);
});

test("registry links open the exact size exclusion without adding a trial", async t => {
  const { model_id, file } = report.not_run[0];
  const id = "excluded-" + model_id;
  const { rows, get } = await checks(t, "excluded", report, "", "#" + id);
  assert.equal(get("exclusions").open, true);
  const entry = document.getElementById(id);
  assert.equal(entry.dataset.scrolled, "true");
  assert.ok(entry.textContent.includes(file.filename));
  assert.equal(rows().length, trials.length);
  assert.ok(rows().every(row => row.dataset.modelId !== model_id));
});

test("replies are plain text and a declined load does not show inference numbers", async t => {
  const result = report.results[0];
  const { rows } = await checks(t, "failures", { ...report, results: [
    { ...result, status: "mismatch", answer: "<img src=x>" },
    { ...result, status: "memory", context_tokens: null, kv_cache: null, answer: null, ttft_ns: null,
      resource: "metal", attempted_context_tokens: 4096, required_metal_bytes: 3 * 2 ** 30,
      metal_limit_bytes: 2 * 2 ** 30, required_system_bytes: 4 * 2 ** 30, system_limit_bytes: 5 * 2 ** 30 },
  ] });
  assert.equal(rows()[0].querySelector("img"), null);
  assert.equal(rows()[0].querySelector("td:nth-child(3) details div").textContent, "<img src=x>");
  assert.match(rows()[1].textContent, /Metal needed 3.00 GiB.*2.00 GiB.*Unified memory needed 4.00 GiB.*5.00 GiB.*4,096-token/);
  assert.deepEqual([...rows()[1].children].slice(4, 7).map(cell => cell.textContent), ["—", "—", "—"]);
});

test("a dangling machine reference shows a report error", async t => {
  const { get } = await checks(t, "broken", { ...report, machine: { id: "other" } });
  assert.equal(get("error").hidden, false);
  assert.equal(get("results").hidden, true);
});

test("a native load crash has a signal and no inferred measurements", async t => {
  const crash = report.results.find(row => row.status === "load_crash");
  const { rows } = await checks(t, "crash", report, "?model=" + crash.model_id);
  assert.equal(rows().length, 1);
  assert.match(rows()[0].textContent, /Load crash.*SIGABRT/);
  assert.ok([...rows()[0].children].slice(3).every(cell => cell.textContent === "—"));
});

test("the token limit explains why a loaded model can have no visible output", async t => {
  const truncated = report.results.find(row => row.status === "truncated" && !row.answer);
  const { rows } = await checks(t, "truncated", report, "?model=" + truncated.model_id);
  assert.match(rows()[0].textContent, /token limit before returning visible text/);
  assert.equal(rows()[0].children[4].textContent, "—");
});
