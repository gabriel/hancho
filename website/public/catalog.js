export function matchingModels(models, search, memory) {
  const words = search.trim().toLowerCase().split(/\s+/);
  return models.filter(model =>
    (!memory || model.memory <= Number(memory)) &&
    words.every(word => model.name.toLowerCase().includes(word))
  );
}

export function downloadSize(bytes) {
  return bytes < 1_000_000_000
    ? Math.round(bytes / 1_000_000) + " MB"
    : Number((bytes / 1_000_000_000).toFixed(2)) + " GB";
}
