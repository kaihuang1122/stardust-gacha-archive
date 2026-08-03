import type { AccountInfo, ArchiveState, GameKey, PullRecord } from "./types";

interface DemoGameConfig {
  game: GameKey;
  uid: string;
  type: string;
  total: number;
  highAt: number[];
  highNames: string[];
  fourNames: string[];
  lowNames: string[];
  itemTypeHigh: string;
  itemTypeFour: string;
  itemTypeLow: string;
  start: string;
}

const configs: DemoGameConfig[] = [
  {
    game: "hk4e",
    uid: "900123456",
    type: "301",
    total: 142,
    highAt: [38, 112],
    highNames: ["芙寧娜", "楓原萬葉"],
    fourNames: ["夏沃蕾", "久岐忍", "行秋", "琳妮特"],
    lowNames: ["冷刃", "彈弓", "討龍英傑譚", "黑纓槍"],
    itemTypeHigh: "角色",
    itemTypeFour: "角色",
    itemTypeLow: "武器",
    start: "2025-12-08T10:20:00+08:00",
  },
  {
    game: "hkrpg",
    uid: "800234567",
    type: "11",
    total: 128,
    highAt: [52, 103],
    highNames: ["黃泉", "流螢"],
    fourNames: ["佩拉", "桂乃芬", "三月七", "停雲"],
    lowNames: ["物穰", "齊頌", "輪契", "天傾"],
    itemTypeHigh: "角色",
    itemTypeFour: "角色",
    itemTypeLow: "光錐",
    start: "2025-12-16T21:35:00+08:00",
  },
  {
    game: "nap",
    uid: "1300345678",
    type: "2",
    total: 117,
    highAt: [26, 91],
    highNames: ["星見雅", "耀嘉音"],
    fourNames: ["蒼角", "露西", "妮可", "安比"],
    lowNames: ["月相－望", "殘響－Ⅰ型", "電磁暴－壹式", "聚寶箱"],
    itemTypeHigh: "代理人",
    itemTypeFour: "代理人",
    itemTypeLow: "音擎",
    start: "2026-01-03T18:15:00+08:00",
  },
];

function formatLocalTime(date: Date): string {
  const parts = new Intl.DateTimeFormat("sv-SE", {
    timeZone: "Asia/Taipei",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hour12: false,
  }).formatToParts(date);
  const map = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  return `${map.year}-${map.month}-${map.day} ${map.hour}:${map.minute}:${map.second}`;
}

function buildRecords(config: DemoGameConfig, gameIndex: number): PullRecord[] {
  const start = new Date(config.start).getTime();
  let highIndex = 0;
  let fourIndex = 0;

  return Array.from({ length: config.total }, (_, index) => {
    const pullNumber = index + 1;
    const isHigh = config.highAt.includes(pullNumber);
    const isFour = !isHigh && (pullNumber % 9 === 0 || pullNumber % 17 === 0);
    const rank = config.game === "nap"
      ? isHigh ? 4 : isFour ? 3 : 2
      : isHigh ? 5 : isFour ? 4 : 3;
    const name = isHigh
      ? config.highNames[highIndex++ % config.highNames.length]
      : isFour
        ? config.fourNames[fourIndex++ % config.fourNames.length]
        : config.lowNames[index % config.lowNames.length];
    const itemType = isHigh
      ? config.itemTypeHigh
      : isFour
        ? config.itemTypeFour
        : config.itemTypeLow;
    const time = new Date(start + index * 19.5 * 60 * 60 * 1000);
    const id = `173600000000${gameIndex}${String(index).padStart(6, "0")}`;

    return {
      id,
      uid: config.uid,
      game: config.game,
      gachaType: config.type,
      uigfGachaType: config.game === "hk4e" ? config.type : undefined,
      gachaId: config.game === "hk4e" ? undefined : `demo-${config.type}`,
      itemId: `${gameIndex + 1}${String(index + 1000).padStart(5, "0")}`,
      name,
      itemType,
      rank,
      count: "1",
      time: formatLocalTime(time),
    };
  });
}

const records = configs.flatMap((config, index) => buildRecords(config, index));

const accounts: AccountInfo[] = configs.map((config) => ({
  game: config.game,
  uid: config.uid,
  timezone: 8,
  lang: "zh-tw",
}));

export const DEMO_ARCHIVE: ArchiveState = {
  records,
  accounts,
  updatedAt: "2026-08-04T09:30:00+08:00",
  source: "demo",
};
