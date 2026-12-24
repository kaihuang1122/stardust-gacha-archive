// Runs the real service from a temporary copy with its own empty data folder.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { request } from "node:http";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { fileURLToPath } from "node:url";

const baseUrl = "http://127.0.0.1:27183";
const originHeaders = { origin: baseUrl };
const projectRoot = fileURLToPath(new URL("..", import.meta.url));
const { version } = JSON.parse(await readFile(join(projectRoot, "package.json"), "utf8"));

async function answers() {
  return fetch(`${baseUrl}/api/status`).then((response) => response.ok, () => false);
}

async function startService(root) {
  assert.equal(await answers(), false, "port 27183 is in use; close StarDust Archive before testing");
  await mkdir(join(root, "local"));
  await cp(join(projectRoot, "local", "StarDustArchive.ps1"), join(root, "local", "StarDustArchive.ps1"));
  await cp(join(projectRoot, "local", "metadata"), join(root, "local", "metadata"), { recursive: true });
  await cp(join(projectRoot, "release", "app"), join(root, "release", "app"), { recursive: true });
  const child = spawn("powershell.exe", [
    "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
    "-File", join(root, "local", "StarDustArchive.ps1"), "-NoBrowser",
  ], { windowsHide: true, stdio: "ignore" });
  for (let attempt = 0; attempt < 150 && child.exitCode === null; attempt += 1) {
    if (await answers()) return child;
    await delay(100);
  }
  child.kill();
  throw new Error("the service did not start");
}

/** fetch() resolves "..", so odd paths need a raw request. */
function rawStatus(path, headers = {}) {
  return new Promise((resolve, reject) => {
    request({ host: "127.0.0.1", port: 27183, path, headers }, (response) => {
      response.resume();
      resolve(response.statusCode);
    }).on("error", reject).end();
  });
}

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

