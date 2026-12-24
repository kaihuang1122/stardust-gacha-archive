import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import {
  ALL_ACCOUNTS,
  getAccountKey,
  getScopedAccounts,
  getScopedRecords,
  loadUidHidden,
  maskUid,
  normalizeAccountFilter,
  saveUidHidden,
} from "../app/lib/accounts";
import { scopeArchiveForUigf } from "../app/lib/export-scope";
import { getItemLabel, setItemIndex, type ItemIndex } from "../app/lib/items";
import { getMonthlyBuckets, getPityEvents, getPoolSummaries } from "../app/lib/stats";
import {
  describeSyncProgress,
  describeSyncResults,
  getSyncWarning,
  readSyncResponse,
  type SyncProgress,
} from "../app/lib/sync";
import {
  getPityCap,
  getPoolLabel,
  getRarityLabel,
  getRecordPoolLabel,
  isHighRarity,
  isMidRarity,
} from "../app/lib/types";
import {
  archiveFromUigf,
  countMissingItemIds,
  countUnsupportedRecords,
  mergeArchives,
  parseUigf,
  toCsv,
  toUigf,
} from "../app/lib/uigf";
import { checkForUpdates, loadUpdateSettings, saveUpdateSettings, type UpdateState } from "../app/lib/updates";
import { APP_VERSION } from "../app/lib/version";

function fixture() {
  return {
    info: {
      export_timestamp: "1785772800",
      export_app: "資料層測試",
      export_app_version: "1.0.0",
      version: "v4.2",
    },
    hk4e: [{
      uid: "900000001",
      timezone: 8,
      lang: "zh-tw",
      list: [{
        uigf_gacha_type: "301",
        gacha_type: "301",
        item_id: "10000089",
        count: "2",
        time: "2026-08-01 12:00:00",
        name: "測試角色",
        item_type: "角色",
        rank_type: "5",
        id: "1736000000000000001",
      }],
    }],
    hkrpg: [{
      uid: "800000001",
      timezone: 8,
      lang: "zh-tw",
      list: [{
        gacha_id: "test-11",
        gacha_type: "11",
        item_id: "1308",
        count: "1",
        time: "2026-08-02 12:00:00",
        name: "測試角色",
        item_type: "角色",
        rank_type: "5",
        id: "1736000000000000002",
      }],
    }],
    nap: [{
      uid: "1300000001",
      timezone: 8,
      lang: "zh-tw",
      list: [{
        gacha_id: "test-2",
        gacha_type: "2",
        item_id: "1211",
        count: "1",
        time: "2026-08-03 12:00:00",
        name: "測試代理人",
        item_type: "代理人",
        rank_type: "4",
        id: "1736000000000000003",
      }],
    }],
  };
}

function clone<T>(value: T): T {
  return JSON.parse(JSON.stringify(value)) as T;
}

test("strictly parses and round-trips all three UIGF games", () => {
  const normalized = parseUigf(fixture());
  const archive = archiveFromUigf(normalized, "import");
  assert.equal(archive.records.length, 3);
  assert.equal(archive.accounts.length, 3);
  assert.equal(archive.records.find((record) => record.game === "hk4e")?.count, "2");

  const zzz = archive.records.find((record) => record.game === "nap");
  assert.ok(zzz);
  assert.equal(isHighRarity(zzz), true);
  assert.equal(isMidRarity(zzz), false);
  assert.equal(getRarityLabel(zzz), "S");
  assert.equal(getPityEvents(archive.records).some((event) => event.record.game === "nap"), true);

  const exported = toUigf(archive);
  assert.equal(exported.hk4e?.[0].list[0].count, "2");
  assert.equal(exported.hkrpg?.[0].list[0].gacha_id, "test-11");
});

