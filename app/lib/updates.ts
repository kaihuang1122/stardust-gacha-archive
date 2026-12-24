/** Answer of GET /api/updates. It only names versions newer than the installed ones. */
export interface UpdateState {
  checking: boolean;
  checkedAt: string | null;
  error: { code: string; message: string } | null;
  program: { version: string; url: string } | null;
  itemIndex: { version: string } | null;
}

export interface UpdateSettings {
  automatic: boolean;
  /** The player does not want to hear about this program version again. */
  skippedVersion: string;
}

export const DEFAULT_UPDATE_SETTINGS: UpdateSettings = { automatic: true, skippedVersion: "" };

const SETTINGS_KEY = "stardust-archive-updates";
const ANSWER_LASTS = 12 * 60 * 60 * 1000;

export function loadUpdateSettings(): UpdateSettings {
  try {
    return { ...DEFAULT_UPDATE_SETTINGS, ...JSON.parse(localStorage.getItem(SETTINGS_KEY) ?? "{}") };
  } catch {
    return DEFAULT_UPDATE_SETTINGS;
  }
}

export function saveUpdateSettings(settings: UpdateSettings): void {
  localStorage.setItem(SETTINGS_KEY, JSON.stringify(settings));
}

async function readState(path: string, method = "GET"): Promise<UpdateState> {
  const response = await fetch(path, { method, cache: "no-store" });
  if (!response.ok) throw new Error("本機服務無法檢查更新，請重新啟動後再試");
  return response.json();
}

/**
 * The service asks GitHub in the background; this waits for the answer. One from
 * the last hours will do, unless the player asks again.
 */
export async function checkForUpdates(askAgain: boolean): Promise<UpdateState> {
  let state = await readState("/api/updates");
  const isFresh = state.checkedAt !== null && !state.error
    && Date.now() - Date.parse(state.checkedAt) < ANSWER_LASTS;
  if (askAgain || !isFresh) state = await readState("/api/updates/check", "POST");
  while (state.checking) {
    await new Promise((resolve) => { setTimeout(resolve, 600); });
    state = await readState("/api/updates");
  }
  return state;
}
