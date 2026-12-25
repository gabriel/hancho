// Follow the same channel redirect as the buttons without fetching the DMG.
const download = document.querySelector('a.button[href^="/download"]');
try {
  const response = await fetch(download.href, { method: "HEAD", cache: "no-store" });
  const bytes = Number(response.headers.get("Content-Length"));
  if (response.ok && response.headers.get("Content-Type") === "application/x-apple-diskimage"
      && Number.isSafeInteger(bytes) && bytes > 0) {
    for (const label of document.querySelectorAll("[data-download-size]")) {
      label.textContent = (bytes / 1_000_000).toFixed(1) + " MB";
    }
  }
} catch {
  // Leave the download links and system requirements usable offline.
}
