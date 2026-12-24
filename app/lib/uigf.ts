import { APP_VERSION } from "./version";
import type {
  AccountInfo,
  ArchiveState,
  GameKey,
  PullRecord,
  UigfAccount,
  UigfFile,
  UigfItem,
} from "./types";

const GAME_KEYS: GameKey[] = ["hk4e", "hkrpg", "nap"];
/** Pool types whose Genshin pair of fields must agree. Others are accepted as they are. */
const HK4E_KNOWN_TYPES = new Set(["100", "200", "301", "302", "400", "500"]);
/** ZZZ's own history page also uses these longer codes for the same pools. */
const NAP_POOL_ALIASES: Record<string, string> = {
  "1001": "1",
  "2001": "2",
  "3001": "3",
  "5001": "5",
  "12001": "102",
  "13001": "103",
};
const DIGITS = /^\d+$/;
const RECORD_ID = /^\d{1,19}$/;
const RECORD_TIME = /^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})$/;


function isObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function invalid(path: string, message: string): never {
  throw new Error(`${path}：${message}`);
}

function normalizeLang(value: unknown, path?: string): string {
  if (typeof value === "undefined") return "zh-tw";
  if (typeof value !== "string") invalid(path ?? "lang", "必須是字串");
  if (!value.trim()) return "zh-tw";
  const normalized = value.toLowerCase().replace("_", "-");
  if (normalized === "zh-tw" || normalized === "zh-hk") return "zh-tw";
  if (normalized === "zh-cn") return "zh-cn";
  return normalized;
}

function normalizeUid(value: unknown, path: string): string {
  if (typeof value === "string") {
    if (!value.trim()) invalid(path, "不可為空字串");
    return value.trim();
  }
  if (typeof value === "number" && Number.isSafeInteger(value)) return String(value);
  invalid(path, "必須是非空字串或不會失真的安全整數");
}

function normalizeTimezone(value: unknown, path: string): number {
  if (typeof value !== "number" || !Number.isInteger(value)) {
    invalid(path, "必須是整數");
  }
  return value;
}

function requiredString(value: unknown, path: string): string {
  if (typeof value !== "string" || !value.trim()) invalid(path, "必須是非空字串");
  return value.trim();
}

function optionalString(value: unknown, path: string): string | undefined {
  if (typeof value === "undefined") return undefined;
  if (typeof value !== "string") invalid(path, "若有提供，必須是字串");
  return value;
}

function optionalNonEmptyString(value: unknown, path: string): string | undefined {
  if (typeof value === "undefined") return undefined;
  return requiredString(value, path);
}

function optionalDigitString(value: unknown, path: string): string | undefined {
  if (typeof value === "undefined" || value === "") return undefined;
  if (typeof value !== "string" || !DIGITS.test(value)) {
    invalid(path, "若有提供，必須是只含數字的字串");
  }
  return value;
}

function isValidRecordTime(value: string): boolean {
  const match = value.match(RECORD_TIME);
  if (!match) return false;
  const [, yearText, monthText, dayText, hourText, minuteText, secondText] = match;
  const year = Number(yearText);
  const month = Number(monthText);
  const day = Number(dayText);
  const hour = Number(hourText);
  const minute = Number(minuteText);
  const second = Number(secondText);
  const date = new Date(0);
  date.setUTCFullYear(year, month - 1, day);
  date.setUTCHours(hour, minute, second, 0);
  return date.getUTCFullYear() === year
    && date.getUTCMonth() === month - 1
    && date.getUTCDate() === day
    && date.getUTCHours() === hour
    && date.getUTCMinutes() === minute
    && date.getUTCSeconds() === second;
}

function normalizeHk4eCanonicalType(value: string): string {
  return value === "400" ? "301" : value;
}

