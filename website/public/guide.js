import { downloadSize, matchingModels } from "./catalog.js";

const catalog = document.querySelector("#catalog");
const search = document.querySelector("#search");
const memory = document.querySelector("#memory");
const count = document.querySelector("#count");
const empty = document.querySelector("#empty");
const reset = document.querySelector("#reset");
const expand = document.querySelector("#expand");
const table = catalog.querySelector("table");
const body = table.querySelector("tbody");
const pageSize = 6;

function makeRow(model) {
  const row = document.createElement("tr");
  const name = document.createElement("th");
  name.scope = "row";
  name.textContent = model.name;
  const tokens = model.tokens.toLocaleString("en-US");
  const detail = document.createElement("small");
  detail.textContent = tokens + " max tokens";
  name.append(detail);
  row.append(name);
  for (const value of [model.memory + " GB", downloadSize(model.bytes), tokens]) {
    row.insertCell().textContent = value;
  }
  return row;
}

function enableGuide(models) {
  const sizes = new Set([4, 8, 12, 16, 18, 24, 32, 36, 48, 64, 96, 128, ...models.map(m => m.memory)]);
  for (const size of [...sizes].sort((a, b) => a - b)) {
    memory.add(new Option(size + " GB", size));
  }

  function render(showAll = false) {
    const matches = matchingModels(models, search.value, memory.value);
    const visible = showAll ? matches : matches.slice(0, pageSize);
    body.replaceChildren(...visible.map(makeRow));
    empty.hidden = matches.length !== 0;
    table.hidden = !empty.hidden;
    count.textContent = matches.length + (matches.length === 1 ? " model" : " models");
    reset.hidden = !(search.value || memory.value);
    expand.hidden = matches.length <= pageSize;
    expand.textContent = showAll ? "Show fewer models" : "Show all " + matches.length + " models";
    expand.setAttribute("aria-expanded", String(showAll));
  }

  search.addEventListener("input", () => render());
  memory.addEventListener("change", () => render());
  reset.addEventListener("click", () => {
    search.value = "";
    memory.value = "";
    render();
    search.focus();
  });
  expand.addEventListener("click", () => {
    const showAll = expand.getAttribute("aria-expanded") !== "true";
    render(showAll);
    if (!showAll) search.focus();
  });
  render();
  document.querySelector("#unavailable").hidden = true;
  catalog.hidden = false;
}

try {
  const response = await fetch("/models.json");
  if (!response.ok) throw new Error("Catalog request returned " + response.status);
  enableGuide(await response.json());
} catch {
  // Keep the direct catalog link and the in-app alternative visible.
  document.querySelector("#unavailable").prepend("The interactive guide couldn’t load. ");
}
