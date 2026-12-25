import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { downloadSize, matchingModels } from "./public/catalog.js";

const models = JSON.parse(readFileSync(new URL("./public/models.json", import.meta.url)));

test("the app exported complete, unique rows ordered by memory and download size", () => {
  assert.ok(models.length > 0);
  assert.equal(new Set(models.map(m => m.name)).size, models.length);
  for (const model of models) {
    assert.ok(model.name.trim());
    for (const value of [model.memory, model.tokens, model.bytes]) {
      assert.ok(Number.isSafeInteger(value) && value > 0);
    }
  }
  assert.deepEqual(models, [...models].sort((a, b) => a.memory - b.memory || a.bytes - b.bytes));
});

test("guide filters combine words and the selected memory limit", () => {
  const rows = [
    { name: "Chat 2B", memory: 8 },
    { name: "Chat 12B", memory: 16 },
    { name: "Other 2B", memory: 8 },
  ];
  assert.deepEqual(matchingModels(rows, "   ", ""), rows);
  assert.deepEqual(matchingModels(rows, "  2b   CHAT ", "8"), [rows[0]]);
  assert.deepEqual(matchingModels(rows, "chat", "18"), rows.slice(0, 2));
  assert.deepEqual(matchingModels(rows, "missing", ""), []);
  assert.deepEqual(matchingModels(rows, "", "4"), []);
});

test("download sizes use decimal units for files smaller and larger than 1 GB", () => {
  assert.equal(downloadSize(396_705_472), "397 MB");
  assert.equal(downloadSize(1_000_000_000), "1 GB");
  assert.equal(downloadSize(1_117_320_736), "1.12 GB");
});

test("every linked static file ships, including full-size native window captures", () => {
  const root = new URL("./public/", import.meta.url);
  for (const page of ["index.html", "404.html", "style.css"]) {
    const source = readFileSync(new URL(page, root), "utf8");
    const references = source.matchAll(/(?:src=|href=|url\()"\/([^"/][^"]*)"/g);
    for (const [, file] of references) {
      if (file === "download/beta") continue; // Dynamically served by the Worker.
      assert.ok(readFileSync(new URL(file, root)).length > 0, file);
    }
  }
});