function normalizeRecord(game: GameKey, value: unknown, path: string): UigfItem {
  if (!isObject(value)) invalid(path, "每筆記錄都必須是物件");

  if (typeof value.id !== "string" || !RECORD_ID.test(value.id)) {
    invalid(`${path}.id`, "必須是 1–19 位數字字串；不可使用可能失真的 JSON 數字");
  }
  // Genshin's own API leaves item_id empty, so a record may arrive with only a
  // name. It is still a real pull; the local service fills the id in later.
  const hasName = [value.name, value.item_name].some(
    (name) => typeof name === "string" && name.trim(),
  );
  const itemId = game === "hk4e"
    && hasName
    && (
      typeof value.item_id === "undefined"
      || (typeof value.item_id === "string" && !value.item_id.trim())
    )
    ? ""
    : requiredString(value.item_id, `${path}.item_id`);
  const time = requiredString(value.time, `${path}.time`);
  if (!isValidRecordTime(time)) {
    invalid(`${path}.time`, "格式必須是 YYYY-MM-DD HH:mm:ss，且日期時間必須有效");
  }

  // Games keep adding pools. One this version has no name for is shown as
  // "卡池 N"; refusing it would lock the player out of the whole archive.
  const rawGachaType = requiredString(value.gacha_type, `${path}.gacha_type`);
  if (!DIGITS.test(rawGachaType)) invalid(`${path}.gacha_type`, "必須是只含數字的字串");
  const gachaType = game === "nap"
    ? NAP_POOL_ALIASES[rawGachaType] ?? rawGachaType
    : rawGachaType;

  const item: UigfItem = {
    id: value.id,
    item_id: itemId,
    time,
    gacha_type: gachaType,
  };

  const name = optionalString(value.name, `${path}.name`);
  const itemName = optionalString(value.item_name, `${path}.item_name`);
  const itemType = optionalString(value.item_type, `${path}.item_type`);
  const rankType = optionalDigitString(value.rank_type, `${path}.rank_type`);
  const count = optionalDigitString(value.count, `${path}.count`);
  if (typeof name !== "undefined") item.name = name;
  if (typeof itemName !== "undefined") item.item_name = itemName;
  if (typeof itemType !== "undefined") item.item_type = itemType;
  if (typeof rankType !== "undefined") item.rank_type = rankType;
  if (typeof count !== "undefined") item.count = count;

  if (game === "hk4e") {
    const rawCanonicalType = requiredString(
      value.uigf_gacha_type,
      `${path}.uigf_gacha_type`,
    );
    const canonicalType = normalizeHk4eCanonicalType(rawCanonicalType);
    if (!DIGITS.test(canonicalType)) {
      invalid(`${path}.uigf_gacha_type`, "必須是只含數字的字串");
    }
    if (
      HK4E_KNOWN_TYPES.has(gachaType)
      && canonicalType !== normalizeHk4eCanonicalType(gachaType)
    ) {
      invalid(`${path}.uigf_gacha_type`, "與 gacha_type 所代表的卡池不一致");
    }
    item.uigf_gacha_type = canonicalType;
    if (value.op_gacha_type === "5001") item.op_gacha_type = "5001";
    const gachaId = optionalNonEmptyString(value.gacha_id, `${path}.gacha_id`);
    if (gachaId) item.gacha_id = gachaId;
  } else if (game === "hkrpg") {
    item.gacha_id = requiredString(value.gacha_id, `${path}.gacha_id`);
  } else {
    const gachaId = optionalNonEmptyString(value.gacha_id, `${path}.gacha_id`);
    if (gachaId) item.gacha_id = gachaId;
  }

  return item;
}

function normalizeAccount(game: GameKey, value: unknown, index: number): UigfAccount {
  const path = `${game}[${index}]`;
  if (!isObject(value)) invalid(path, "帳號資料必須是物件");
  if (!Array.isArray(value.list)) invalid(`${path}.list`, "必須是陣列");

  return {
    uid: normalizeUid(value.uid, `${path}.uid`),
    timezone: normalizeTimezone(value.timezone, `${path}.timezone`),
    lang: normalizeLang(value.lang, `${path}.lang`),
    list: value.list.map((item, itemIndex) =>
      normalizeRecord(game, item, `${path}.list[${itemIndex}]`)),
  };
}

function normalizeExportTimestamp(value: unknown): string | number {
  if (typeof value === "undefined") return "0";
  if (typeof value === "string" && DIGITS.test(value)) return value;
  if (typeof value === "number" && Number.isSafeInteger(value) && value >= 0) return value;
  invalid("info.export_timestamp", "必須是非負整數或只含數字的字串");
}

function normalizeInfoString(value: unknown, fallback: string, path: string): string {
  if (typeof value === "undefined") return fallback;
  if (typeof value !== "string") invalid(path, "必須是字串");
  return value;
}

