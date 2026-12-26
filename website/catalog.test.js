import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { parseHTML } from "linkedom";

const root = new URL("./public/", import.meta.url);
const read = file => readFileSync(new URL(file, root), "utf8");
const models = JSON.parse(read("models.json"));
const { document: catalog } = parseHTML(read("catalog.html"));

test("the website and JSON list the same in-process GGUF models", () => {
  assert.ok(models.length > 0);
  const rows = [...catalog.querySelectorAll("tbody tr")];
  assert.equal(rows.length, models.length);
  const byId = new Map(models.map(model => [model.id, model]));
  assert.equal(byId.size, models.length);
  for (const row of rows) {
    const model = byId.get(row.dataset.modelId);
    assert.ok(byId.delete(model.id));
    assert.match(model.file, /\.gguf$/);
    assert.equal(row.dataset.type, "LLM");
    assert.equal(row.hasAttribute("data-archived"), model.archived === true);
    assert.equal(row.dataset.creator, model.family);
    const cells = row.querySelectorAll("td");
    assert.equal(cells.length, 7);
    assert.equal(cells[0].dataset.value, model.name);
    assert.equal(cells[1].dataset.value, model.release_date);
    assert.equal(Number(cells[2].dataset.value), model.bytes);
    assert.ok(Number(cells[3].dataset.value) > 0);
    assert.equal(Number(cells[4].dataset.value), model.tokens);
    assert.match(cells[6].querySelector("a").href, /^https:\/\/huggingface\.co\//);
    const pin = JSON.parse(row.querySelector(".metadata pre").textContent);
    assert.equal(pin.sha256, model.sha256);
    assert.deepEqual(model.hardware_verifications, pin.hardware_verifications, model.id);
    const runs = model.hardware_verifications ?? [];
    assert.equal(row.querySelectorAll(".hardware-results").length, runs.length, model.id);
    if (runs.length) {
      const low = Math.min(...runs[0].measurements.map(result => result.minimum_available_gib));
      assert.ok(row.querySelector("summary").textContent.includes(`${low.toFixed(2)} GiB left`), model.id);
    }
    assert.ok(row.querySelector(".guidance"));
  }
  assert.deepEqual(models, [...models].sort((a, b) => a.memory - b.memory || a.bytes - b.bytes));
});

test("the shared catalog keeps sorting, filters, capabilities and accessible controls", () => {
  assert.deepEqual([...catalog.querySelectorAll("th[data-sort-type] button")].map(b => b.textContent),
    ["Model", "Released", "Download", "Est. RAM", "Context", "Capabilities", "Source"]);
  for (const name of ["query", "creator", "memory", "capability", "abliterated", "archive"]) {
    assert.ok(catalog.querySelector(`form [name="${name}"]`));
  }
  for (const selector of ['.features button[value="Reasoning"]', '[type="reset"]', '[role="status"]',
    '.theme [data-theme="dark"]', 'a[href="/models.json"]', 'a[href="https://github.com/gabriel/hancho"]']) {
    assert.ok(catalog.querySelector(selector), selector);
  }
  assert.equal(catalog.querySelector("#remote, [name=provider], [name=hardware], [name=source]"), null);
  assert.ok(catalog.querySelector('script[src^="/catalog.mjs"]'));
});

test("every linked static file ships, including shared assets and window captures", () => {
  for (const page of ["index.html", "404.html", "style.css", "catalog.html", "hancho-catalog.css"]) {
    const references = read(page).matchAll(/(?:src=|href=|url\()"\/([^"/][^"]*)"/g);
    for (const [, ref] of references) {
      const file = ref.split("?")[0];
      if (file === "download/beta") continue;
      assert.ok(readFileSync(new URL(file === "catalog" ? "catalog.html" : file, root)).length > 0, file);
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
