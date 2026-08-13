import assert from "node:assert/strict";
import test from "node:test";
import {
  ALL_ACCOUNTS,
  getAccountKey,
  getScopedAccounts,
  getScopedRecords,
  maskUid,
  normalizeAccountFilter,
} from "../app/lib/accounts";
import { scopeArchiveForUigf } from "../app/lib/export-scope";
import { getMonthlyBuckets, getPityEvents, getPoolSummaries } from "../app/lib/stats";
import {
  getPityCap,
  getRarityLabel,
  isHighRarity,
  isMidRarity,
} from "../app/lib/types";
import {
  archiveFromUigf,
  parseUigf,
  toCsv,
  toUigf,
} from "../app/lib/uigf";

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

test("loads legacy service records with an empty Genshin item_id but keeps UIGF boundaries strict", () => {
  const legacyServiceArchive = clone(fixture());
  legacyServiceArchive.hk4e[0].list[0].item_id = "";

  assert.throws(
    () => parseUigf(legacyServiceArchive),
    /hk4e\[0\]\.list\[0\]\.item_id.*必須是非空字串/,
  );
  assert.throws(
    () => archiveFromUigf(legacyServiceArchive, "import"),
    /item_id.*必須是非空字串/,
  );

  const archive = archiveFromUigf(legacyServiceArchive, "service");
  const genshin = archive.records.find((record) => record.game === "hk4e");
  assert.ok(genshin);
  assert.equal(genshin.itemId, "");
  assert.equal(archive.records.length, 3);
  assert.equal(archive.accounts.length, 3);
  assert.throws(
    () => toUigf(archive),
    /原神記錄 .* 尚未補齊 item_id，無法匯出有效 UIGF/,
  );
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
  invalidPool.nap[0].list[0].gacha_type = "5001";
  assert.throws(() => parseUigf(invalidPool), /不支援卡池類型/);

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