test("keeps Genshin records whose item is not in the index yet, and still exports them", () => {
  const input = clone(fixture());
  input.hk4e[0].list[0].item_id = "";

  for (const source of ["service", "import"] as const) {
    const archive = archiveFromUigf(input, source);
    assert.equal(archive.records.length, 3);
    assert.equal(archive.records.find((record) => record.game === "hk4e")?.itemId, "");
    assert.equal(countMissingItemIds(archive.records), 1);
    assert.equal(toUigf(archive).hk4e?.[0].list[0].item_id, "");
  }

  // Without a name there is nothing to look the id up with later.
  const nameless = clone(input);
  delete (nameless.hk4e[0].list[0] as { name?: string }).name;
  assert.throws(() => parseUigf(nameless), /hk4e\[0\]\.list\[0\]\.item_id.*必須是非空字串/);

  // Only Genshin's API omits ids. Elsewhere an empty one means a damaged file.
  const starRail = clone(fixture());
  starRail.hkrpg[0].list[0].item_id = "";
  assert.throws(() => parseUigf(starRail), /hkrpg\[0\]\.list\[0\]\.item_id.*必須是非空字串/);
});

test("never lets a file with only ids degrade a stored record", () => {
  const full = archiveFromUigf(fixture(), "service");
  const idsOnly = fixture();
  for (const game of ["hk4e", "hkrpg", "nap"] as const) {
    for (const record of idsOnly[game][0].list as Partial<Record<string, string>>[]) {
      delete record.name;
      delete record.item_type;
      delete record.rank_type;
    }
  }
  const sparse = archiveFromUigf(idsOnly, "import");
  assert.deepEqual(mergeArchives(full, sparse).records, full.records);
  assert.deepEqual(mergeArchives(sparse, full).records, full.records);

  // On its own the rarity is unknown, which is not the same as three stars.
  assert.equal(getRarityLabel(sparse.records[0]), "—");
  assert.equal(sparse.records.some((record) => isHighRarity(record) || isMidRarity(record)), false);
  const exported = toUigf(sparse).hk4e![0].list[0];
  for (const field of ["name", "item_type", "rank_type"]) assert.equal(field in exported, false);
  assert.deepEqual(archiveFromUigf(toUigf(sparse), "import").records, sparse.records);
});

test("reports sections it cannot store instead of dropping them silently", () => {
  assert.equal(countUnsupportedRecords(fixture()), 0);
  assert.equal(countUnsupportedRecords({ ...fixture(), hk4e_ugc: [{ uid: "1", list: [{}, {}] }, { uid: "2", list: [{}] }] }), 3);
});

test("shows Traditional Chinese names without touching the stored record", async () => {
  const record = {
    id: "1", item_id: "20019", name: "调和", item_type: "光锥", rank_type: "3", count: "1",
    time: "2026-08-16 01:36:00", gacha_type: "1", gacha_id: "1001",
  };
  const archive = archiveFromUigf({
    info: { version: "v4.2", export_timestamp: "1786845360", export_app: "x", export_app_version: "1" },
    hkrpg: [{ uid: "800000001", timezone: 8, lang: "zh-cn", list: [record, { ...record, id: "2", item_id: "99999999", name: "新光锥" }] }],
  }, "import");
  assert.deepEqual(archive.records.map(getItemLabel)[0], { name: "调和", type: "光锥" }, "names without an index");
  setItemIndex(JSON.parse(await readFile(new URL("../local/metadata/item-index.json", import.meta.url), "utf8")) as ItemIndex);
  assert.deepEqual(archive.records.map(getItemLabel), [
    { name: "調和", type: "光錐" },
    { name: "新光锥", type: "光锥" },
  ]);
  const exported = toUigf(archive).hkrpg?.[0];
  assert.equal(exported?.lang, "zh-cn");
  assert.equal(exported?.list[0].name, "调和");
});

