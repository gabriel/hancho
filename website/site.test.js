import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { parseHTML } from "linkedom";

const root = new URL("./public/", import.meta.url);
const read = file => readFileSync(new URL(file, root), "utf8");

test("links point to published files, downloads or the shared catalog", () => {
  for (const page of ["index.html", "404.html", "style.css"]) {
    const references = read(page).matchAll(/(?:src=|href=|url\()"\/([^"/][^"]*)"/g);
    for (const [, ref] of references) {
      const file = ref.split("?")[0];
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
