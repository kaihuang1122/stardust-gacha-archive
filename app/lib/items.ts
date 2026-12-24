import type { GameKey, PullRecord } from "./types";

export interface ItemLabel {
  name: string;
  type: string;
}

/** The part of local/metadata/item-index.json that the page uses. */
export interface ItemIndex {
  version: string;
  games: Record<GameKey, { type: string; items: [id: string, rank: number, name: string][] }[]>;
}

const labels = new Map<string, ItemLabel>();
let indexVersion = "";

/** The service holds the index, because it can be newer than this page. */
export function setItemIndex({ version, games }: ItemIndex): void {
  indexVersion = version;
  labels.clear();
  for (const [game, groups] of Object.entries(games)) {
    for (const { type, items } of groups) {
      for (const [id, , name] of items) labels.set(`${game}:${id}`, { name, type });
    }
  }
}

/**
 * The page is in Traditional Chinese, but a record keeps the language the game
 * was set to when it was synced. Only the display changes: the archive and
 * every export still hold the official answer.
 */
export function getItemLabel(record: PullRecord): ItemLabel {
  return labels.get(`${record.game}:${record.itemId}`) ?? { name: record.name, type: record.itemType };
}

/** The pictures come with the index, so its version tells the browser when to ask again. */
export function getItemImageUrl(record: PullRecord): string | null {
  if (!labels.has(`${record.game}:${record.itemId}`)) return null;
  return `/item-images/${record.game}/${record.itemId}?v=${indexVersion}`;
}