test("waits for the service to hear from GitHub, but not more often than needed", async (context) => {
  const answer: UpdateState = {
    checking: false, checkedAt: new Date().toISOString(), error: null, program: null, itemIndex: { version: "2027.01.13" },
  };
  const calls: string[] = [];
  const respondWith = (...states: Partial<UpdateState>[]) => {
    calls.length = 0;
    context.mock.method(globalThis, "fetch", async (path: string, init: RequestInit) => {
      calls.push(`${init.method} ${path}`);
      return Response.json({ ...answer, ...states.shift() });
    });
  };
  const [get, post] = ["GET /api/updates", "POST /api/updates/check"];

  respondWith({ checkedAt: null, itemIndex: null }, { checking: true }, { checking: true }, {});
  assert.deepEqual(await checkForUpdates(false), answer);
  assert.deepEqual(calls, [get, post, get, get]);

  respondWith({});
  await checkForUpdates(false);
  assert.deepEqual(calls, [get], "a recent answer is enough");
  respondWith({}, {});
  await checkForUpdates(true);
  assert.deepEqual(calls, [get, post], "asking by hand always asks GitHub");
  for (const stale of [{ checkedAt: "2026-12-01T00:00:00Z" }, { error: { code: "x", message: "offline" } }]) {
    respondWith(stale, {});
    await checkForUpdates(false);
    assert.deepEqual(calls, [get, post], JSON.stringify(stale));
  }
});

function replaceStorage(): Map<string, string> {
  const store = new Map<string, string>();
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: { getItem: (key: string) => store.get(key) ?? null, setItem: (key: string, value: string) => store.set(key, value) },
  });
  return store;
}

test("shows UIDs until the player hides them, and remembers it", () => {
  replaceStorage();
  assert.equal(loadUidHidden(), false);
  saveUidHidden(true);
  assert.equal(loadUidHidden(), true);
  saveUidHidden(false);
  assert.equal(loadUidHidden(), false);
});

test("remembers whether to look for updates", () => {
  const store = replaceStorage();
  assert.deepEqual(loadUpdateSettings(), { automatic: true, skippedVersion: "" });
  saveUpdateSettings({ automatic: false, skippedVersion: "1.4.0" });
  assert.deepEqual(loadUpdateSettings(), { automatic: false, skippedVersion: "1.4.0" });
  store.forEach((_, key) => store.set(key, "{"));
  assert.deepEqual(loadUpdateSettings(), { automatic: true, skippedVersion: "" });
});

test("supports the pools added in 2026 and pools it has never heard of", () => {
  const input = clone(fixture());
  const [genshin] = input.hk4e[0].list;
  Object.assign(genshin, { gacha_type: "500", uigf_gacha_type: "500", op_gacha_type: "5001" });
  const chronicled = { ...clone(genshin), id: "1736000000000000011" };
  delete (chronicled as { op_gacha_type?: string }).op_gacha_type;
  const future = { ...clone(genshin), id: "1736000000000000012", gacha_type: "700", uigf_gacha_type: "700" };
  input.hk4e[0].list.push(chronicled, future);
  const [zzz] = input.nap[0].list;
  zzz.gacha_type = "102";
  input.nap[0].list.push({ ...clone(zzz), id: "1736000000000000013", gacha_type: "13001" });

  const archive = archiveFromUigf(input, "service");
  const label = (id: string) => getRecordPoolLabel(archive.records.find((record) => record.id === id)!);
  assert.equal(label("1736000000000000001"), "溯光祈願");
  assert.equal(label("1736000000000000011"), "集錄祈願");
  assert.equal(label("1736000000000000012"), "卡池 700");
  assert.equal(label("1736000000000000003"), "獨家重映");
  assert.equal(label("1736000000000000013"), "音擎回響");

  // Lightrace and Chronicled Wish share one pity counter, so they are one pool.
  const shared = getPoolSummaries(archive.records).filter((pool) => pool.type === "500");
  assert.equal(shared.length, 1);
  assert.equal(shared[0].total, 2);
  assert.equal(shared[0].label, "集錄／溯光祈願");
  assert.equal(getPoolLabel("nap", "102"), "獨家重映");
  assert.equal(getPityCap("nap", "102"), 90);
  assert.equal(getPityCap("nap", "103"), 80);

  const exported = toUigf(archive);
  assert.equal(exported.hk4e?.[0].list.find((item) => item.id === "1736000000000000001")?.op_gacha_type, "5001");
  assert.equal("op_gacha_type" in exported.hk4e![0].list.find((item) => item.id === "1736000000000000011")!, false);
  assert.equal(exported.nap?.[0].list.find((item) => item.id === "1736000000000000013")?.gacha_type, "103");
});

