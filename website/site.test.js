import assert from "node:assert/strict";
import { resolveObjectURL } from "node:buffer";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { parseHTML } from "linkedom";

const root = new URL("./public/", import.meta.url);
const read = file => readFileSync(new URL(file, root), "utf8");

test("links point to published files, downloads or the shared catalog", () => {
  for (const page of ["index.html", "evals.html", "404.html", "style.css", "evals.css"]) {
    const references = read(page).matchAll(/(?:src=|href=|url\()"\/([^"/][^"]*)"/g);
    for (const [, ref] of references) {
      const path = ref.split(/[?#]/)[0];
      const file = path === "evals" ? "evals.html" : path || "index.html";
      if (file === "download/beta" || file === "catalog") continue;
      assert.ok(readFileSync(new URL(file, root)).length > 0, file);
    }
  }
});

test("the homepage shows each README screenshot with its own technical explanation", () => {
  const { document } = parseHTML(read("index.html"));
  const tour = document.querySelector("#app");
  assert.equal(tour.querySelector("input, select, button, [hidden]"), null);
  const figures = [...tour.querySelectorAll("figure")];
  const sources = figures.map(figure => {
    const caption = figure.querySelector("figcaption");
    assert.ok(caption.querySelector("h3").textContent.trim());
    assert.ok(caption.querySelector("p").textContent.trim());
    assert.ok(caption.querySelector('a[href*="/docs/"]'));
    const image = figure.querySelector("a > img");
    assert.ok(image.alt.trim());
    assert.equal(image.parentElement.href, image.src);
    return image.src;
  });
  assert.deepEqual(sources, ["/models.webp", "/families.webp", "/chat.webp", "/menu-bar.webp"]);
  const readme = read("../../README.md");
  for (const src of sources) assert.ok(readme.includes(`website/public${src}`), src);
});

test("first chat starts in the Local Models list", () => {
  const { document } = parseHTML(read("index.html"));
  const steps = document.querySelector("#start .setup").textContent;
  assert.match(steps, /Models → Local Models….*list.*Use Model.*Return/s);
  assert.doesNotMatch(steps, /download a model/i);
});

test("both buttons show the size of the actual beta and tolerate a missing download", async t => {
  const { document } = parseHTML(read("index.html"));
  assert.ok(document.querySelector('a[href="/catalog"]'));
  assert.equal(document.querySelectorAll('a[href="/download/beta"]').length, 2);
  const labels = [...document.querySelectorAll("[data-download-size]")];
  assert.equal(labels.length, 2);
  globalThis.document = document;
  t.after(() => { delete globalThis.document; });
  const fetch = t.mock.method(globalThis, "fetch", async () => new Response(null, {
    headers: { "Content-Length": "11778333", "Content-Type": "application/x-apple-diskimage" },
  }));
  await import("./public/download.js?success");
  assert.deepEqual(fetch.mock.calls[0].arguments, ["/download/beta", { method: "HEAD", cache: "no-store" }]);
  assert.deepEqual(labels.map(l => l.textContent), ["11.8 MB", "11.8 MB"]);
  labels.forEach(l => { l.textContent = ""; });
  fetch.mock.mockImplementation(async () => new Response(null, { status: 404 }));
  await import("./public/download.js?missing");
  assert.deepEqual(labels.map(l => l.textContent), ["", ""]);
});

test("the homepage and sitemap lead to paired, reproducible local evals", () => {
  assert.match(read("index.html"), /href="\/evals"/);
  assert.match(read("sitemap.xml"), /<loc>https:\/\/hancho.app\/evals<\/loc>/);
  const { document } = parseHTML(read("evals.html"));
  const links = [...document.querySelectorAll(".files a[download]")];
  assert.equal(links.length, 3);
  for (const link of links) {
    const data = JSON.parse(read(link.href.slice(1)));
    assert.equal(data.runs.length, 20);
    const elevated = data.runs.filter(r => r.after.pressure !== "normal");
    assert.equal(elevated.length, data.model.includes("-9B-") ? 8 : 0);
    assert.ok(elevated.every(r => r.after.pressure === "warning"));
    assert.equal(data.context, 32768);
    assert.equal(data.chip, "Apple M4 Pro");
    assert.equal(data.gpuCores, 16);
    assert.ok(read("evals.html").includes(data.hancho));
    assert.ok(read("evals.html").includes("Ollama " + data.ollama));
    assert.equal(data.memoryBytes, 24 * 2 ** 30);
    assert.match(data.sha256, /^[0-9a-f]{64}$/);
    for (const [i, run] of data.runs.entries()) {
      assert.equal(run.pair, Math.floor(i / 2) + 1);
      assert.equal(run.engine, ["hancho", "ollama", "ollama", "hancho"][i % 4]);
      assert.ok(run.loadNs > 0);
      for (const snapshot of [run.before, run.after]) {
        assert.ok(snapshot.freeAndCached > 0 && snapshot.freeAndCached <= data.memoryBytes);
        assert.ok(["normal", "warning", "critical"].includes(snapshot.pressure));
      }
      if (run.engine === "hancho") assert.ok(run.modelBytes > 0);
      for (const [name, input] of Object.entries({ first: 35, short: 36, long: 2668 })) {
        assert.equal(run[name].input, input);
        assert.equal(run[name].output, 128);
        assert.equal(run[name].chunks, 128);
        assert.ok(run[name].ttftNs > 0 && run[name].generationNs > 0);
      }
    }
  }
});

async function evalsPage(t, name, { ok = true, prepare } = {}) {
  const { document, Event } = parseHTML(read("evals.html"));
  prepare?.(document);
  globalThis.document = document;
  t.after(() => { delete globalThis.document; });
  t.mock.method(globalThis, "fetch", async path =>
    ok ? new Response(read(path.slice(1))) : new Response(null, { status: 404 }));
  await import("./public/evals.js?" + name);
  t.after(() => URL.revokeObjectURL(document.getElementById("csv").href));
  return { document, Event };
}

test("the evals selectors group all measured sizes under one model and Mac", async t => {
  const { document } = await evalsPage(t, "selectors");
  assert.equal(document.getElementById("selection").hidden, false);
  for (const [id, name] of [["model", "Qwen3.5"], ["hardware", "M4 Pro Mac mini · 24 GB"]]) {
    const select = document.getElementById(id);
    assert.ok(document.querySelector('label[for="' + id + '"]'));
    assert.equal(select.options.length, 1);
    assert.equal(select.value, name);
  }
  assert.match(document.getElementById("run-info").textContent, /16 GPU cores · macOS 27.3 · Dec 29, 2026/);
  assert.match(document.getElementById("settings").textContent, /Q4_K_M · 32,768-token context/);
  assert.equal(document.getElementById("csv").getAttribute("download"), "qwen35-m4-pro-runs.csv");
  const prompts = [...document.querySelectorAll("#prompt option[data-label]")].map(o => o.textContent);
  assert.deepEqual(prompts, ["First reply · 35 tokens", "Short · 36 tokens", "Long · 2,668 tokens"]);
  assert.deepEqual([...document.querySelectorAll("#times th[colspan]")].map(th => th.textContent), prompts);
  const labels = [...document.querySelector("#times tbody tr").children].map(cell => cell.dataset.label);
  assert.deepEqual(labels, ["Size", "Runtime", "Load (s)",
    ...prompts.flatMap(prompt => [prompt + " · TTFT (ms)", prompt + " · Tokens/s"])]);
});

test("adding results updates compatible hardware, both tables, sources and CSV together", async t => {
  const { document, Event } = await evalsPage(t, "more-results", {
    prepare(document) {
      // Reuse subsets of the existing reports as fixtures for two more combinations.
      const original = document.querySelector("#method dl");
      for (const [model, hardware, size] of [["Qwen3.5", "Test Mac", "4B"], ["Test model", "Other Mac", "9B"]]) {
        const group = original.cloneNode(true);
        group.dataset.model = model;
        group.dataset.hardware = hardware;
        group.dataset.csv = size + ".csv";
        for (const file of group.querySelectorAll("a[download]")) {
          if (!file.textContent.startsWith(size)) file.remove();
        }
        original.parentElement.append(group);
      }
    },
  });
  const model = document.getElementById("model");
  const hardware = document.getElementById("hardware");
  const csv = document.getElementById("csv");
  const choose = async (select, index, size) => {
    const previous = csv.href;
    select.options[index].selected = true;
    select.dispatchEvent(new Event("change"));
    await new Promise(resolve => setImmediate(resolve));
    const visible = document.querySelectorAll("#method dl:not([hidden])");
    assert.equal(visible.length, 1);
    assert.equal(visible[0].querySelector("a[download]").textContent, size + " JSON");
    for (const table of ["#times", "#memory"]) {
      const rows = document.querySelectorAll(table + " tbody tr");
      assert.equal(rows.length, 2);
      assert.equal(rows[0].firstElementChild.textContent, size);
    }
    assert.equal(csv.getAttribute("download"), size + ".csv");
    assert.equal((await resolveObjectURL(csv.href).text()).trim().split("\r\n").length, 21);
    assert.equal(resolveObjectURL(previous), undefined);
  };
  assert.equal(model.options.length, 2);
  assert.equal(hardware.options.length, 2);
  await choose(hardware, 1, "4B");
  await choose(model, 1, "9B");
  assert.equal(hardware.options.length, 1);
  assert.equal(hardware.value, "Other Mac");
});

test("timing and memory rows show each runtime’s median and full range", async t => {
  const { document } = await evalsPage(t, "tables");
  const timings = document.querySelectorAll("#times tbody tr");
  const memory = document.querySelectorAll("#memory tbody tr");
  assert.equal(timings.length, 6);
  assert.equal(memory.length, 6);
  const reports = [...document.querySelectorAll(".files a[download]")].map(link => JSON.parse(read(link.href.slice(1))));
  for (const [index, tr] of timings.entries()) {
    const report = reports[Math.floor(index / 2)];
    const name = index % 2 ? "Ollama" : "Hancho";
    const rows = report.runs.filter(r => r.engine === name.toLowerCase());
    for (const row of [tr, memory[index]]) {
      assert.deepEqual([...row.querySelectorAll("th")].map(th => th.textContent), [report.model.split("-")[1], name]);
    }
    const check = (cell, measure, digits) => {
      const values = rows.map(measure).sort((a, b) => a - b);
      assert.equal(cell.firstChild.textContent, ((values[4] + values[5]) / 2).toFixed(digits));
      assert.equal(cell.querySelector("small").textContent, values[0].toFixed(digits) + "–" + values[9].toFixed(digits));
    };
    const cells = tr.querySelectorAll("td");
    assert.equal(cells.length, 7);
    check(cells[0], r => r.loadNs / 1e9, 2);
    for (const [i, key] of ["first", "short", "long"].entries()) {
      check(cells[i * 2 + 1], r => r[key].ttftNs / 1e6, 0);
      check(cells[i * 2 + 2], r => 127e9 / r[key].generationNs, 1);
    }
    const ram = memory[index].querySelectorAll("td");
    check(ram[0], r => r.before.freeAndCached / 2 ** 30, 2);
    check(ram[1], r => r.after.freeAndCached / 2 ** 30, 2);
    assert.equal(ram[2].textContent, rows.filter(r => r.after.pressure === "warning").length + " / 10");
  }
});

test("prompt and median limits filter both tables, including values at the displayed precision", async t => {
  const { document, Event } = await evalsPage(t, "filters");
  const set = (field, value) => {
    const input = document.getElementById(field);
    if (field === "prompt") {
      input.querySelector("[selected]").removeAttribute("selected");
      input.querySelector('[value="' + value + '"]').setAttribute("selected", "");
      input.dispatchEvent(new Event("change"));
    } else {
      input.value = value;
      input.dispatchEvent(new Event("input", { bubbles: true }));
    }
    const visible = table => [...document.querySelectorAll(table + " tbody tr")].map(tr =>
      [...tr.querySelectorAll("th")].map(th => th.textContent).join(" "));
    assert.deepEqual(visible("#times"), visible("#memory"));
    return visible("#times");
  };
  document.getElementById("filters").click();
  assert.equal(document.getElementById("limits").hidden, false);
  assert.deepEqual(set("wait", "51"), []);
  assert.match(document.querySelector("output").textContent, /No rows/);
  assert.deepEqual(set("prompt", "short"), ["2B Hancho"]);
  assert.equal(document.querySelectorAll("#times tbody td").length, 3);
  assert.deepEqual(set("rate", "116.9"), ["2B Hancho"]);
  assert.deepEqual(set("room", "6.38"), ["2B Hancho"]);
  assert.deepEqual(set("room", "6.39"), []);
  document.getElementById("clear").click();
  assert.equal(document.querySelectorAll("#times tbody tr").length, 6);
  set("prompt", "long");
  assert.deepEqual(set("wait", "5000"), ["2B Hancho", "2B Ollama", "4B Ollama"]);
  assert.deepEqual(set("prompt", "all"), ["2B Hancho", "2B Ollama", "4B Ollama"]);
  assert.deepEqual(set("wait", "0"), []);
});

test("CSV includes one record per timed load and all three prompts", async t => {
  const { document } = await evalsPage(t, "csv");
  const link = document.getElementById("csv");
  assert.equal(link.hidden, false);
  const blob = resolveObjectURL(link.href);
  const [headers, ...records] = (await blob.text()).trim().split("\r\n").map(line => line.split(","));
  assert.equal(records.length, 60);
  let index = 0;
  for (const file of document.querySelectorAll(".files a[download]")) {
    const report = JSON.parse(read(file.href.slice(1)));
    for (const run of report.runs) {
      const values = records[index++];
      assert.equal(values.length, headers.length);
      const record = Object.fromEntries(headers.map((key, i) => [key, values[i]]));
      assert.equal(record.model, report.model);
      assert.equal(record.runtime, run.engine);
      assert.equal(Number(record.pair), run.pair);
      assert.equal(Number(record.load_s), run.loadNs / 1e9);
      assert.equal(Number(record.free_cached_after_gib), run.after.freeAndCached / 2 ** 30);
      for (const key of ["first", "short", "long"]) {
        assert.equal(Number(record[key + "_ttft_ms"]), run[key].ttftNs / 1e6);
        assert.equal(Number(record[key + "_tokens_per_s"]), 127e9 / run[key].generationNs);
      }
    }
  }
});

test("evals keep the raw files available when measurements cannot load", async t => {
  const { document } = await evalsPage(t, "offline", { ok: false });
  assert.ok(document.getElementById("results").hidden);
  assert.ok(document.getElementById("memory").hidden);
  assert.ok(document.getElementById("csv").hidden);
  assert.equal(document.getElementById("status").hidden, false);
  assert.ok(document.querySelector('#status a[href="#data"]'));
  assert.equal(document.querySelectorAll(".files a[download]").length, 3);
});
