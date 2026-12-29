const scenarios = {
  first: "A book swap guide, 35 input tokens. The first request after loading the model.",
  short: "A question about rainfall, 36 input tokens. The model is already warm.",
  long: "A restocking plan, 2,668 input tokens. The model reads a full inventory before answering.",
};

function median(rows, measure) {
  const values = rows.map(measure).sort((a, b) => a - b);
  const middle = Math.floor(values.length / 2);
  return (values[middle] + values[values.length - 1 - middle]) / 2;
}

function chart(id, models, measure, format) {
  const values = models.map(model => [median(model.hancho, measure), median(model.ollama, measure)]);
  const maximum = Math.max(...values.flat());
  const template = document.querySelector("#pair");
  document.getElementById(id).replaceChildren(...values.map((pair, index) => {
    const group = template.content.cloneNode(true);
    group.querySelector("h4").textContent = models[index].name;
    group.querySelectorAll(".bar").forEach((bar, i) => {
      bar.querySelector("rect").setAttribute("width", (100 * pair[i] / maximum).toFixed(2) + "%");
      bar.querySelector("strong").textContent = format(pair[i]);
      const trials = (i === 0 ? models[index].hancho : models[index].ollama).map(measure);
      bar.querySelector("small").textContent = format(Math.min(...trials)) + " – " + format(Math.max(...trials));
    });
    return group;
  }));
}

// Match the precision shown in the charts when applying a visitor’s limits.
const speed = reply => (reply.output - 1) * 1e9 / reply.generationNs;
const milliseconds = ns => ns < 1e9 ? Math.round(ns / 1e6) : Math.round(ns / 1e7) * 10;
const gib = bytes => (bytes / 2 ** 30).toFixed(2);

function shortlist(models, key) {
  const inputs = [...document.querySelectorAll("#limits input")];
  const output = document.querySelector("#limits output");
  if (inputs.some(input => input.validity?.valid === false)) {
    output.textContent = "Enter a number of zero or more for each limit.";
    return;
  }
  const [wait, rate, room] = inputs.map(input => input.value === "" ? null : Number(input.value));
  const matches = ["Hancho", "Ollama"].map(name => {
    const sizes = models.filter(model => {
      const runs = model[name.toLowerCase()];
      return (wait === null || milliseconds(median(runs, r => r[key].ttftNs)) <= wait)
        && (rate === null || Number(median(runs, r => speed(r[key])).toFixed(1)) >= rate)
        && (room === null || Number(gib(median(runs, r => r.after.freeAndCached))) >= room);
    }).map(model => model.name);
    const group = document.createElement("span");
    const label = document.createElement("strong");
    label.textContent = name;
    group.append(label, " ", sizes.join(", ") || "No matches");
    return group;
  });
  output.replaceChildren(...matches);
}

function compare(models) {
  const fieldset = document.querySelector("fieldset");
  const selected = () => fieldset.querySelector(":checked").value;
  function update() {
    const key = selected();
    document.getElementById("scenario").textContent = scenarios[key];
    chart("latency", models, r => r[key].ttftNs, ns =>
      ns < 1e9 ? milliseconds(ns) + " ms" : (milliseconds(ns) / 1000).toFixed(2) + " s");
    chart("speed", models, r => speed(r[key]), rate => rate.toFixed(1));
    shortlist(models, key);
  }

  chart("load", models, r => r.loadNs, ns => (ns / 1e9).toFixed(2) + " s");
  update();
  fieldset.addEventListener("change", update);
  document.querySelector("#limits").addEventListener("input", () => shortlist(models, selected()));
  fieldset.hidden = false;
  document.getElementById("charts").hidden = false;

  const tbody = document.querySelector("tbody");
  for (const model of models) {
    const tr = document.createElement("tr");
    const heading = document.createElement("th");
    heading.scope = "row";
    heading.textContent = model.name;
    tr.append(heading);
    const buffers = document.createElement("td");
    buffers.textContent = gib(median(model.hancho, r => r.modelBytes)) + " GiB";
    tr.append(buffers);
    for (const runs of [model.hancho, model.ollama]) {
      const cell = document.createElement("td");
      const before = gib(median(runs, r => r.before.freeAndCached));
      const after = document.createElement("strong");
      after.textContent = gib(median(runs, r => r.after.freeAndCached));
      cell.append(before + " → ", after);
      tr.append(cell);
    }
    tbody.append(tr);
  }
  document.getElementById("headroom").hidden = false;
}

async function readModel(link) {
  const response = await fetch(link.href);
  if (!response.ok) throw new Error("Missing results");
  const { runs, model } = await response.json();
  return {
    name: model.split("-")[1],
    hancho: runs.filter(r => r.engine === "hancho"),
    ollama: runs.filter(r => r.engine === "ollama"),
  };
}

try {
  compare(await Promise.all([...document.querySelectorAll("a[download]")].map(readModel)));
} catch {
  document.getElementById("scenario").innerHTML = 'Charts unavailable. <a href="#data">See the individual runs</a>.';
}