test("normalizes legacy Genshin pool 400 and merges duplicate account blocks", () => {
  const input = fixture();
  input.hk4e[0].list[0].gacha_type = "400";
  input.hk4e[0].list[0].uigf_gacha_type = "400";
  const second = clone(input.hk4e[0]);
  second.list[0].id = "1736000000000000004";
  second.list[0].time = "2026-08-04 12:00:00";
  input.hk4e.push(second);

  const normalized = parseUigf(input);
  assert.equal(normalized.hk4e?.[0].list[0].uigf_gacha_type, "301");
  const archive = archiveFromUigf(normalized, "import");
  assert.equal(archive.accounts.filter((account) => account.game === "hk4e").length, 1);
  assert.equal(archive.records.filter((record) => record.game === "hk4e").length, 2);
});

test("keeps same-game accounts separate and scopes every record by game plus UID", () => {
  const input = fixture();
  const second = clone(input.hk4e[0]);
  second.uid = "900000002";
  second.list[0].name = "第二帳號角色";
  second.list[0].time = "2026-08-04 12:00:00";
  input.hk4e.push(second);

  const archive = archiveFromUigf(parseUigf(input), "import");
  const accountKey = getAccountKey({ game: "hk4e", uid: "900000002" });
  const scopedRecords = getScopedRecords(archive.records, "hk4e", accountKey);
  const scopedAccounts = getScopedAccounts(archive.accounts, "hk4e", accountKey);

  assert.equal(archive.records.filter((record) => record.game === "hk4e").length, 2);
  assert.equal(archive.accounts.filter((account) => account.game === "hk4e").length, 2);
  assert.equal(scopedRecords.length, 1);
  assert.equal(scopedRecords[0].name, "第二帳號角色");
  assert.equal(scopedAccounts.length, 1);
  assert.equal(scopedAccounts[0].uid, "900000002");
  assert.equal(maskUid(scopedAccounts[0].uid), "900•••02");
  assert.equal(normalizeAccountFilter(accountKey, archive.accounts, "hkrpg"), ALL_ACCOUNTS);
  assert.equal(getPityEvents(archive.records)[0].record.uid, "900000002");
  assert.equal(
    getPoolSummaries(archive.records).some((pool) => pool.uid === "900000002"),
    true,
  );
});

test("scopes UIGF exports by all data, current game, or exact account", () => {
  const input = fixture();
  const second = clone(input.hk4e[0]);
  second.uid = "900000002";
  second.list[0].name = "Second account five star";
  second.list[0].time = "2026-08-04 12:00:00";

  const lowerRarity = clone(second.list[0]);
  lowerRarity.id = "1736000000000000005";
  lowerRarity.item_id = "10000001";
  lowerRarity.name = "Unrelated search term";
  lowerRarity.rank_type = "3";
  lowerRarity.time = "2026-08-04 12:01:00";
  second.list.push(lowerRarity);
  input.hk4e.push(second);

  const archive = archiveFromUigf(parseUigf(input), "import");
  const accountKey = getAccountKey({ game: "hk4e", uid: "900000002" });

  const all = scopeArchiveForUigf(archive, { kind: "all" });
  assert.equal(all, archive);

  const game = scopeArchiveForUigf(archive, { kind: "game", game: "hk4e" });
  assert.equal(game.accounts.length, 2);
  assert.equal(game.records.length, 3);
  assert.equal(game.accounts.every((account) => account.game === "hk4e"), true);
  assert.equal(game.records.every((record) => record.game === "hk4e"), true);
  assert.equal(game.records.some((record) => record.rank === 3), true);
  const gameExport = toUigf(game);
  assert.deepEqual(gameExport.hk4e?.map((account) => account.uid), [
    "900000001",
    "900000002",
  ]);
  assert.equal(gameExport.hkrpg, undefined);
  assert.equal(gameExport.nap, undefined);

  const account = scopeArchiveForUigf(archive, {
    kind: "account",
    account: accountKey,
  });
  assert.equal(account.accounts.length, 1);
  assert.equal(account.records.length, 2);
  assert.equal(account.accounts[0].uid, "900000002");
  assert.equal(account.records.every((record) => record.uid === "900000002"), true);
  assert.equal(account.records.some((record) => record.rank === 3), true);
  const accountExport = toUigf(account);
  assert.equal(accountExport.hk4e?.length, 1);
  assert.equal(accountExport.hk4e?.[0].uid, "900000002");
  assert.equal(accountExport.hk4e?.[0].list.length, 2);
  assert.equal(accountExport.hkrpg, undefined);
  assert.equal(accountExport.nap, undefined);
});

