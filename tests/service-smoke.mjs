import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const baseUrl = process.env.STARDUST_SMOKE_URL ?? "http://127.0.0.1:27183";
const originHeaders = { origin: baseUrl };

async function expectJson(path, init = {}) {
  const response = await fetch(`${baseUrl}${path}`, init);
  const text = await response.text();
  let json;
  try {
    json = JSON.parse(text);
  } catch {
    assert.fail(`${path} did not return JSON: ${text.slice(0, 200)}`);
  }
  return { response, json, text };
}

try {
  const status = await expectJson("/api/status");
  assert.equal(status.response.status, 200);
  assert.equal(status.json.ok, true);
  assert.equal(status.json.service, "StarDustArchive");
  assert.equal(status.json.serviceVersion, "1.0.5");
  assert.equal(status.json.bind, new URL(baseUrl).host);
  assert.equal(status.json.staticReady, true);
  assert.equal(status.json.diagnostics.enabled, true);
  assert.equal(status.json.diagnostics.writeHealthy, true);

  const page = await fetch(`${baseUrl}/`);
  const html = await page.text();
  assert.equal(page.status, 200);
  assert.match(html, /星塵檔案｜本機抽卡檔案館/);
  assert.match(html, /assets\/index-[\w-]+\.js/);

  const initial = await expectJson("/api/archive");
  assert.equal(initial.response.status, 200);
  assert.deepEqual(initial.json.hk4e, []);
  assert.deepEqual(initial.json.hkrpg, []);
  assert.deepEqual(initial.json.nap, []);

  const fixture = await readFile(new URL("./fixtures/uigf-v4.2.json", import.meta.url), "utf8");
  const importInit = {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json" },
    body: fixture,
  };
  const firstImport = await expectJson("/api/import", importInit);
  assert.equal(firstImport.response.status, 200);
  assert.equal(firstImport.json.added, 3);
  assert.equal(firstImport.json.total, 3);

  const secondImport = await expectJson("/api/import", importInit);
  assert.equal(secondImport.response.status, 200);
  assert.equal(secondImport.json.added, 0);
  assert.equal(secondImport.json.total, 3);

  const archive = await expectJson("/api/archive");
  assert.equal(archive.json.hk4e[0].list.length, 1);
  assert.equal(archive.json.hkrpg[0].list.length, 1);
  assert.equal(archive.json.nap[0].list.length, 1);

  const csvResponse = await fetch(`${baseUrl}/api/export/csv`);
  const csv = await csvResponse.text();
  assert.equal(csvResponse.status, 200);
  assert.match(csv, /"=""1736000000000000001"""/);
  assert.match(csv, /"=""10000089"""/);
  assert.match(csv, /item_id,count,id/);

  const uigf = await expectJson("/api/export/uigf");
  assert.equal(uigf.response.status, 200);
  assert.equal(uigf.json.info.version, "v4.2");
  assert.equal(uigf.json.nap[0].list[0].rank_type, "4");

  const multiAccountFixture = await readFile(
    new URL("./fixtures/uigf-v4.2-multi-account.json", import.meta.url),
    "utf8",
  );
  const multiAccountImport = await expectJson("/api/import", {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json" },
    body: multiAccountFixture,
  });
  assert.equal(multiAccountImport.response.status, 200);
  assert.equal(multiAccountImport.json.added, 5);
  assert.equal(multiAccountImport.json.total, 8);

  const multiAccountArchive = await expectJson("/api/archive");
  assert.equal(multiAccountArchive.json.hk4e.length, 2);
  assert.equal(
    multiAccountArchive.json.hk4e.filter((account) => (
      account.list.some((item) => item.id === "1736000000000001001")
    )).length,
    2,
  );

  const secret = "TOPSECRET-NOT-FOR-OUTPUT";
  const rejected = await expectJson("/api/sync", {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json" },
    body: JSON.stringify({
      game: "hk4e",
      url: `https://evil.example/gacha_info/api/getGachaLog?authkey=${secret}`,
    }),
  });
  assert.equal(rejected.response.status, 400);
  assert.doesNotMatch(rejected.text, new RegExp(secret));

  const diagnosticsResponse = await fetch(`${baseUrl}/api/diagnostics/download`, {
    headers: originHeaders,
  });
  const diagnostics = await diagnosticsResponse.text();
  assert.equal(diagnosticsResponse.status, 200);
  assert.match(diagnosticsResponse.headers.get("content-type") ?? "", /application\/x-ndjson/);
  assert.doesNotMatch(diagnostics, new RegExp(secret));
  for (const line of diagnostics.split(/\r?\n/).filter(Boolean)) JSON.parse(line);

  console.log("service smoke: status, multi-account import, diagnostics, static UI, dedupe, exports, and URL rejection passed");
} finally {
  try {
    await fetch(`${baseUrl}/api/shutdown`, { method: "POST", headers: originHeaders });
  } catch {
    // The loopback connection can close while the service exits.
  }
}
