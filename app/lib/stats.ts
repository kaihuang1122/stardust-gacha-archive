import { getPityCap, getPoolKey, getPoolLabel, isHighRarity } from "./types";
import type { GameKey, PullRecord } from "./types";
import { compareIds } from "./uigf";

export interface PityEvent {
  record: PullRecord;
  pity: number;
  complete: boolean;
}

export interface PoolSummary {
  key: string;
  game: GameKey;
  uid: string;
  type: string;
  label: string;
  current: number;
  cap: number;
  total: number;
  highCount: number;
  latestHigh?: PullRecord;
  lastPullAt: string;
}

/** Every pool of every account counts its pity on its own. Same as PoolSummary.key. */
export function getPoolId(record: PullRecord): string {
  return `${record.game}:${record.uid}:${getPoolKey(record)}`;
}

function compareRecord(a: PullRecord, b: PullRecord): number {
  return compareIds(a.id, b.id) || a.time.localeCompare(b.time);
}

export function getPityEvents(records: PullRecord[]): PityEvent[] {
  const groups = new Map<string, PullRecord[]>();
  for (const record of records) {
    const key = getPoolId(record);
    const group = groups.get(key) ?? [];
    group.push(record);
    groups.set(key, group);
  }

  const events: PityEvent[] = [];
  for (const group of groups.values()) {
    let counter = 0;
    let hasPreviousHigh = false;
    for (const record of group.sort(compareRecord)) {
      counter += 1;
      if (isHighRarity(record)) {
        events.push({ record, pity: counter, complete: hasPreviousHigh });
        hasPreviousHigh = true;
        counter = 0;
      }
    }
  }

  return events.sort((a, b) => (
    b.record.time.localeCompare(a.record.time)
    || b.record.id.localeCompare(a.record.id)
    || a.record.game.localeCompare(b.record.game)
    || a.record.uid.localeCompare(b.record.uid)
  ));
}

export function getPoolSummaries(records: PullRecord[]): PoolSummary[] {
  const groups = new Map<string, PullRecord[]>();
  for (const record of records) {
    const key = getPoolId(record);
    const group = groups.get(key) ?? [];
    group.push(record);
    groups.set(key, group);
  }

  return [...groups.entries()]
    .map(([key, group]) => {
      const sorted = [...group].sort(compareRecord);
      let current = 0;
      let latestHigh: PullRecord | undefined;
      for (const record of sorted) {
        current += 1;
        if (isHighRarity(record)) {
          latestHigh = record;
          current = 0;
        }
      }
      const first = sorted[0];
      const type = getPoolKey(first);
      return {
        key,
        game: first.game,
        uid: first.uid,
        type,
        label: getPoolLabel(first.game, type),
        current,
        cap: getPityCap(first.game, type),
        total: sorted.length,
        highCount: sorted.filter(isHighRarity).length,
        latestHigh,
        lastPullAt: sorted[sorted.length - 1].time,
      };
    })
    .sort((a, b) => b.total - a.total);
}

export interface MonthBucket {
  key: string;
  label: string;
  total: number;
  high: number;
  byGame: Record<GameKey, number>;
}

export function getMonthlyBuckets(records: PullRecord[], count = 7): MonthBucket[] {
  const newest = [...records].sort((a, b) => b.time.localeCompare(a.time))[0];
  const current = new Date();
  const newestMonth = newest?.time.match(/^(\d{4})-(\d{2})-/);
  const anchorYear = newestMonth ? Number(newestMonth[1]) : current.getFullYear();
  const anchorMonth = newestMonth ? Number(newestMonth[2]) : current.getMonth() + 1;
  const buckets: MonthBucket[] = [];

  for (let offset = count - 1; offset >= 0; offset -= 1) {
    const monthIndex = anchorYear * 12 + (anchorMonth - 1) - offset;
    const year = Math.floor(monthIndex / 12);
    const month = ((monthIndex % 12) + 12) % 12 + 1;
    const key = `${year}-${String(month).padStart(2, "0")}`;
    buckets.push({
      key,
      label: `${month}月`,
      total: 0,
      high: 0,
      byGame: { hk4e: 0, hkrpg: 0, nap: 0 },
    });
  }

  const map = new Map(buckets.map((bucket) => [bucket.key, bucket]));
  for (const record of records) {
    const bucket = map.get(record.time.slice(0, 7));
    if (!bucket) continue;
    bucket.total += 1;
    bucket.byGame[record.game] += 1;
    if (isHighRarity(record)) bucket.high += 1;
  }

  return buckets;
}

export function getAveragePity(events: PityEvent[]): number | null {
  const complete = events.filter((event) => event.complete);
  if (!complete.length) return null;
  return Math.round(complete.reduce((sum, event) => sum + event.pity, 0) / complete.length);
}
