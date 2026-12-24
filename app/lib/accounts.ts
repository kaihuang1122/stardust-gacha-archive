import type { AccountInfo, GameFilter, GameKey, PullRecord } from "./types";

export const ALL_ACCOUNTS = "all" as const;
export type AccountKey = `${GameKey}:${string}`;
export type AccountFilter = typeof ALL_ACCOUNTS | AccountKey;

export function getAccountKey(account: Pick<AccountInfo, "game" | "uid">): AccountKey {
  return `${account.game}:${account.uid}`;
}

export function maskUid(uid: string): string {
  const value = uid.trim();
  if (value.length <= 5) return "••••";
  return `${value.slice(0, 3)}•••${value.slice(-2)}`;
}

const UID_HIDDEN_KEY = "stardust-archive-hide-uid";

/** Whether the page masks every UID, for a screenshot or a stream. */
export function loadUidHidden(): boolean {
  return localStorage.getItem(UID_HIDDEN_KEY) === "yes";
}

export function saveUidHidden(hidden: boolean): void {
  localStorage.setItem(UID_HIDDEN_KEY, hidden ? "yes" : "no");
}

export function normalizeAccountFilter(
  filter: AccountFilter,
  accounts: AccountInfo[],
  gameFilter: GameFilter,
): AccountFilter {
  if (filter === ALL_ACCOUNTS) return filter;
  const account = accounts.find((candidate) => getAccountKey(candidate) === filter);
  if (!account) return ALL_ACCOUNTS;
  if (gameFilter !== "all" && account.game !== gameFilter) return ALL_ACCOUNTS;
  return filter;
}

export function getScopedRecords(
  records: PullRecord[],
  gameFilter: GameFilter,
  accountFilter: AccountFilter,
): PullRecord[] {
  return records.filter((record) => (
    (gameFilter === "all" || record.game === gameFilter)
    && (accountFilter === ALL_ACCOUNTS || getAccountKey(record) === accountFilter)
  ));
}

export function getScopedAccounts(
  accounts: AccountInfo[],
  gameFilter: GameFilter,
  accountFilter: AccountFilter,
): AccountInfo[] {
  return accounts.filter((account) => (
    (gameFilter === "all" || account.game === gameFilter)
    && (accountFilter === ALL_ACCOUNTS || getAccountKey(account) === accountFilter)
  ));
}