const sandbox = await mkdtemp(join(tmpdir(), "stardust-smoke-"));
const root = join(sandbox, "v2", "app");
let service;
try {
  await mkdir(root, { recursive: true });
  service = await startService(root);
  const status = await expectJson("/api/status");
  assert.equal(status.response.status, 200);
  assert.equal(status.json.ok, true);
  assert.equal(status.json.service, "StarDustArchive");
  assert.equal(status.json.serviceVersion, version);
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
  const policy = page.headers.get("content-security-policy") ?? "";
  for (const rule of ["default-src 'none'", "script-src 'self'", "frame-ancestors 'none'"]) assert.ok(policy.includes(rule), rule);

  // The page shows item names from here, and nothing asks GitHub by itself.
  const items = await expectJson("/api/items");
  assert.deepEqual(items.json, JSON.parse(await readFile(join(projectRoot, "local", "metadata", "item-index.json"), "utf8")));
  // Every picture is asked for once per version of the index.
  const image = await fetch(`${baseUrl}/item-images/hk4e/10000089?v=${items.json.version}`);
  assert.equal(image.status, 200);
  assert.equal(image.headers.get("content-type"), "image/avif");
  assert.match(image.headers.get("cache-control"), /immutable/);
  assert.equal(Buffer.from(await image.arrayBuffer()).toString("latin1", 4, 12), "ftypavif");
  assert.equal(await rawStatus("/item-images/hk4e/99999999"), 404);
  assert.equal(await rawStatus("/item-images/hk4e/10000089", { "sec-fetch-site": "cross-site" }), 403);
  const updates = await expectJson("/api/updates");
  assert.deepEqual(updates.json, { checking: false, checkedAt: null, error: null, program: null, itemIndex: null });
  const nothingNew = await expectJson("/api/updates/items", { method: "POST", headers: originHeaders });
  assert.equal(nothingNew.response.status, 409);
  const noGame = await expectJson("/api/link/copy", {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json" },
    body: JSON.stringify({ game: "../hk4e" }),
  });
  assert.equal(noGame.response.status, 400);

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

  // The page asks for progress lines. A failure is then the last line, not a status.
  const streamed = await fetch(`${baseUrl}/api/sync`, {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json", accept: "application/x-ndjson" },
    body: JSON.stringify({ game: "nap", url: `https://evil.example/?authkey=${secret}` }),
  });
  const streamText = await streamed.text();
  const streamLines = streamText.trim().split("\n").map((line) => JSON.parse(line));
  assert.equal(streamed.status, 200);
  assert.match(streamed.headers.get("content-type") ?? "", /application\/x-ndjson/);
  assert.equal(streamLines.at(-1).type, "error");
  assert.equal(streamLines.at(-1).ok, false);
  assert.doesNotMatch(streamText, new RegExp(secret));

  // Another website must not be able to start work or read records.
  for (const [path, method] of [
    ["/api/sync", "POST"],
    ["/api/import", "POST"],
    ["/api/import/previous", "POST"],
    ["/api/link/copy", "POST"],
    ["/api/updates/check", "POST"],
    ["/api/updates/items", "POST"],
    ["/api/shutdown", "POST"],
    ["/api/updates", "GET"],
    ["/api/items", "GET"],
    ["/api/archive", "GET"],
  ]) {
    const foreign = await fetch(`${baseUrl}${path}`, {
      method,
      headers: { origin: "https://evil.example", "content-type": "application/json" },
      body: method === "POST" ? "{}" : undefined,
    });
    assert.equal(foreign.status, 403, `${path} accepted a foreign origin`);
    await foreign.arrayBuffer();
  }
  // A web page can point its own host name at 127.0.0.1 and then counts as
  // same-origin, so the name itself has to be checked.
  for (const host of ["evil.example:27183", "127.0.0.1.evil.example:27183", "127.0.0.1:80"]) {
    assert.notEqual(await rawStatus("/api/archive", { host }), 200, `${host} was accepted`);
  }
  for (const path of ["/../../local/data/archive.json", "/..%2f..%2flocal%2fdata%2farchive.json", "/%5c..%5c..%5clocal%5cdata%5carchive.json"]) {
    assert.notEqual(await rawStatus(path), 200, `${path} left the web folder`);
  }

  // Browsers keep spare connections open. They must not hold up a request.
  const idle = await Promise.all([1, 2, 3].map(() => new Promise((resolve, reject) => {
    const socket = connect(27183, "127.0.0.1", () => resolve(socket)).on("error", reject);
  })));
  const started = performance.now();
  await expectJson("/api/status");
  assert.ok(performance.now() - started < 1500, "silent connections blocked the service");
  idle.forEach((socket) => socket.destroy());

  // One item the index does not know must not block a whole backup.
  const unknownItem = await expectJson("/api/import", {
    method: "POST",
    headers: { ...originHeaders, "content-type": "application/json" },
    body: await readFile(new URL("./fixtures/uigf-v4.2-empty-hk4e-item-id.json", import.meta.url), "utf8"),
  });
  assert.equal(unknownItem.response.status, 200);
  assert.equal(unknownItem.json.unresolved, 1);
  const exportWithUnknown = await expectJson("/api/export/uigf");
  assert.equal(exportWithUnknown.response.status, 200);

  // A new version starts empty; the older one sits in the folder next to it.
  const older = JSON.parse(await readFile(new URL("./fixtures/uigf-v4.2-multi-account.json", import.meta.url), "utf8"));
  for (const account of older.hk4e) account.uid = String(Number(account.uid) + 5000);
  const olderCount = older.hk4e.reduce((count, account) => count + account.list.length, 0);
  await mkdir(join(sandbox, "v1", "app", "local", "data"), { recursive: true });
  await writeFile(join(sandbox, "v1", "app", "local", "data", "archive.json"), JSON.stringify(older));
  const previous = await expectJson("/api/import/previous", { method: "POST", headers: originHeaders });
  assert.equal(previous.response.status, 200);
  assert.equal(previous.json.added, olderCount);
  assert.equal(previous.json.folders, 1);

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

  console.log("service smoke: status, import, exports, dedupe, diagnostics, static UI, item index, progress stream, foreign origins, foreign host names, path traversal, idle connections, unknown items, and older versions passed");
} finally {
  if (service) {
    await fetch(`${baseUrl}/api/shutdown`, { method: "POST", headers: originHeaders }).catch(() => undefined);
    for (let attempt = 0; attempt < 30 && service.exitCode === null; attempt += 1) await delay(100);
    if (service.exitCode === null) service.kill();
  }
  await rm(sandbox, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}
