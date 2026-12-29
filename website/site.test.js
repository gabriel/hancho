import assert from "node:assert/strict";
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
  const links = [...document.querySelectorAll("a[download]")];
  assert.equal(links.length, 3);
  for (const link of links) {
    const data = JSON.parse(read(link.href.slice(1)));
    assert.equal(data.runs.length, 20);
    // Keep the pressure summary in sync with the recorded post-reply samples.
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

test("evals use per-run rates and switch prompts without changing load times", async t => {
  const { document, Event } = parseHTML(read("evals.html"));
  globalThis.document = document;
  t.after(() => { delete globalThis.document; });
  t.mock.method(globalThis, "fetch", async path => new Response(read(path.slice(1))));
  await import("./public/evals.js?charts");
  const values = id => [...document.querySelectorAll("#" + id + " strong")].map(node => node.textContent);
  const load = values("load");
  const links = [...document.querySelectorAll("a[download]")];
  assert.equal(load.length, links.length * 2);
  assert.equal(document.querySelectorAll("tbody tr").length, links.length);
  const index = links.findIndex(link => link.href.endsWith("-9b.json"));
  assert.ok(index >= 0);
  const headline = [...document.querySelectorAll(".heading strong")].map(node => node.textContent);
  assert.deepEqual(headline, values("speed").slice(index * 2, index * 2 + 2).map(v => v + " tokens/s"));
  const { runs } = JSON.parse(read(links[0].href.slice(1)));
  const hancho = runs.filter(r => r.engine === "hancho");
  const median = numbers => {
    numbers.sort((a, b) => a - b);
    return (numbers[4] + numbers[5]) / 2;
  };
  for (const key of ["short", "long", "first"]) {
    document.querySelector("input[checked]").removeAttribute("checked");
    const selected = document.querySelector('input[value="' + key + '"]');
    selected.setAttribute("checked", "");
    selected.dispatchEvent(new Event("change", { bubbles: true }));
    const ns = median(hancho.map(r => r[key].ttftNs));
    assert.equal(values("latency")[0], ns < 1e9 ? Math.round(ns / 1e6) + " ms" : (ns / 1e9).toFixed(2) + " s");
    assert.equal(values("speed")[0], median(hancho.map(r => 127e9 / r[key].generationNs)).toFixed(1));
    assert.deepEqual(values("load"), load);
  }
  const filter = (field, value) => {
    const input = document.getElementById(field);
    input.value = value;
    input.dispatchEvent(new Event("input", { bubbles: true }));
    return document.querySelector("output span").textContent;
  };
  assert.match(filter("wait", values("latency")[0].split(" ")[0]), /2B/);
  assert.match(filter("wait", "0"), /No matches/);
  assert.match(filter("wait", ""), /2B/);
  assert.match(filter("rate", "10000"), /No matches/);
  assert.match(filter("rate", values("speed")[0]), /2B/);
  assert.match(filter("room", "25"), /No matches/);
  assert.match(filter("room", "0"), /2B/);
});

test("evals keep the raw files available when chart data cannot load", async t => {
  const { document } = parseHTML(read("evals.html"));
  globalThis.document = document;
  t.after(() => { delete globalThis.document; });
  t.mock.method(globalThis, "fetch", async () => new Response(null, { status: 404 }));
  await import("./public/evals.js?offline");
  assert.ok(document.getElementById("charts").hidden);
  assert.ok(document.querySelector('#scenario a[href="#data"]'));
  assert.ok(document.querySelector('#data a[download]'));
});
