export type GameKey = "hk4e" | "hkrpg" | "nap";

export type GameFilter = "all" | GameKey;

export interface PullRecord {
  id: string;
  uid: string;
  game: GameKey;
  gachaType: string;
  uigfGachaType?: string;
  gachaId?: string;
  itemId: string;
  name: string;
  itemType: string;
  rank: number;
  count: string;
  time: string;
}

export interface AccountInfo {
  game: GameKey;
  uid: string;
  timezone: number;
  lang: string;
}

export interface ArchiveState {
  records: PullRecord[];
  accounts: AccountInfo[];
  updatedAt: string | null;
  source: "service" | "import" | "demo" | "empty";
}

export interface UigfInfo {
  export_timestamp: string | number;
  export_app: string;
  export_app_version: string;
  version: string;
}

export interface UigfItem {
  id: string;
  item_id?: string;
  name?: string;
  item_name?: string;
  item_type?: string;
  rank_type?: string;
  count?: string;
  time: string;
  gacha_type?: string;
  uigf_gacha_type?: string;
  gacha_id?: string;
}

export interface UigfAccount {
  uid: string | number;
  timezone: number;
  lang?: string;
  list: UigfItem[];
}

export interface UigfFile {
  info: UigfInfo;
  hk4e?: UigfAccount[];
  hkrpg?: UigfAccount[];
  nap?: UigfAccount[];
}

export interface ServiceStatus {
  available: boolean;
  ok?: boolean;
  service?: string;
  serviceVersion?: string;
  uigfVersion?: string;
  bind?: string;
  startedAt?: string;
  staticReady?: boolean;
  diagnostics?: {
    enabled?: boolean;
    writeHealthy?: boolean;
    lastEventAt?: string | null;
    lastSyncAt?: string | null;
    lastError?: {
      code?: string;
      diagnosticId?: string;
    } | null;
  };
  archive?: {
    total?: number;
    games?: Partial<Record<GameKey, number>>;
    accounts?: number;
  };
  lastSync?: string | null;
}

export const GAME_META: Record<
  GameKey,
  { short: string; name: string; label: string; accent: string }
> = {
  hk4e: {
    short: "原",
    name: "原神",
    label: "祈願",
    accent: "#6f83b7",
  },
  hkrpg: {
    short: "鐵",
    name: "星穹鐵道",
    label: "躍遷",
    accent: "#765ec7",
  },
  nap: {
    short: "絕",
    name: "絕區零",
    label: "調頻",
    accent: "#e2ad23",
  },
};

export const HIGH_RARITY_LABEL: Record<GameKey, string> = {
  hk4e: "5 星",
  hkrpg: "5 星",
  nap: "S 級",
};

export function getPoolKey(record: PullRecord): string {
  if (record.game === "hk4e") {
    const type = record.uigfGachaType ?? record.gachaType;
    return type === "400" ? "301" : type;
  }
  return record.gachaType;
}

export function isHighRarity(record: PullRecord): boolean {
  return record.game === "nap" ? record.rank >= 4 : record.rank >= 5;
}

export function isMidRarity(record: PullRecord): boolean {
  return record.game === "nap" ? record.rank === 3 : record.rank === 4;
}

export function getRarityLabel(record: PullRecord): string {
  if (record.game === "nap") {
    if (record.rank === 4) return "S";
    if (record.rank === 3) return "A";
    if (record.rank === 2) return "B";
    return `${record.rank} 級`;
  }
  return `${record.rank}★`;
}

export function getPoolLabel(game: GameKey, type: string): string {
  const labels: Record<GameKey, Record<string, string>> = {
    hk4e: {
      "100": "新手祈願",
      "200": "常駐祈願",
      "301": "角色活動祈願",
      "400": "角色活動祈願",
      "302": "武器活動祈願",
      "500": "集錄祈願",
    },
    hkrpg: {
      "1": "常駐躍遷",
      "2": "始發躍遷",
      "11": "角色活動躍遷",
      "12": "光錐活動躍遷",
      "21": "聯動角色躍遷",
      "22": "聯動光錐躍遷",
    },
    nap: {
      "1": "常駐頻道",
      "2": "獨家頻道",
      "3": "音擎頻道",
      "5": "邦布頻道",
    },
  };
  return labels[game][type] ?? `卡池 ${type}`;
}

export function getPityCap(game: GameKey, type: string): number {
  if (game === "hk4e") {
    if (type === "100") return 20;
    return type === "302" ? 80 : 90;
  }
  if (game === "hkrpg") {
    if (type === "2") return 50;
    return type === "12" || type === "22" ? 80 : 90;
  }
  if (game === "nap") return type === "3" || type === "5" ? 80 : 90;
  return 90;
}