function legacyToUigf(input: Record<string, unknown>): Record<string, unknown> | null {
  const info = isObject(input.info) ? input.info : null;
  const list = Array.isArray(input.list) ? input.list : null;
  if (!info || !list) return null;

  const looksLikeStarRail = list.some(
    (item) => isObject(item) && "gacha_id" in item && !("uigf_gacha_type" in item),
  );
  const game: GameKey = looksLikeStarRail ? "hkrpg" : "hk4e";
  const timezone = info.region_time_zone ?? info.timezone ?? 8;

  return {
    info: {
      export_timestamp: Math.floor(Date.now() / 1000),
      export_app: "星塵檔案（舊格式轉換）",
      export_app_version: APP_VERSION,
      version: "v4.2",
    },
    [game]: [{
      uid: info.uid,
      timezone,
      lang: info.lang,
      list,
    }],
  };
}

const UNKNOWN_NAME = "未知項目";
const UNKNOWN_TYPE = "未知";

/** Orders decimal ids of any length by value, without losing digits to Number. */
export function compareIds(a: string, b: string): number {
  if (a.length !== b.length) return a.length - b.length;
  if (a === b) return 0;
  return a < b ? -1 : 1;
}

function accountToRecords(game: GameKey, account: UigfAccount): PullRecord[] {
  const uid = String(account.uid);
  return account.list.map((item) => ({
    id: item.id,
    uid,
    game,
    gachaType: item.gacha_type as string,
    uigfGachaType: game === "hk4e" ? item.uigf_gacha_type : undefined,
    opGachaType: item.op_gacha_type,
    gachaId: item.gacha_id,
    itemId: item.item_id as string,
    name: item.name || item.item_name || UNKNOWN_NAME,
    itemType: item.item_type || UNKNOWN_TYPE,
    rank: Number.parseInt(item.rank_type ?? "0", 10),
    count: item.count ?? "1",
    time: item.time,
  }));
}

/** Miliastra Wonderland records, a UIGF v4.2 section this app cannot store yet. */
export function countUnsupportedRecords(input: unknown): number {
  const accounts = isObject(input) && Array.isArray(input.hk4e_ugc) ? input.hk4e_ugc : [];
  return accounts.reduce<number>((count, account) => (
    isObject(account) && Array.isArray(account.list) ? count + account.list.length : count
  ), 0);
}

export function parseUigf(input: unknown): UigfFile {
  if (!isObject(input)) throw new Error("檔案不是有效的 JSON 物件");

  const source = legacyToUigf(input) ?? input;
  if (!isObject(source.info)) throw new Error("找不到 UIGF info 欄位");
  if (typeof source.info.version !== "string") {
    invalid("info.version", "必須是 UIGF 版本字串");
  }
  const version = source.info.version;
  if (!/^v4\.\d+$/.test(version)) {
    throw new Error(`目前可匯入 UIGF v4.x；偵測到 ${version || "未知版本"}`);
  }

  const result: UigfFile = {
    info: {
      export_timestamp: normalizeExportTimestamp(source.info.export_timestamp),
      export_app: normalizeInfoString(source.info.export_app, "未知工具", "info.export_app"),
      export_app_version: normalizeInfoString(
        source.info.export_app_version,
        "unknown",
        "info.export_app_version",
      ),
      version,
    },
  };

  for (const game of GAME_KEYS) {
    if (!(game in source)) continue;
    const accounts = source[game];
    if (!Array.isArray(accounts)) invalid(game, "必須是帳號陣列");
    result[game] = accounts.map((account, index) => (
      normalizeAccount(game, account, index)
    ));
  }

  return result;
}

export function archiveFromUigf(input: unknown, source: ArchiveState["source"]): ArchiveState {
  const uigf = parseUigf(input);
  const accountMap = new Map<string, AccountInfo>();
  const records: PullRecord[] = [];

  for (const game of GAME_KEYS) {
    for (const account of uigf[game] ?? []) {
      const accountInfo: AccountInfo = {
        game,
        uid: String(account.uid),
        timezone: account.timezone,
        lang: normalizeLang(account.lang),
      };
      accountMap.set(`${game}:${accountInfo.uid}`, accountInfo);
      records.push(...accountToRecords(game, account));
    }
  }

  const unique = new Map<string, PullRecord>();
  for (const record of records) unique.set(`${record.game}:${record.uid}:${record.id}`, record);

  const exportTimestamp = Number(uigf.info.export_timestamp);
  const exportedAt = new Date(exportTimestamp * 1000);
  return {
    records: [...unique.values()].sort((a, b) => compareIds(a.id, b.id)),
    accounts: [...accountMap.values()],
    updatedAt: Number.isNaN(exportedAt.getTime()) ? null : exportedAt.toISOString(),
    source,
  };
}

