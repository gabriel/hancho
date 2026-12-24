import assert from "node:assert/strict";
import { test } from "node:test";
import worker from "./worker.js";

const beta = "Hancho-0.1.0-beta.1.dmg";
const url = "/updates/" + beta;
function item(build, file) {
  return '<item><sparkle:version>' + build + '</sparkle:version><enclosure length="6" url="https://hancho.app/updates/' + file + '"/></item>';
}

function site(xml = item(2, beta)) {
  const data = new Map([["appcast.xml", xml], [url.slice(1), "abcdef"], ["updates/private", "private"]]);
  const bucket = {
    async head(key) {
      if (data.has(key)) return { size: data.get(key).length, httpEtag: '"opaque"' };
    },
    async get(key, { range } = {}) {
      if (!data.has(key)) return;
      const raw = data.get(key);
      const body = range ? raw.slice(range.offset, range.offset + range.length) : raw;
      return { ...await this.head(key), body, text: () => body };
    },
  };
  return (path, headers, method = "GET") =>
    worker.fetch(new Request("https://hancho.app" + path, { method, headers }), { UPDATES: bucket });
}

test("serve the signed feed intact and use its newest image for each channel", async () => {
  const xml = item(2, beta) + item(4, "Hancho-0.2.0-beta.1.dmg") + item(3, "Hancho-0.1.0.dmg");
  const fetch = site(xml);
  const feed = await fetch("/appcast.xml");
  assert.match(feed.headers.get("Cache-Control"), /no-store/);
  assert.equal(await feed.text(), xml);
  for (const path of ["/download", "/download/release"]) {
    assert.equal((await fetch(path)).headers.get("Location"), "/updates/Hancho-0.1.0.dmg");
  }
  assert.equal((await fetch("/download/beta")).headers.get("Location"), "/updates/Hancho-0.2.0-beta.1.dmg");
  assert.equal((await site()("/download")).headers.get("Location"), url);
  assert.equal((await site()("/download/release")).status, 404);
  assert.equal((await site(item(3, "//other.example/test.dmg"))("/download")).status, 404);
});

test("a disk image supports HEAD, full downloads and resumed transfers", async () => {
  const fetch = site();
  const head = await fetch(url, {}, "HEAD");
  assert.equal(head.headers.get("Content-Length"), "6");
  assert.equal(head.headers.get("Content-Disposition"), 'attachment; filename="' + beta + '"');
  assert.equal(await head.text(), "");
  assert.equal(await (await fetch(url)).text(), "abcdef");
  for (const [Range, result, bounds] of [["bytes=1-2", "bc", "1-2"], ["bytes=4-", "ef", "4-5"], ["bytes=-3", "def", "3-5"]]) {
    const response = await fetch(url, { Range });
    assert.equal(response.status, 206);
    assert.equal(response.headers.get("Content-Range"), "bytes " + bounds + "/6");
    assert.equal(await response.text(), result);
  }
  assert.equal((await fetch(url, { Range: "bytes=6-" })).status, 416);
  assert.equal((await fetch(url, { Range: "bytes=4-", "If-Range": '"old"' })).status, 200);
});

test("the download endpoint cannot list, write or read unrelated bucket objects", async () => {
  const fetch = site();
  for (const path of ["/updates/", "/updates/private", "/updates/Hancho-0.2.0.dmg"]) {
    assert.equal((await fetch(path)).status, 404);
  }
  assert.equal((await fetch(url, {}, "PUT")).status, 405);
});
