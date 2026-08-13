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
  assert.equal(status.json.serviceVersion, "1.1.1");
  assert.equal(status.json.bind, new URL(baseUrl).host);
  assert.equal(status.json.staticReady, true);
  assert.equal(status.json.diagnostics.enabled, true);
  assert.equal(status.json.diagnostics.writeHealthy, true);
  assert.equal(status.json.archive.accounts, 0);
  assert.equal(status.json.archive.records, 0);
  assert.equal(status.json.archive.games.hk4e.records, 0);
  assert.equal(status.json.archive.games.hkrpg.records, 0);
  assert.equal(status.json.archive.games.nap.records, 0);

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

  const statusAfterFirstImport = await expectJson("/api/status");
  assert.equal(statusAfterFirstImport.response.status, 200);
  assert.equal(statusAfterFirstImport.json.archive.accounts, 3);
  assert.equal(statusAfterFirstImport.json.archive.records, 3);
  assert.equal(statusAfterFirstImport.json.archive.games.hk4e.records, 1);
  assert.equal(statusAfterFirstImport.json.archive.games.hkrpg.records, 1);
  assert.equal(statusAfterFirstImport.json.archive.games.nap.records, 1);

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
  const canonicalHk4eTypes = new Set(["100", "200", "301", "302", "500"]);
  for (const game of ["hk4e", "hkrpg", "nap"]) {
    for (const account of uigf.json[game] ?? []) {
      for (const item of account.list) {
        assert.equal(typeof item.item_id, "string", `${game} item_id must be a string`);
        assert.notEqual(item.item_id.trim(), "", `${game} item_id must not be empty`);
        if (game === "hk4e") {
          assert.equal(canonicalHk4eTypes.has(item.uigf_gacha_type), true);
          assert.equal(
            item.uigf_gacha_type,
            item.gacha_type === "400" ? "301" : item.gacha_type,
          );
        }
        if (game === "hkrpg") {
          assert.equal(typeof item.gacha_id, "string");
          assert.notEqual(item.gacha_id.trim(), "");
        }
      }
    }
  }

  const exportedRoundTrip = await expectJson("/api/import", {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json" },
    body: JSON.stringify(uigf.json),
  });
  assert.equal(exportedRoundTrip.response.status, 200);
  assert.equal(exportedRoundTrip.json.added, 0);
  assert.equal(exportedRoundTrip.json.total, 3);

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

  const statusAfterMultiAccountImport = await expectJson("/api/status");
  assert.equal(statusAfterMultiAccountImport.response.status, 200);
  assert.equal(statusAfterMultiAccountImport.json.archive.accounts, 4);
  assert.equal(statusAfterMultiAccountImport.json.archive.records, 8);
  assert.equal(statusAfterMultiAccountImport.json.archive.games.hk4e.accounts, 2);
  assert.equal(statusAfterMultiAccountImport.json.archive.games.hk4e.records, 6);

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

  const clientDiagnostic = await expectJson("/api/diagnostics/client-error", {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json" },
    body: JSON.stringify({
      code: "smoke.client_error",
      message: `UI test authkey=${secret}`,
      context: "service_smoke",
    }),
  });
  assert.equal(clientDiagnostic.response.status, 200);
  assert.equal(clientDiagnostic.json.ok, true);
  assert.match(clientDiagnostic.json.diagnosticId, /^[a-f0-9]{12}$/);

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
