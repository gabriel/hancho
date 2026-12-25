const archive = /^Hancho-\d+\.\d+\.\d+(-beta\.[1-9]\d*)?\.dmg$/;
const noCache = { "Cache-Control": "no-store" };

function missing() {
  return new Response("Not found", { status: 404, headers: noCache });
}

// The signed appcast is the publication pointer. Only redirect to a versioned
// disk image in our own bucket, never to arbitrary links from release notes.
async function download(bucket, channel) {
  const feed = await bucket.get("appcast.xml");
  if (!feed) return missing();
  const latest = new Map();
  for (const [item] of (await feed.text()).matchAll(/<item>[\s\S]*?<\/item>/g)) {
    const build = Number(item.match(/<sparkle:version>(\d+)<\/sparkle:version>/)?.[1]);
    const name = item.match(/<enclosure\s[^>]*\burl="https:\/\/hancho\.app\/updates\/([^"]+)"/)?.[1];
    if (!Number.isSafeInteger(build) || !archive.test(name)) continue;
    const kind = name.includes("-beta.") ? "beta" : "release";
    if (build > (latest.get(kind)?.build ?? 0)) latest.set(kind, { build, name });
  }
  const target = channel ? latest.get(channel) : latest.get("release") ?? latest.get("beta");
  if (!target) return missing();
  return new Response(null, {
    status: 302,
    headers: { ...noCache, Location: "/updates/" + target.name },
  });
}

// Serve a single requested byte range, including open-ended and suffix ranges.
function byteRange(header, size) {
  const match = header.match(/^bytes=(\d*)-(\d*)$/);
  if (!match || (!match[1] && !match[2])) return null;
  const start = match[1] ? Number(match[1]) : Math.max(size - Number(match[2]), 0);
  const end = match[1] && match[2] ? Math.min(Number(match[2]), size - 1) : size - 1;
  return start <= end ? { offset: start, length: end - start + 1 } : null;
}

async function serve(request, bucket, key, isFeed) {
  const head = request.method === "HEAD";
  const headers = new Headers({
    "Content-Type": isFeed ? "application/xml; charset=utf-8" : "application/x-apple-diskimage",
    "Cache-Control": isFeed ? "no-store, no-transform" : "public, max-age=31536000, immutable, no-transform",
    "X-Content-Type-Options": "nosniff",
  });
  let range;
  if (!isFeed) {
    headers.set("Content-Disposition", 'attachment; filename="' + key.slice("updates/".length) + '"');
    headers.set("Accept-Ranges", "bytes");
    const requested = request.headers.get("Range");
    if (!head && requested) {
      const meta = await bucket.head(key);
      if (!meta) return missing();
      const validator = request.headers.get("If-Range");
      if (!validator || validator === meta.httpEtag) {
        range = byteRange(requested, meta.size);
        if (!range) {
          return new Response(null, {
            status: 416, headers: { ...noCache, "Content-Range": "bytes */" + meta.size },
          });
        }
        const end = range.offset + range.length - 1;
        headers.set("Content-Range", "bytes " + range.offset + "-" + end + "/" + meta.size);
      }
    }
  }
  const file = head ? await bucket.head(key) : await bucket.get(key, range ? { range } : undefined);
  if (!file) return missing();
  headers.set("ETag", file.httpEtag);
  headers.set("Content-Length", range?.length ?? file.size);
  return new Response(head ? null : file.body, { status: range ? 206 : 200, headers });
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (!["GET", "HEAD"].includes(request.method)) {
      return new Response(null, { status: 405, headers: { Allow: "GET, HEAD" } });
    }
    const link = path.match(/^\/download(?:\/(beta|release))?\/?$/);
    if (link) return download(env.UPDATES, link[1]);
    if (path === "/appcast.xml") return serve(request, env.UPDATES, "appcast.xml", true);
    if (path.startsWith("/updates/")) {
      if (!archive.test(path.slice("/updates/".length))) return missing();
      return serve(request, env.UPDATES, path.slice(1), false);
    }
    return env.ASSETS.fetch(request);
  },
};
