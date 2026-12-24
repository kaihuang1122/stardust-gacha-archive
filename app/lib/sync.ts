import { GAME_META, getPoolLabel, type GameKey } from "./types";

export interface SyncProgress {
  type: "progress";
  phase: "discover" | "fetch" | "waiting";
  game?: GameKey;
  pool?: string;
  poolIndex?: number;
  poolCount?: number;
  page?: number;
  fetched?: number;
}

export interface SyncGameResult {
  game: GameKey;
  status: "synced" | "partial" | "failed" | "not_found" | "scan_failed";
  added?: number;
  accounts?: number;
  unresolved?: number;
  error?: { code?: string; message?: string };
}

export interface SyncOutcome {
  added: number;
  results: SyncGameResult[];
}

interface FinalMessage {
  ok?: boolean;
  added?: number;
  results?: SyncGameResult[];
  diagnosticId?: string;
  error?: { message?: string };
  message?: string;
}

function toOutcome(message: FinalMessage | null, httpOk: boolean): SyncOutcome {
  if (!message) throw new Error("同步中斷：本機服務沒有回傳結果，請再試一次");
  if (!httpOk || message.ok === false) {
    const text = message.error?.message ?? message.message ?? "同步失敗";
    throw new Error(message.diagnosticId ? `${text}（診斷編號 ${message.diagnosticId}）` : text);
  }
  return {
    added: message.added ?? 0,
    results: Array.isArray(message.results) ? message.results : [],
  };
}

/**
 * Reads the answer to POST /api/sync. The service sends one JSON object per line
 * while it works: any number of progress lines, then one result or error. A
 * request refused before the sync starts gets a plain JSON error instead.
 */
export async function readSyncResponse(
  response: Response,
  onProgress: (progress: SyncProgress) => void,
): Promise<SyncOutcome> {
  const contentType = response.headers.get("content-type") ?? "";
  if (!contentType.includes("application/x-ndjson") || !response.body) {
    return toOutcome(await response.json().catch(() => null), response.ok);
  }

  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let buffer = "";
  let final: FinalMessage | null = null;
  for (;;) {
    const { done, value } = await reader.read();
    buffer += decoder.decode(value, { stream: !done });
    const lines = buffer.split("\n");
    buffer = done ? "" : lines.pop() ?? "";
    for (const line of lines) {
      if (!line.trim()) continue;
      const message = JSON.parse(line) as SyncProgress | (FinalMessage & { type: string });
      if (message.type === "progress") onProgress(message as SyncProgress);
      else final = message as FinalMessage;
    }
    if (done) return toOutcome(final, response.ok);
  }
}

export function describeSyncProgress(progress: SyncProgress): string {
  if (progress.phase === "waiting") return "官方伺服器忙碌，稍候自動重試…";
  if (progress.phase === "discover" || !progress.game || !progress.pool) {
    return `正在尋找${progress.game ? GAME_META[progress.game].name : "遊戲"}的抽卡紀錄網址…`;
  }
  const parts = [getPoolLabel(progress.game, progress.pool)];
  if (progress.page) parts.push(`第 ${progress.page} 頁`);
  if (progress.fetched) parts.push(`已讀取 ${progress.fetched} 筆`);
  return parts.join(" · ");
}

export function describeSyncResults(results: SyncGameResult[]): string {
  return results.map((result) => {
    const name = GAME_META[result.game]?.name ?? result.game;
    const added = result.added ?? 0;
    if (result.status === "synced") return added > 0 ? `${name} +${added}` : `${name}已是最新`;
    if (result.status === "partial") return `${name} +${added}（部分卡池未完成）`;
    if (result.status === "not_found") return `${name}略過`;
    return `${name}未完成`;
  }).join("、");
}

/** Why a finished sync still needs the player's attention, or null if it does not. */
export function getSyncWarning(results: SyncGameResult[]): string | null {
  const partial = results.find((result) => result.status === "partial");
  if (!partial) return null;
  const reason = partial.error?.message ?? "官方伺服器沒有回應";
  return `${GAME_META[partial.game].name}有卡池沒有讀完：${reason} 已完成的卡池都已存檔，再同步一次就會補上其餘部分。`;
}
