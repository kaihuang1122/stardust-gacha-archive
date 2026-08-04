import { getAccountKey, type AccountKey } from "./accounts";
import type { ArchiveState, GameKey } from "./types";

export type UigfExportScope =
  | { kind: "all" }
  | { kind: "game"; game: GameKey }
  | { kind: "account"; account: AccountKey };

export function scopeArchiveForUigf(
  archive: ArchiveState,
  scope: UigfExportScope,
): ArchiveState {
  if (scope.kind === "all") return archive;

  if (scope.kind === "game") {
    return {
      ...archive,
      accounts: archive.accounts.filter((account) => account.game === scope.game),
      records: archive.records.filter((record) => record.game === scope.game),
    };
  }

  return {
    ...archive,
    accounts: archive.accounts.filter(
      (account) => getAccountKey(account) === scope.account,
    ),
    records: archive.records.filter(
      (record) => getAccountKey(record) === scope.account,
    ),
  };
}
