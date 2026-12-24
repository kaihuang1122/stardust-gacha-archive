import details from "../../local/metadata/item-details.json";
import type { PullRecord } from "./types";

export interface ItemLabel {
  name: string;
  type: string;
}

const LABELS = new Map<string, ItemLabel>();
for (const [game, groups] of Object.entries(details.games)) {
  for (const { type, items } of groups) {
    for (const [id, , name] of items) LABELS.set(`${game}:${id}`, { name: String(name), type });
  }
}

/**
 * The page is in Traditional Chinese, but a record keeps the language the game
 * was set to when it was synced. Only the display changes: the archive and
 * every export still hold the official answer.
 */
export function getItemLabel(record: PullRecord): ItemLabel {
  return LABELS.get(`${record.game}:${record.itemId}`) ?? { name: record.name, type: record.itemType };
}