/** Never trades a known value for a blank: a file may hold nothing but ids. */
function mergeRecord(stored: PullRecord | undefined, incoming: PullRecord): PullRecord {
  if (!stored) return incoming;
  return {
    ...incoming,
    itemId: incoming.itemId || stored.itemId,
    name: incoming.name === UNKNOWN_NAME ? stored.name : incoming.name,
    itemType: incoming.itemType === UNKNOWN_TYPE ? stored.itemType : incoming.itemType,
    rank: incoming.rank || stored.rank,
    opGachaType: incoming.opGachaType ?? stored.opGachaType,
    gachaId: incoming.gachaId ?? stored.gachaId,
  };
}

export function mergeArchives(base: ArchiveState, incoming: ArchiveState): ArchiveState {
  const recordMap = new Map<string, PullRecord>();
  for (const record of [...base.records, ...incoming.records]) {
    const key = `${record.game}:${record.uid}:${record.id}`;
    recordMap.set(key, mergeRecord(recordMap.get(key), record));
  }

  const accountMap = new Map<string, AccountInfo>();
  for (const account of [...base.accounts, ...incoming.accounts]) {
    accountMap.set(`${account.game}:${account.uid}`, account);
  }

  return {
    records: [...recordMap.values()].sort((a, b) => compareIds(a.id, b.id)),
    accounts: [...accountMap.values()],
    updatedAt: incoming.updatedAt ?? new Date().toISOString(),
    source: incoming.source,
  };
}

/** Records UIGF wants an item_id for, but whose item is not in the index yet. */
export function countMissingItemIds(records: PullRecord[]): number {
  return records.reduce((count, record) => (record.itemId.trim() ? count : count + 1), 0);
}

function recordToUigfItem(record: PullRecord): UigfItem {
  const base: UigfItem = {
    id: record.id,
    item_id: record.itemId,
    count: record.count,
    time: record.time,
    gacha_type: record.gachaType,
  };
  // Optional in UIGF; leaving them out is honest when they are not known.
  if (record.name !== UNKNOWN_NAME) base.name = record.name;
  if (record.itemType !== UNKNOWN_TYPE) base.item_type = record.itemType;
  if (record.rank) base.rank_type = String(record.rank);

  if (record.game === "hk4e") {
    base.uigf_gacha_type = normalizeHk4eCanonicalType(
      record.uigfGachaType ?? record.gachaType,
    );
    if (record.opGachaType) base.op_gacha_type = record.opGachaType;
  }
  if (record.gachaId) base.gacha_id = record.gachaId;

  return base;
}

export function toUigf(archive: ArchiveState): UigfFile {
  const result: UigfFile = {
    info: {
      export_timestamp: String(Math.floor(Date.now() / 1000)),
      export_app: "星塵檔案",
      export_app_version: APP_VERSION,
      version: "v4.2",
    },
  };

  for (const game of GAME_KEYS) {
    const accountMap = new Map<string, AccountInfo>();
    for (const account of archive.accounts) {
      if (account.game === game) accountMap.set(account.uid, account);
    }
    const gameAccounts = [...accountMap.values()];
    if (!gameAccounts.length) continue;
    result[game] = gameAccounts.map((account) => ({
      uid: account.uid,
      timezone: account.timezone,
      lang: normalizeLang(account.lang),
      list: archive.records
        .filter((record) => record.game === game && record.uid === account.uid)
        .sort((a, b) => compareIds(a.id, b.id))
        .map(recordToUigfItem),
    }));
  }

  return result;
}

export function toCsv(records: PullRecord[]): string {
  const header = [
    "game",
    "uid",
    "time",
    "pool",
    "rank",
    "name",
    "item_type",
    "item_id",
    "count",
    "id",
  ];
  const excelText = (value: string): string => DIGITS.test(value) ? `="${value}"` : value;
  const escape = (value: string | number) => {
    const text = String(value);
    const safe = /^[=+\-@]/.test(text) && !/^="\d+"$/.test(text) ? `'${text}` : text;
    return `"${safe.replaceAll('"', '""')}"`;
  };
  const rows = records.map((record) =>
    [
      record.game,
      excelText(record.uid),
      record.time,
      record.gachaType,
      record.rank || "",
      record.name,
      record.itemType,
      excelText(record.itemId),
      record.count,
      excelText(record.id),
    ]
      .map(escape)
      .join(","),
  );
  return `\uFEFF${header.join(",")}\n${rows.join("\n")}`;
}