test("rejects lossy IDs, invalid dates, pool types, and missing Star Rail gacha_id", () => {
  const numericId = clone(fixture());
  (numericId.nap[0].list[0] as { id: unknown }).id = 1736000000000000000;
  assert.throws(() => parseUigf(numericId), /不可使用可能失真的 JSON 數字/);

  const invalidDate = clone(fixture());
  invalidDate.hk4e[0].list[0].time = "2026-02-30 12:00:00";
  assert.throws(() => parseUigf(invalidDate), /日期時間必須有效/);

  const invalidPool = clone(fixture());
  invalidPool.nap[0].list[0].gacha_type = "standard";
  assert.throws(() => parseUigf(invalidPool), /gacha_type.*必須是只含數字的字串/);

  const mismatchedPool = clone(fixture());
  mismatchedPool.hk4e[0].list[0].uigf_gacha_type = "302";
  assert.throws(() => parseUigf(mismatchedPool), /與 gacha_type 所代表的卡池不一致/);

  const missingGachaId = clone(fixture());
  delete (missingGachaId.hkrpg[0].list[0] as { gacha_id?: string }).gacha_id;
  assert.throws(() => parseUigf(missingGachaId), /gacha_id.*必須是非空字串/);
});

test("preserves spreadsheet identifiers and blocks ordinary CSV formulas", () => {
  const archive = archiveFromUigf(fixture(), "import");
  archive.records[0].name = "=HYPERLINK(\"https://example.invalid\")";
  const csv = toCsv(archive.records);
  assert.match(csv, /"=""1736000000000000001"""/);
  assert.match(csv, /"=""10000089"""/);
  assert.match(csv, /"'=HYPERLINK/);
  assert.match(csv, /item_id,count,id/);
});

test("uses the correct pool reference caps and stable calendar months", () => {
  assert.equal(getPityCap("hk4e", "100"), 20);
  assert.equal(getPityCap("hk4e", "302"), 80);
  assert.equal(getPityCap("hkrpg", "2"), 50);
  assert.equal(getPityCap("hkrpg", "22"), 80);
  assert.equal(getPityCap("nap", "5"), 80);

  const archive = archiveFromUigf(fixture(), "import");
  archive.records[0].time = "2026-01-01 00:00:00";
  const months = getMonthlyBuckets([archive.records[0]], 3);
  assert.deepEqual(months.map((bucket) => bucket.key), ["2025-11", "2025-12", "2026-01"]);
});

function streamedResponse(lines: unknown[], cutAt: number[] = []): Response {
  const bytes = new TextEncoder().encode(lines.map((line) => `${JSON.stringify(line)}\n`).join(""));
  const cuts = [0, ...cutAt.filter((cut) => cut < bytes.length), bytes.length];
  return new Response(new ReadableStream({
    start(controller) {
      for (let i = 1; i < cuts.length; i += 1) controller.enqueue(bytes.slice(cuts[i - 1], cuts[i]));
      controller.close();
    },
  }), { headers: { "Content-Type": "application/x-ndjson; charset=utf-8" } });
}

test("reads sync progress however the network splits it", async () => {
  const progress: SyncProgress = {
    type: "progress", phase: "fetch", game: "hk4e", pool: "301", poolIndex: 3, poolCount: 5, page: 12, fetched: 240,
  };
  const result = {
    type: "result",
    ok: true,
    added: 7,
    results: [{ game: "hk4e", status: "partial", added: 7, error: { code: "x", message: "官方伺服器逾時。" } }],
  };
  // One byte per chunk also splits every multi-byte Chinese character.
  const everyByte = Array.from({ length: 600 }, (_, index) => index + 1);
  for (const cuts of [[], [40, 41, 200], everyByte]) {
    const seen: SyncProgress[] = [];
    const outcome = await readSyncResponse(
      streamedResponse([{ type: "progress", phase: "discover", game: "hk4e" }, progress, result], cuts),
      (event) => seen.push(event),
    );
    assert.deepEqual(seen.map((event) => event.phase), ["discover", "fetch"]);
    assert.equal(outcome.added, 7);
    assert.equal(outcome.results[0].error?.message, "官方伺服器逾時。");
  }
  assert.equal(describeSyncProgress(progress), "角色活動祈願 · 第 12 頁 · 已讀取 240 筆");
});

test("turns every way a sync can fail into a message", async () => {
  const ignore = () => undefined;
  await assert.rejects(
    readSyncResponse(streamedResponse([
      { type: "error", ok: false, diagnosticId: "abc123", error: { code: "gacha_url_expired", message: "網址已過期" } },
    ]), ignore),
    /網址已過期（診斷編號 abc123）/,
  );
  await assert.rejects(
    readSyncResponse(streamedResponse([{ type: "progress", phase: "discover", game: "nap" }]), ignore),
    /本機服務沒有回傳結果/,
  );
  await assert.rejects(
    readSyncResponse(Response.json({ ok: false, error: { message: "來源不符" } }, { status: 403 }), ignore),
    /來源不符/,
  );
});

test("summarises sync results and explains unfinished pools", () => {
  assert.equal(describeSyncResults([
    { game: "hk4e", status: "synced", added: 12 },
    { game: "hkrpg", status: "synced", added: 0 },
    { game: "nap", status: "not_found" },
  ]), "原神 +12、星穹鐵道已是最新、絕區零略過");
  assert.equal(getSyncWarning([{ game: "hk4e", status: "synced", added: 12 }]), null);
  assert.match(
    getSyncWarning([{ game: "hk4e", status: "partial", added: 3, error: { message: "官方伺服器逾時。" } }]) ?? "",
    /原神有卡池沒有讀完：官方伺服器逾時。.*再同步一次/,
  );
});

test("uses one version number everywhere", async () => {
  const read = (path: string) => readFile(new URL(`../${path}`, import.meta.url), "utf8");
  const [manifest, npmLock, service, mainForm, program, windowsManifest] = await Promise.all([
    read("package.json"),
    read("package-lock.json"),
    read("local/StarDustArchive.ps1"),
    read("desktop/MainForm.cs"),
    read("desktop/Program.cs"),
    read("desktop/app.manifest"),
  ]);
  const { version } = JSON.parse(manifest) as { version: string };
  assert.equal(APP_VERSION, version);
  assert.equal((JSON.parse(npmLock) as { version: string }).version, version);
  assert.match(service, new RegExp(`\\$script:ServiceVersion = "${version}"`));
  assert.match(mainForm, new RegExp(`ServiceVersion = "${version}"`));
  assert.match(program, new RegExp(`AssemblyFileVersion\\("${version}\\.0"\\)`));
  assert.match(windowsManifest, new RegExp(`version="${version}\\.0" name="StarDustArchive`));
});
