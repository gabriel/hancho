// Build static assets from the same Fritz revision as both native libraries.
// Fritz owns the catalog, row renderer, filters, sorting and mobile layout.
// This adapter selects Hancho's supported rows and adds Hancho navigation.
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { parseHTML } from "linkedom";

const fritz = join(process.env.HANCHO_DERIVED_DATA, "SourcePackages/checkouts/fritz");
const revision = readFileSync("project.yml", "utf8").match(/^    revision: ([a-f0-9]{40})$/m)[1];
if (execFileSync("git", ["-C", fritz, "rev-parse", "HEAD"], { encoding: "utf8" }).trim() !== revision) {
  throw new Error("Run mise setup to resolve the pinned Fritz checkout.");
}

const { serveModelCatalogPage } = await import(pathToFileURL(join(fritz, "website/model-catalog.mjs")));
const page = await serveModelCatalogPage(new Request("https://hancho.app/catalog"));
const { document } = parseHTML(await page.text());
const local = document.querySelector("#local");
const models = JSON.parse(execFileSync("cargo", ["run", "--quiet", "--locked", "--example", "site_catalog"]));
const rows = new Map([...local.querySelectorAll("tbody tr")].map(row => [row.dataset.modelId, row]));
const selected = models.map(model => {
  const row = rows.get(model.id);
  if (!row) throw new Error(`Missing Fritz catalog row for ${model.id}`);
  const details = row.querySelector(".metadata");
  const source = document.createElement("a");
  source.href = "https://huggingface.co/" + model.repository.split("/").map(encodeURIComponent).join("/");
  source.textContent = "Hugging Face";
  row.lastElementChild.replaceChildren(source);
  row.lastElementChild.dataset.value = source.textContent;
  const memory = document.createElement("p");
  memory.textContent = `Recommended Mac memory · ${model.memory_gb} GB`;
  details.querySelector("small").after(memory);
  // Test results are hosted by Fritz. The shared model's capabilities can
  // include features beyond Hancho's text-only chat.
  for (const link of details.querySelectorAll('a[href^="/local-model-results/"]')) {
    link.href = new URL(link.getAttribute("href"), "https://getfritz.app").href;
  }
  return row;
});
local.querySelector("tbody").replaceChildren(...selected);

// Only offer filters with meaningful choices for native Metal chat models.
const creators = new Set(models.map(model => model.family));
const capabilities = new Set(selected.flatMap(row => (row.dataset.capabilities ?? "").split(", ")));
for (const [name, choices] of [["creator", creators], ["capability", capabilities]]) {
  for (const option of local.querySelectorAll(`select[name="${name}"] option`)) {
    if (option.value && !choices.has(option.value)) option.remove();
  }
}
for (const button of local.querySelectorAll(".features button")) {
  if (!capabilities.has(button.getAttribute("value"))) button.remove();
}
local.querySelector('select[name="hardware"]').closest("label").remove();
for (const input of local.querySelectorAll('[name="source"], [name="type"]')) input.closest(".pills").remove();
document.querySelector("#remote").remove();
document.querySelector('.catalog-nav a[href="#remote"]').remove();
document.querySelector('.catalog-nav a[href="#local"] span').textContent = models.length;
local.querySelector(".catalog-note").remove();
local.querySelector(".capability-key p").textContent =
  "Capabilities describe the models and Fritz’s tests. Hancho runs text chat locally. It doesn’t call tools or process images. Open a model to see reasoning options, test results and technical details.";
local.querySelector(".catalog-note").textContent =
  "Context shows the published maximum. Hancho starts with up to 32,768 tokens and can grow to 262,144 for longer chats if the model and available memory allow. Est. RAM includes resident weights and the standard KV cache at the token count shown on hover. Leave room for runtime buffers and other apps.";

document.title = "Local model catalog · Hancho";
document.querySelector('link[rel="icon"]').href = "/hancho.png";
document.querySelector('link[href="/styles.css"]').remove();
document.head.insertAdjacentHTML("beforeend", `
  <link rel="canonical" href="https://hancho.app/catalog">
  <meta name="description" content="Compare local GGUF chat models for Hancho by download size, memory, context and capabilities.">
  <link rel="stylesheet" href="/hancho-catalog.css">`);
document.querySelector(".wordmark").outerHTML =
  '<a class="wordmark" href="/" aria-label="Hancho home"><img src="/hancho.png" width="36" height="36" alt="">Hancho</a>';
document.querySelector(".github").href = "https://github.com/gabriel/hancho";
document.querySelector(".json").href = "/models.json";

const assets = "website/public";
for (const file of ["catalog.css", "catalog.mjs"]) {
  writeFileSync(join(assets, file), readFileSync(join(fritz, "website/public", file)));
}
writeFileSync(join(assets, "catalog.html"), document.toString());
// Keep the original /models.json display fields for existing clients.
const json = models.map(model => ({
  ...model, bytes: model.size, memory: model.memory_gb, tokens: model.context,
})).sort((a, b) => a.memory - b.memory || a.bytes - b.bytes);
writeFileSync(join(assets, "models.json"), JSON.stringify(json, null, 2) + "\n");
