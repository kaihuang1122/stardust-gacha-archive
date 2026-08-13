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
const GACHA_TYPES: Record<GameKey, ReadonlySet<string>> = {
  hk4e: new Set(["100", "200", "301", "302", "400", "500"]),
  hkrpg: new Set(["1", "2", "11", "12", "21", "22"]),
  nap: new Set(["1", "2", "3", "5"]),
};
const HK4E_CANONICAL_TYPES = new Set(["100", "200", "301", "302", "500"]);
const DIGITS = /^\d+$/;
const RECORD_ID = /^\d{1,19}$/;
const RECORD_TIME = /^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})$/;

interface ParseOptions {
  allowIncompleteGenshinItemId?: boolean;
}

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
  if (typeof value === "undefined") return undefined;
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

function normalizeRecord(
  game: GameKey,
  value: unknown,
  path: string,
  options: ParseOptions,
): UigfItem {
  if (!isObject(value)) invalid(path, "每筆記錄都必須是物件");

  if (typeof value.id !== "string" || !RECORD_ID.test(value.id)) {
    invalid(`${path}.id`, "必須是 1–19 位數字字串；不可使用可能失真的 JSON 數字");
  }
  const itemId = game === "hk4e"
    && options.allowIncompleteGenshinItemId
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

  const gachaType = requiredString(value.gacha_type, `${path}.gacha_type`);
  if (!GACHA_TYPES[game].has(gachaType)) {
    invalid(
      `${path}.gacha_type`,
      `${game} 不支援卡池類型 ${gachaType}；可用值為 ${[...GACHA_TYPES[game]].join("、")}`,
    );
  }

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
    if (!HK4E_CANONICAL_TYPES.has(canonicalType)) {
      invalid(
        `${path}.uigf_gacha_type`,
        `不是有效的 UIGF 原神卡池類型；可用值為 ${[...HK4E_CANONICAL_TYPES].join("、")}`,
      );
    }
    if (canonicalType !== normalizeHk4eCanonicalType(gachaType)) {
      invalid(`${path}.uigf_gacha_type`, "與 gacha_type 所代表的卡池不一致");
    }
    item.uigf_gacha_type = canonicalType;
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

function normalizeAccount(
  game: GameKey,
  value: unknown,
  index: number,
  options: ParseOptions,
): UigfAccount {
  const path = `${game}[${index}]`;
  if (!isObject(value)) invalid(path, "帳號資料必須是物件");
  if (!Array.isArray(value.list)) invalid(`${path}.list`, "必須是陣列");

  return {
    uid: normalizeUid(value.uid, `${path}.uid`),
    timezone: normalizeTimezone(value.timezone, `${path}.timezone`),
    lang: normalizeLang(value.lang, `${path}.lang`),
    list: value.list.map((item, itemIndex) =>
      normalizeRecord(game, item, `${path}.list[${itemIndex}]`, options)),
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
      export_app_version: "1.1.1",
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

function normalizeRank(game: GameKey, item: UigfItem): number {
  if (typeof item.rank_type === "undefined") return game === "nap" ? 2 : 3;
  return Number.parseInt(item.rank_type, 10);
}

function compareIds(a: string, b: string): number {
  if (a.length !== b.length) return a.length - b.length;
  return a.localeCompare(b);
}

function accountToRecords(game: GameKey, account: UigfAccount): PullRecord[] {
  const uid = String(account.uid);
  return account.list.map((item) => ({
    id: item.id,
    uid,
    game,
    gachaType: item.gacha_type as string,
    uigfGachaType: game === "hk4e" ? item.uigf_gacha_type : undefined,
    gachaId: item.gacha_id,
    itemId: item.item_id as string,
    name: item.name ?? item.item_name ?? "未知項目",
    itemType: item.item_type ?? "未知",
    rank: normalizeRank(game, item),
    count: item.count ?? "1",
    time: item.time,
  }));
}

function parseUigfWithOptions(input: unknown, options: ParseOptions): UigfFile {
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
      normalizeAccount(game, account, index, options)
    ));
  }

  return result;
}

export function parseUigf(input: unknown): UigfFile {
  return parseUigfWithOptions(input, {});
}

export function archiveFromUigf(input: unknown, source: ArchiveState["source"]): ArchiveState {
  const uigf = parseUigfWithOptions(input, {
    // Older local archives can contain the empty item_id returned by Genshin's API.
    // Keep this compatibility path private to trusted service responses: imported
    // UIGF files still go through parseUigf's strict v4 validation.
    allowIncompleteGenshinItemId: source === "service",
  });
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

export function mergeArchives(base: ArchiveState, incoming: ArchiveState): ArchiveState {
  const recordMap = new Map<string, PullRecord>();
  for (const record of [...base.records, ...incoming.records]) {
    recordMap.set(`${record.game}:${record.uid}:${record.id}`, record);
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

function recordToUigfItem(record: PullRecord): UigfItem {
  if (!record.itemId?.trim()) {
    const gameLabel = record.game === "hk4e" ? "原神" : record.game;
    throw new Error(
      `${gameLabel}記錄 ${record.id} 尚未補齊 item_id，無法匯出有效 UIGF；請先重新同步或更新本機資料`,
    );
  }

  const base: UigfItem = {
    id: record.id,
    item_id: record.itemId,
    name: record.name,
    item_type: record.itemType,
    rank_type: String(record.rank),
    count: record.count,
    time: record.time,
    gacha_type: record.gachaType,
  };

  if (record.game === "hk4e") {
    base.uigf_gacha_type = normalizeHk4eCanonicalType(
      record.uigfGachaType ?? record.gachaType,
    );
  } else if (record.game === "hkrpg") {
    if (!record.gachaId?.trim()) {
      throw new Error(`星穹鐵道記錄 ${record.id} 缺少必要的 gacha_id，無法匯出有效 UIGF`);
    }
    base.gacha_id = record.gachaId;
  } else if (record.gachaId) {
    base.gacha_id = record.gachaId;
  }

  return base;
}

export function toUigf(archive: ArchiveState): UigfFile {
  const result: UigfFile = {
    info: {
      export_timestamp: String(Math.floor(Date.now() / 1000)),
      export_app: "星塵檔案",
      export_app_version: "1.1.1",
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
      record.rank,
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
