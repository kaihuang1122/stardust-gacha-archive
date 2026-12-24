"use client";

import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { DEMO_ARCHIVE } from "../lib/demo-data";
import { getItemLabel, setItemIndex, type ItemIndex } from "../lib/items";
import {
  checkForUpdates,
  DEFAULT_UPDATE_SETTINGS,
  loadUpdateSettings,
  saveUpdateSettings,
  type UpdateSettings,
  type UpdateState,
} from "../lib/updates";
import { APP_VERSION } from "../lib/version";
import {
  ALL_ACCOUNTS,
  getAccountKey,
  getScopedAccounts,
  getScopedRecords,
  loadUidHidden,
  maskUid,
  normalizeAccountFilter,
  saveUidHidden,
  type AccountFilter,
} from "../lib/accounts";
import {
  getAveragePity,
  getMonthlyBuckets,
  getPityEvents,
  getPoolSummaries,
} from "../lib/stats";
import {
  describeSyncProgress,
  describeSyncResults,
  getSyncWarning,
  readSyncResponse,
  type SyncProgress,
} from "../lib/sync";
import {
  GAME_META,
  getRarityLabel,
  getRarityLevel,
  getRecordPoolLabel,
  isHighRarity,
  isMidRarity,
  type ArchiveState,
  type GameFilter,
  type GameKey,
  type PullRecord,
  type ServiceStatus,
} from "../lib/types";
import {
  archiveFromUigf,
  countMissingItemIds,
  countUnsupportedRecords,
  mergeArchives,
  parseUigf,
  toCsv,
  toUigf,
} from "../lib/uigf";
import { scopeArchiveForUigf } from "../lib/export-scope";
import ItemImage from "./ItemImage";
import PullHistory from "./PullHistory";
import "./gacha-archive.css";

const GAME_ORDER: GameKey[] = ["hk4e", "hkrpg", "nap"];
const LOCAL_CACHE_KEY = "stardust-archive-uigf-v4";
const CLIENT_ERROR_MESSAGE_LIMIT = 240;
const POOL_PREVIEW_COUNT = 6;

type RankFilter = "all" | "high" | "mid";
type UigfExportTarget = "all" | "game" | "account";

interface DesktopHostBridge {
  postMessage(message: { type: "close-app" }): void;
}

function getDesktopHostBridge(): DesktopHostBridge | undefined {
  return (window as unknown as {
    chrome?: { webview?: DesktopHostBridge };
  }).chrome?.webview;
}

function subscribeDesktopHost(): () => void {
  return () => undefined;
}

function getDesktopHostSnapshot(): boolean {
  return typeof window !== "undefined" && Boolean(getDesktopHostBridge());
}

function getDesktopHostServerSnapshot(): boolean {
  return false;
}

function downloadText(filename: string, content: string, type: string) {
  const blob = new Blob([content], { type });
  const url = URL.createObjectURL(blob);
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = filename;
  document.body.append(anchor);
  anchor.click();
  anchor.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 0);
}

function safeClientErrorMessage(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);
  return message
    .replace(/https?:\/\/\S+/gi, "[網址已隱藏]")
    .replace(/authkey\s*[=:]\s*[^\s&]+/gi, "authkey=[已隱藏]")
    .replace(/\b\d{8,19}\b/g, "[識別碼已隱藏]")
    .slice(0, CLIENT_ERROR_MESSAGE_LIMIT);
}

function reportClientError(code: string, error: unknown, context: string): void {
  const payload = {
    code: code.replace(/[^a-z0-9._-]/gi, "_").slice(0, 64) || "client.error",
    message: safeClientErrorMessage(error),
    context: context.replace(/[^a-z0-9._-]/gi, "_").slice(0, 64),
  };
  void fetch("/api/diagnostics/client-error", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
    keepalive: true,
  }).catch(() => {
    // Diagnostics must never mask the original UI error.
  });
}

async function fetchServiceArchive(context: string): Promise<ArchiveState> {
  try {
    const response = await fetch("/api/archive", { cache: "no-store" });
    if (!response.ok) throw new Error(`本機抽卡檔案回應異常（HTTP ${response.status}）`);
    return archiveFromUigf(await response.json(), "service");
  } catch (error) {
    reportClientError("archive.load_failed", error, context);
    throw error;
  }
}

/** Returns the version of the index. Without one, records show the names they hold. */
async function loadItemIndex(): Promise<string> {
  try {
    const response = await fetch("/api/items", { cache: "no-store" });
    if (!response.ok) throw new Error(`本機道具索引回應異常（HTTP ${response.status}）`);
    const index = await response.json() as ItemIndex;
    setItemIndex(index);
    return index.version;
  } catch (error) {
    reportClientError("item_index.load_failed", error, "items");
    return "";
  }
}

function formatRelativeTime(value: string | null): string {
  if (!value) return "尚未同步";
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return "已同步";
  return new Intl.DateTimeFormat("zh-TW", {
    month: "numeric",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  }).format(date);
}

function formatCompact(value: number): string {
  return new Intl.NumberFormat("zh-TW").format(value);
}

function privateAccountFileLabel(uid: string): string {
  const value = uid.trim();
  if (value.length <= 5) return "UID";
  return `UID-${value.slice(0, 3)}-${value.slice(-2)}`;
}

function sourceLabel(source: ArchiveState["source"]): string {
  if (source === "service") return "本機檔案";
  if (source === "import") return "匯入資料";
  if (source === "demo") return "示範資料";
  return "尚無資料";
}

function StatCard({
  eyebrow,
  value,
  note,
  accent,
}: {
  eyebrow: string;
  value: string;
  note: string;
  accent?: boolean;
}) {
  return (
    <article className={`stat-card${accent ? " stat-card--accent" : ""}`}>
      <p>{eyebrow}</p>
      <strong>{value}</strong>
      <span>{note}</span>
    </article>
  );
}

function GameMark({ game, small = false }: { game: GameKey; small?: boolean }) {
  return (
    <span
      className={`game-mark game-mark--${game}${small ? " game-mark--small" : ""}`}
      title={GAME_META[game].name}
      aria-hidden="true"
    />
  );
}

function EmptyBars() {
  return (
    <div className="empty-bars" aria-hidden="true">
      <i />
      <i />
      <i />
      <i />
      <i />
    </div>
  );
}

const EMPTY_ARCHIVE: ArchiveState = { records: [], accounts: [], updatedAt: null, source: "empty" };

export default function GachaArchive() {
  // The demo only appears once it is clear that there is nothing real to show.
  const [archive, setArchive] = useState<ArchiveState>(EMPTY_ARCHIVE);
  const [status, setStatus] = useState<ServiceStatus>({ available: false });
  const [gameFilter, setGameFilter] = useState<GameFilter>("all");
  const [accountFilter, setAccountFilter] = useState<AccountFilter>(ALL_ACCOUNTS);
  const [rankFilter, setRankFilter] = useState<RankFilter>("all");
  const [query, setQuery] = useState("");
  const [visibleCount, setVisibleCount] = useState(12);
  const [syncOpen, setSyncOpen] = useState(false);
  const [syncUrl, setSyncUrl] = useState("");
  const [syncGame, setSyncGame] = useState<GameKey>("hk4e");
  const [syncing, setSyncing] = useState(false);
  const [syncingGame, setSyncingGame] = useState<GameKey | null>(null);
  const [syncProgress, setSyncProgress] = useState<SyncProgress | null>(null);
  const [syncError, setSyncError] = useState<string | null>(null);
  const [fullScan, setFullScan] = useState(false);
  const [copyingLink, setCopyingLink] = useState<GameKey | null>(null);
  const [copyResult, setCopyResult] = useState<{ ok: boolean; text: string } | null>(null);
  const [indexVersion, setIndexVersion] = useState("");
  const [updatingIndex, setUpdatingIndex] = useState(false);
  const [updates, setUpdates] = useState<UpdateState | null>(null);
  const [checkingUpdates, setCheckingUpdates] = useState(false);
  const [updateSettings, setUpdateSettings] = useState<UpdateSettings>(DEFAULT_UPDATE_SETTINGS);
  const [importingPrevious, setImportingPrevious] = useState(false);
  const [showAllPools, setShowAllPools] = useState(false);
  const [toast, setToast] = useState<string | null>(null);
  const [archiveLoadError, setArchiveLoadError] = useState<string | null>(null);
  const [uidHidden, setUidHidden] = useState(false);
  const showUid = uidHidden ? maskUid : (uid: string) => uid;
  const desktopHost = useSyncExternalStore(
    subscribeDesktopHost,
    getDesktopHostSnapshot,
    getDesktopHostServerSnapshot,
  );
  const fileInputRef = useRef<HTMLInputElement>(null);
  const syncAbortRef = useRef<AbortController | null>(null);
  const syncDialogRef = useRef<HTMLDialogElement>(null);

  useEffect(() => {
    let cancelled = false;
    const hydrate = async () => {
      // Before any record appears: a hidden UID must not flash up.
      setUidHidden(loadUidHidden());
      let hasBrowserCopy = false;
      const saved = localStorage.getItem(LOCAL_CACHE_KEY);
      if (saved) {
        try {
          const localArchive = archiveFromUigf(JSON.parse(saved), "import");
          hasBrowserCopy = localArchive.records.length > 0;
          if (hasBrowserCopy && !cancelled) setArchive(localArchive);
        } catch {
          localStorage.removeItem(LOCAL_CACHE_KEY);
        }
      }

      const statusRequest = fetch("/api/status", { cache: "no-store" }).then(async (response) => {
        if (!response.ok) throw new Error(`status HTTP ${response.status}`);
        return response.json() as Promise<Omit<ServiceStatus, "available">>;
      });
      const [statusResult, archiveResult, indexResult] = await Promise.allSettled([
        statusRequest,
        fetchServiceArchive("hydrate"),
        loadItemIndex(),
      ]);
      if (cancelled) return;

      const serviceAvailable = statusResult.status === "fulfilled";
      const settings = loadUpdateSettings();
      setUpdateSettings(settings);
      if (indexResult.status === "fulfilled") setIndexVersion(indexResult.value);
      if (serviceAvailable) {
        setStatus({ ...statusResult.value, available: true });
        if (settings.automatic) {
          checkForUpdates(false).then(
            (state) => { if (!cancelled) setUpdates(state); },
            () => undefined, // Being offline is no reason to bother anyone.
          );
        }
      } else {
        setStatus({ available: false });
        if (!hasBrowserCopy) setArchive(DEMO_ARCHIVE);
      }

      if (archiveResult.status === "fulfilled") {
        setArchive(archiveResult.value);
        setArchiveLoadError(null);
      } else if (serviceAvailable) {
        setArchiveLoadError("抽卡檔案暫時無法載入；已保留目前畫面並寫入診斷日誌。");
        setToast("本機服務已連線，但抽卡檔案暫時無法載入");
      }
    };
    hydrate();
    return () => {
      cancelled = true;
    };
  }, []);

  useEffect(() => {
    if (!toast) return;
    // Give longer messages time to be read.
    const timer = window.setTimeout(() => setToast(null), Math.max(3600, toast.length * 130));
    return () => window.clearTimeout(timer);
  }, [toast]);

  useEffect(() => {
    const dialog = syncDialogRef.current;
    if (!dialog || dialog.open === syncOpen) return;
    if (!syncOpen) {
      dialog.close();
      return;
    }
    // showModal() keeps the keyboard inside and returns the focus afterwards.
    dialog.showModal();
    dialog.querySelector<HTMLButtonElement>(".auto-sync__games button")?.focus();
  }, [syncOpen]);

  const effectiveAccountFilter = normalizeAccountFilter(
    accountFilter,
    archive.accounts,
    gameFilter,
  );
  const accountOptions = useMemo(
    () => [...archive.accounts].sort((a, b) => (
      GAME_ORDER.indexOf(a.game) - GAME_ORDER.indexOf(b.game)
      || a.uid.localeCompare(b.uid)
    )),
    [archive.accounts],
  );
  const visibleAccountOptions = accountOptions.filter(
    (account) => gameFilter === "all" || account.game === gameFilter,
  );
  const gameRecords = useMemo(
    () => getScopedRecords(archive.records, gameFilter, effectiveAccountFilter),
    [archive.records, effectiveAccountFilter, gameFilter],
  );
  const selectedAccount = effectiveAccountFilter === ALL_ACCOUNTS
    ? undefined
    : archive.accounts.find((account) => getAccountKey(account) === effectiveAccountFilter);
  const gameExportRecords = gameFilter === "all"
    ? []
    : getScopedRecords(archive.records, gameFilter, ALL_ACCOUNTS);
  const accountExportRecords = selectedAccount
    ? getScopedRecords(archive.records, selectedAccount.game, effectiveAccountFilter)
    : [];
  const exportUnavailable = archive.source === "demo" || !archive.records.length || syncing;
  const gameExportUnavailable = exportUnavailable
    || gameFilter === "all"
    || !gameExportRecords.length;
  const accountExportUnavailable = exportUnavailable
    || !selectedAccount
    || !accountExportRecords.length;
  const pityEvents = useMemo(() => getPityEvents(gameRecords), [gameRecords]);
  const poolSummaries = useMemo(() => getPoolSummaries(gameRecords), [gameRecords]);
  const visiblePools = showAllPools ? poolSummaries : poolSummaries.slice(0, POOL_PREVIEW_COUNT);
  const newProgram = updates?.program?.version === updateSettings.skippedVersion
    ? null
    : updates?.program;
  const missingItemIds = useMemo(
    () => (archive.source === "demo" ? 0 : countMissingItemIds(archive.records)),
    [archive.records, archive.source],
  );
  const monthly = useMemo(() => getMonthlyBuckets(gameRecords), [gameRecords]);
  const highCount = gameRecords.filter(isHighRarity).length;
  const midCount = gameRecords.filter(isMidRarity).length;
  const averagePity = getAveragePity(pityEvents);
  const completePityCount = pityEvents.filter((event) => event.complete).length;

  const filteredRecords = useMemo(() => {
    const normalizedQuery = query.trim().toLocaleLowerCase("zh-TW");
    return [...gameRecords]
      .filter((record) => (
        rankFilter === "all"
        || (rankFilter === "high" && isHighRarity(record))
        || (rankFilter === "mid" && isMidRarity(record))
      ))
      .filter((record) => {
        if (!normalizedQuery) return true;
        const item = getItemLabel(record);
        return [item.name, record.name, item.type, getRecordPoolLabel(record)]
          .join(" ")
          .toLocaleLowerCase("zh-TW")
          .includes(normalizedQuery);
      })
      .sort((a, b) => b.time.localeCompare(a.time) || b.id.localeCompare(a.id));
  }, [gameRecords, query, rankFilter]);

  const maxMonth = Math.max(1, ...monthly.map((bucket) => bucket.total));
  const gameCount = new Set(gameRecords.map((record) => record.game)).size;
  const accountCount = getScopedAccounts(
    archive.accounts,
    gameFilter,
    effectiveAccountFilter,
  ).length;
  const deepestPool = poolSummaries.length
    ? poolSummaries.reduce((deepest, pool) => (
        pool.current > deepest.current ? pool : deepest
      ))
    : null;

  const handleGameFilterChange = (nextGame: GameFilter) => {
    setGameFilter(nextGame);
    if (
      nextGame === "all"
      || (
        effectiveAccountFilter !== ALL_ACCOUNTS
        && !effectiveAccountFilter.startsWith(`${nextGame}:`)
      )
    ) {
      setAccountFilter(ALL_ACCOUNTS);
    }
    setVisibleCount(12);
  };

  const handleAccountFilterChange = (value: string) => {
    const nextAccount = value as AccountFilter;
    setAccountFilter(nextAccount);
    if (nextAccount !== ALL_ACCOUNTS) {
      const account = archive.accounts.find(
        (candidate) => getAccountKey(candidate) === nextAccount,
      );
      if (account) setGameFilter(account.game);
    }
    setVisibleCount(12);
  };

  const persistBrowserCopy = (next: ArchiveState) => {
    localStorage.setItem(LOCAL_CACHE_KEY, JSON.stringify(toUigf(next)));
  };

  const closeSyncModal = () => {
    if (syncing || copyingLink) return;
    setSyncOpen(false);
    setSyncUrl("");
    setSyncError(null);
    setCopyResult(null);
  };

  const handleImport = async (file: File) => {
    try {
      const raw = await file.text();
      const json = JSON.parse(raw);
      const normalized = parseUigf(json);
      let summary = "";

      if (status.available) {
        const response = await fetch("/api/import", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(normalized),
        });
        if (!response.ok) {
          const error = await response.json().catch(() => ({}));
          throw new Error(error.error?.message ?? error.message ?? "本機服務無法匯入這份檔案");
        }
        const result = await response.json().catch(() => ({}));
        summary = result.added > 0
          ? `：新增 ${formatCompact(result.added)} 筆`
          : "：沒有新的記錄";
        const next = await fetchServiceArchive("import_refresh");
        setArchive(next);
        setArchiveLoadError(null);
      } else {
        const incoming = archiveFromUigf(normalized, "import");
        const base = archive.source === "demo" ? { ...incoming, records: [], accounts: [] } : archive;
        const next = mergeArchives(base, incoming);
        setArchive(next);
        persistBrowserCopy(next);
      }
      const unsupported = countUnsupportedRecords(json);
      if (unsupported) {
        summary += `。檔案裡另有 ${formatCompact(unsupported)} 筆千星奇域記錄，目前無法收錄，請保留原檔`;
      }
      setToast(`已匯入 ${file.name}${summary}`);
    } catch (error) {
      setToast(error instanceof Error ? error.message : "匯入失敗，請檢查檔案格式");
    } finally {
      if (fileInputRef.current) fileInputRef.current.value = "";
    }
  };

  const handleSync = async (automatic: boolean, automaticGame?: GameKey) => {
    if (!status.available) {
      setToast("請用「啟動星塵檔案」開啟本機完整版後再同步");
      return;
    }
    if (automatic && !automaticGame) {
      setToast("請選擇要自動同步的遊戲");
      return;
    }
    if (!automatic && !syncUrl.trim()) {
      setToast("請貼入遊戲抽卡歷史網址");
      return;
    }

    const targetGame = automaticGame ?? syncGame;
    const controller = new AbortController();
    syncAbortRef.current = controller;
    setSyncing(true);
    setSyncingGame(automatic ? targetGame : null);
    setSyncProgress(null);
    setSyncError(null);
    setCopyResult(null);
    try {
      const response = await fetch("/api/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json", Accept: "application/x-ndjson" },
        body: JSON.stringify({
          ...(automatic ? { game: targetGame } : { url: syncUrl.trim(), game: syncGame }),
          full: fullScan,
        }),
        signal: controller.signal,
      });
      const outcome = await readSyncResponse(response, (event) => {
        // A "waiting" line only names its phase; keep the pool it interrupts.
        setSyncProgress((current) => ({ ...current, ...event }));
      });
      const next = await fetchServiceArchive("sync_refresh");
      setArchive(next);
      setArchiveLoadError(null);
      const warning = getSyncWarning(outcome.results);
      setStatus((current) => ({
        ...current,
        available: true,
        lastSync: new Date().toISOString(),
        recovery: warning ? current.recovery : null,
      }));
      if (warning) {
        setSyncError(warning);
        return;
      }
      setSyncOpen(false);
      setFullScan(false);
      const summary = describeSyncResults(outcome.results);
      setToast(
        `同步完成${summary ? `：${summary}` : ""}；目前共有 ${formatCompact(next.records.length)} 筆記錄`,
      );
    } catch (error) {
      if (controller.signal.aborted) setToast("已取消同步");
      else setSyncError(error instanceof Error ? error.message : "同步失敗");
    } finally {
      syncAbortRef.current = null;
      setSyncing(false);
      setSyncingGame(null);
      setSyncProgress(null);
      setSyncUrl("");
    }
  };

  const copyLink = async (game: GameKey) => {
    setCopyingLink(game);
    setCopyResult(null);
    setSyncError(null);
    try {
      // The service writes the clipboard itself. The link never comes here.
      const response = await fetch("/api/link/copy", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ game }),
      });
      const json = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(json.error?.message ?? "無法複製抽卡網址");
      const account = json.uid ? ` UID ${showUid(json.uid)} ` : "";
      setCopyResult({
        ok: true,
        text: `已複製${GAME_META[game].name}${account}的網址，大約可以用到 ${formatRelativeTime(json.expiresAt)}。`,
      });
    } catch (error) {
      setCopyResult({
        ok: false,
        text: error instanceof Error ? error.message : "無法複製抽卡網址",
      });
    } finally {
      setCopyingLink(null);
    }
  };

  const changeUidHidden = (hidden: boolean) => {
    setUidHidden(hidden);
    saveUidHidden(hidden);
  };

  const changeUpdateSettings = (change: Partial<UpdateSettings>) => {
    const next = { ...updateSettings, ...change };
    setUpdateSettings(next);
    saveUpdateSettings(next);
  };

  const checkUpdates = async () => {
    setCheckingUpdates(true);
    try {
      const state = await checkForUpdates(true);
      if (state.error) throw new Error(state.error.message);
      setUpdates(state);
      if (state.program || state.itemIndex) {
        // Asking by hand also brings back a version that was skipped before.
        changeUpdateSettings({ skippedVersion: "" });
        setToast("有新的版本，說明在頁面上方");
        window.scrollTo({ top: 0, behavior: "smooth" });
      } else {
        setToast("程式與道具索引都是最新的");
      }
    } catch (error) {
      setToast(error instanceof Error ? error.message : "無法檢查更新");
    } finally {
      setCheckingUpdates(false);
    }
  };

  const updateItemIndex = async () => {
    setUpdatingIndex(true);
    try {
      const response = await fetch("/api/updates/items", { method: "POST" });
      const json = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(json.error?.message ?? "無法更新道具索引");
      setIndexVersion(await loadItemIndex());
      setArchive(await fetchServiceArchive("index_refresh"));
      setUpdates((current) => current && { ...current, itemIndex: null });
      const news = [
        json.added > 0 && `${json.added} 個項目`,
        json.images > 0 && `${json.images} 張頭像`,
      ].filter(Boolean).join("、");
      let summary = news && `，新增 ${news}`;
      if (json.unresolved > 0) {
        summary += `。仍有 ${json.unresolved} 筆找不到編號，新道具通常過幾天才會收錄`;
      }
      setToast(`道具索引已更新到 ${json.version}${summary}`);
    } catch (error) {
      setToast(error instanceof Error ? error.message : "無法更新道具索引");
    } finally {
      setUpdatingIndex(false);
    }
  };

  const exportUigf = (target: UigfExportTarget) => {
    if (archive.source === "demo") {
      setToast("示範資料不會匯出；請先匯入或同步你的記錄");
      return;
    }
    if (syncing) {
      setToast("同步完成後再匯出，避免漏掉剛取得的記錄");
      return;
    }
    if (!archive.records.length) {
      setToast("目前沒有可匯出的抽卡記錄");
      return;
    }

    let scopedArchive = archive;
    let scopeLabel = "完整檔案";
    let filenameScope = "";
    if (target === "game") {
      if (gameFilter === "all") {
        setToast("請先選擇一款遊戲，再匯出目前遊戲");
        return;
      }
      scopedArchive = scopeArchiveForUigf(archive, { kind: "game", game: gameFilter });
      scopeLabel = `${GAME_META[gameFilter].name}（所有帳號）`;
      filenameScope = `-${GAME_META[gameFilter].name}`;
    } else if (target === "account") {
      if (!selectedAccount) {
        setToast("請先從帳號下拉選單選擇一個帳號");
        return;
      }
      scopedArchive = scopeArchiveForUigf(archive, {
        kind: "account",
        account: getAccountKey(selectedAccount),
      });
      scopeLabel = `${GAME_META[selectedAccount.game].name} UID ${showUid(selectedAccount.uid)}`;
      filenameScope = `-${GAME_META[selectedAccount.game].name}-${privateAccountFileLabel(selectedAccount.uid)}`;
    }

    if (!scopedArchive.records.length) {
      setToast("目前範圍沒有可匯出的抽卡記錄");
      return;
    }

    if (target === "all" && status.available && archive.source === "service") {
      window.location.assign("/api/export/uigf");
    } else {
      downloadText(
        `星塵檔案-UIGF-v4.2${filenameScope}-${new Date().toISOString().slice(0, 10)}.json`,
        JSON.stringify(toUigf(scopedArchive), null, 2),
        "application/json;charset=utf-8",
      );
    }
    const missing = countMissingItemIds(scopedArchive.records);
    setToast(missing
      ? `已匯出 ${scopeLabel} 的 UIGF；其中 ${missing} 筆還沒有道具編號，部分工具可能無法匯入`
      : `已匯出 ${scopeLabel} 的 UIGF`);
  };

  const exportCsv = () => {
    if (archive.source === "demo") {
      setToast("示範資料不會匯出；請先匯入或同步你的記錄");
      return;
    }
    if (status.available && archive.source === "service") {
      window.location.assign("/api/export/csv");
      return;
    }
    downloadText(
      `星塵檔案-${new Date().toISOString().slice(0, 10)}.csv`,
      toCsv(archive.records),
      "text/csv;charset=utf-8",
    );
  };

  const importPrevious = async () => {
    setImportingPrevious(true);
    try {
      const response = await fetch("/api/import/previous", { method: "POST" });
      const json = await response.json().catch(() => ({}));
      if (!response.ok) throw new Error(json.error?.message ?? "無法帶入舊版記錄");
      if (json.added > 0) setArchive(await fetchServiceArchive("import_refresh"));
      setToast(json.added > 0
        ? `已從 ${json.folders} 個舊版資料夾帶入 ${formatCompact(json.added)} 筆記錄`
        : `已檢查 ${json.folders} 個舊版資料夾，沒有新的記錄`);
    } catch (error) {
      setToast(error instanceof Error ? error.message : "無法帶入舊版記錄");
    } finally {
      setImportingPrevious(false);
    }
  };

  const shutdownService = async () => {
    const bridge = getDesktopHostBridge();
    if (desktopHost && bridge) {
      setToast("正在關閉星塵檔案…");
      bridge.postMessage({ type: "close-app" });
      return;
    }
    try {
      await fetch("/api/shutdown", { method: "POST" });
    } catch {
      // The request can disconnect while the local listener is shutting down.
    }
    setStatus({ available: false });
    setToast("本機服務已停止；已載入的畫面仍可繼續瀏覽");
  };

  const downloadDiagnostics = () => {
    window.location.assign("/api/diagnostics/download");
  };

  return (
    <main className="archive-shell">
      <header className="topbar">
        <a className="brand" href="#top" aria-label="回到星塵檔案頂端">
          <span className="brand-glyph" aria-hidden="true">✦</span>
          <span>
            <strong>星塵檔案</strong>
            <small>本機抽卡檔案館</small>
          </span>
        </a>
        <div className="topbar-actions">
          <span className={`local-pill${status.available ? " is-online" : ""}`}>
            <i aria-hidden="true" />
            {status.available ? "本機服務已連線" : "僅瀏覽器模式"}
          </span>
          <button
            className="button button--ghost import-button"
            onClick={() => fileInputRef.current?.click()}
          >
            匯入 UIGF
          </button>
          <details className="export-menu">
            <summary className="button button--ghost">匯出</summary>
            <div className="export-menu__panel">
              <span className="export-menu__heading">UIGF v4.2</span>
              <button
                className="export-menu__item"
                disabled={exportUnavailable}
                onClick={() => exportUigf("all")}
              >
                <strong>完整檔案</strong>
                <small>全部遊戲 · 全部帳號 · {formatCompact(archive.records.length)} 筆</small>
              </button>
              <button
                className="export-menu__item"
                disabled={gameExportUnavailable}
                onClick={() => exportUigf("game")}
              >
                <strong>目前遊戲</strong>
                <small>
                  {gameFilter === "all"
                    ? "請先選擇一款遊戲"
                    : `${GAME_META[gameFilter].name} · 所有帳號 · ${formatCompact(gameExportRecords.length)} 筆`}
                </small>
              </button>
              <button
                className="export-menu__item"
                disabled={accountExportUnavailable}
                onClick={() => exportUigf("account")}
              >
                <strong>目前帳號</strong>
                <small>
                  {selectedAccount
                    ? `${GAME_META[selectedAccount.game].name} · UID ${showUid(selectedAccount.uid)} · ${formatCompact(accountExportRecords.length)} 筆`
                    : "請先選擇一個帳號"}
                </small>
              </button>
              <span className="export-menu__heading export-menu__heading--divider">其他格式</span>
              <button
                className="export-menu__item"
                disabled={exportUnavailable}
                onClick={exportCsv}
              >
                <strong>CSV 完整檔案</strong>
                <small>全部遊戲 · 全部帳號</small>
              </button>
            </div>
          </details>
          <button className="button button--primary" onClick={() => setSyncOpen(true)}>
            <span aria-hidden="true">↻</span> 同步記錄
          </button>
          <input
            ref={fileInputRef}
            className="visually-hidden"
            type="file"
            accept=".json,application/json"
            onChange={(event) => {
              const file = event.target.files?.[0];
              if (file) handleImport(file);
            }}
          />
        </div>
      </header>

      <section className="hero" id="top">
        <div className="hero-copy">
          <div className="hero-kicker">
            <span>{sourceLabel(archive.source)}</span>
            <span>{archive.records.length ? `更新於 ${formatRelativeTime(archive.updatedAt)}` : "尚未同步"}</span>
          </div>
          <h1>
            你的每一次相遇，<br />
            都留在自己的電腦裡。
          </h1>
          <p>
            一次整理原神祈願、星穹鐵道躍遷與絕區零調頻。網址授權只在同步當下使用，記錄不經過第三方伺服器。
          </p>
          <div className="hero-games" aria-label="已整理的遊戲">
            {GAME_ORDER.map((game) => (
              <span key={game}>
                <GameMark game={game} small />
                {GAME_META[game].name}
              </span>
            ))}
          </div>
        </div>
        <div className="hero-ledger" aria-label="抽卡檔案總覽">
          <div className="ledger-head">
            <span>ARCHIVE / 001</span>
            <span>{archive.source === "demo" ? "DEMO" : "LOCAL"}</span>
          </div>
          <strong>{formatCompact(gameRecords.length)}</strong>
          <p>筆抽卡記錄</p>
          <div className="ledger-rule" />
          <dl>
            <div><dt>高稀有度</dt><dd>{highCount}</dd></div>
            <div><dt>遊戲</dt><dd>{gameCount || 0} / 3</dd></div>
            <div><dt>帳號</dt><dd>{accountCount}</dd></div>
          </dl>
        </div>
      </section>

      {archive.source === "demo" && (
        <aside className="demo-notice">
          <span className="demo-notice__mark">示</span>
          <div>
            <strong>目前顯示示範資料</strong>
            <p>匯入 UIGF，或在本機完整版按「同步記錄」，就會換成你的真實檔案。</p>
          </div>
          <button onClick={() => setSyncOpen(true)}>開始整理</button>
        </aside>
      )}

      {archiveLoadError && (
        <aside className="demo-notice" role="alert">
          <span className="demo-notice__mark" aria-hidden="true">!</span>
          <div>
            <strong>本機服務已連線，但檔案未載入</strong>
            <p>{archiveLoadError}</p>
          </div>
          {status.available && <button onClick={downloadDiagnostics}>下載診斷日誌</button>}
        </aside>
      )}

      {status.available && status.recovery && (
        <aside className="demo-notice" role="alert">
          <span className="demo-notice__mark" aria-hidden="true">!</span>
          <div>
            <strong>
              {status.recovery.damagedFile ? "抽卡檔案損壞" : "找不到抽卡檔案"}，
              {status.recovery.records ? "已改用先前的完好版本" : "而且沒有可用的備份"}
            </strong>
            <p>
              {status.recovery.records
                ? `現在使用的是 ${formatRelativeTime(new Date(Number(status.recovery.savedAt) * 1000).toISOString())} 更新的版本，共 ${formatCompact(status.recovery.records)} 筆。請再同步一次，補上之後的記錄。`
                : "請重新同步、匯入先前匯出的 UIGF，或帶入舊版記錄。"}
              {status.recovery.damagedFile
                ? `損壞的檔案沒有刪除，保留在 ${status.recovery.damagedFile}。`
                : "如果是想從頭開始，請關閉程式後刪除整個 local\\data 資料夾。"}
            </p>
          </div>
        </aside>
      )}

      {status.available && !archiveLoadError && archive.source === "service" && !archive.records.length && (
        <aside className="demo-notice">
          <span className="demo-notice__mark" aria-hidden="true">始</span>
          <div>
            <strong>檔案館還是空的</strong>
            <p>在遊戲裡打開一次抽卡歷史頁面，再按「同步記錄」。如果用過舊版星塵檔案，也可以把旁邊舊資料夾裡的記錄合併進來，舊資料夾不會被更動。</p>
          </div>
          <button onClick={importPrevious} disabled={importingPrevious}>
            {importingPrevious ? "讀取中…" : "帶入舊版記錄"}
          </button>
        </aside>
      )}

      {newProgram && (
        <aside className="demo-notice">
          <span className="demo-notice__mark" aria-hidden="true">版</span>
          <div>
            <strong>星塵檔案 v{newProgram.version} 已經發布</strong>
            <p>你正在使用 v{APP_VERSION}。先關閉程式，再把壓縮檔裡「星塵檔案」資料夾的內容複製到目前的資料夾，並選擇取代檔案。抽卡記錄存在 local\data，不會被動到。</p>
          </div>
          <div className="demo-notice__actions">
            <a href={newProgram.url} target="_blank" rel="noreferrer">查看與下載 ↗</a>
            <button onClick={() => changeUpdateSettings({ skippedVersion: newProgram.version })}>
              略過這一版
            </button>
          </div>
        </aside>
      )}

      {updates?.itemIndex && (
        <aside className="demo-notice">
          <span className="demo-notice__mark" aria-hidden="true">新</span>
          <div>
            <strong>有新的道具索引（{updates.itemIndex.version}）</strong>
            <p>
              收錄了新的角色、武器或頭像，不必重新下載程式。
              {missingItemIds > 0 && `目前有 ${missingItemIds} 筆原神記錄缺少道具編號，更新後多半就會補上。`}
            </p>
          </div>
          <button onClick={updateItemIndex} disabled={updatingIndex}>
            {updatingIndex ? "更新中…" : "更新索引"}
          </button>
        </aside>
      )}

      {status.available && missingItemIds > 0 && !updates?.itemIndex && (
        <aside className="demo-notice">
          <span className="demo-notice__mark" aria-hidden="true">新</span>
          <div>
            <strong>有 {missingItemIds} 筆原神記錄還沒有道具編號</strong>
            <p>多半是新版本剛推出的角色或武器，抽數與保底統計不受影響。等道具索引收錄之後，更新索引就會自動補上。</p>
          </div>
          <button onClick={checkUpdates} disabled={checkingUpdates}>
            {checkingUpdates ? "檢查中…" : "檢查更新"}
          </button>
        </aside>
      )}

      <div className="archive-scope">
        <nav className="game-tabs" aria-label="切換遊戲">
          <button
            className={gameFilter === "all" ? "is-active" : ""}
            onClick={() => handleGameFilterChange("all")}
          >
            全部遊戲 <span>{archive.records.length}</span>
          </button>
          {GAME_ORDER.map((game) => {
            const count = archive.records.filter((record) => record.game === game).length;
            return (
              <button
                key={game}
                className={gameFilter === game ? "is-active" : ""}
                onClick={() => handleGameFilterChange(game)}
              >
                <GameMark game={game} small />
                {GAME_META[game].name} <span>{count}</span>
              </button>
            );
          })}
        </nav>
        {archive.accounts.length > 1 && (
          <label className="account-picker" htmlFor="account-filter">
            <span>查看帳號</span>
            <select
              id="account-filter"
              value={effectiveAccountFilter}
              onChange={(event) => handleAccountFilterChange(event.target.value)}
            >
              <option value={ALL_ACCOUNTS}>
                {gameFilter === "all"
                  ? `全部帳號（彙總 ${visibleAccountOptions.length}）`
                  : `${GAME_META[gameFilter].name} · 全部帳號（彙總 ${visibleAccountOptions.length}）`}
              </option>
              {GAME_ORDER.map((game) => {
                const accounts = visibleAccountOptions.filter((account) => account.game === game);
                if (!accounts.length) return null;
                return (
                  <optgroup key={game} label={GAME_META[game].name}>
                    {accounts.map((account) => (
                      <option key={getAccountKey(account)} value={getAccountKey(account)}>
                        {GAME_META[game].name} · UID {showUid(account.uid)}
                      </option>
                    ))}
                  </optgroup>
                );
              })}
            </select>
          </label>
        )}
      </div>

      <section className="stats-grid" aria-label="統計摘要">
        <StatCard
          eyebrow="總抽數"
          value={formatCompact(gameRecords.length)}
          note={`${midCount + highCount} 次四星／A 級以上`}
          accent
        />
        <StatCard
          eyebrow="高稀有度"
          value={String(highCount)}
          note={highCount ? `約每 ${Math.round(gameRecords.length / highCount)} 抽一次` : "尚無記錄"}
        />
        <StatCard
          eyebrow="平均出金"
          value={averagePity ? `${averagePity} 抽` : "—"}
          note={completePityCount ? `依 ${completePityCount} 次完整區間計算` : "需要更多完整記錄"}
        />
        <StatCard
          eyebrow="目前最深保底"
          value={deepestPool ? `${deepestPool.current} 抽` : "—"}
          note={deepestPool
            ? `${GAME_META[deepestPool.game].name} · UID ${showUid(deepestPool.uid)}`
            : "尚無卡池資料"}
        />
      </section>

      <section className="dashboard-grid">
        <article className="panel chart-panel">
          <div className="panel-heading">
            <div>
              <span className="section-index">01</span>
              <div><h2>抽卡節奏</h2><p>近七個月的記錄分布</p></div>
            </div>
            <span className="panel-note">每柱代表一個月</span>
          </div>
          {gameRecords.length ? (
            <div className="month-chart" role="img" aria-label="近七個月抽卡數量長條圖">
              {monthly.map((bucket) => (
                <div className="month-column" key={bucket.key}>
                  <div className="month-value">{bucket.total}</div>
                  <div className="bar-track">
                    <div
                      className="bar-stack"
                      style={{ height: `${(bucket.total / maxMonth) * 100}%` }}
                    >
                      {GAME_ORDER.filter((game) => bucket.byGame[game] > 0).map((game) => (
                        <i
                          key={game}
                          style={{ flexGrow: bucket.byGame[game], background: GAME_META[game].accent }}
                          title={`${GAME_META[game].name}：${bucket.byGame[game]} 抽`}
                        />
                      ))}
                    </div>
                  </div>
                  <span>{bucket.label}</span>
                </div>
              ))}
            </div>
          ) : (
            <EmptyBars />
          )}
          <div className="chart-legend">
            {GAME_ORDER.map((game) => (
              <span key={game}><i style={{ background: GAME_META[game].accent }} />{GAME_META[game].name}</span>
            ))}
          </div>
        </article>

        <article className="panel gold-panel">
          <div className="panel-heading">
            <div>
              <span className="section-index">02</span>
              <div><h2>最近出金</h2><p>高稀有度相遇紀錄</p></div>
            </div>
          </div>
          {!pityEvents.length && <div className="table-empty">尚無高稀有度記錄</div>}
          <div className="gold-list">
            {pityEvents.slice(0, 4).map(({ record, pity }) => (
              <div className="gold-row" key={`${record.game}:${record.uid}:${record.id}`}>
                <span className="gold-image">
                  <ItemImage record={record} />
                  <GameMark game={record.game} small />
                </span>
                <div>
                  <strong>{getItemLabel(record).name}</strong>
                  <span>{getRecordPoolLabel(record)} · UID {showUid(record.uid)} · {record.time.slice(0, 10)}</span>
                </div>
                <div className="pity-ticket">
                  <strong>{pity}</strong>
                  <small>抽</small>
                </div>
              </div>
            ))}
          </div>
        </article>
      </section>

      <PullHistory pools={poolSummaries} events={pityEvents} showUid={showUid} />

      <section className="panel pity-panel">
        <div className="panel-heading">
          <div>
            <span className="section-index">04</span>
            <div><h2>保底進度</h2><p>依遊戲、帳號與共享保底卡池分開計算</p></div>
          </div>
          <span className="panel-note">依各卡池機制的參考上限</span>
        </div>
        {!visiblePools.length && <div className="table-empty">同步或匯入後，這裡會顯示各卡池的保底進度</div>}
        <div className="pity-grid">
          {visiblePools.map((pool) => {
            const percent = Math.min(100, (pool.current / pool.cap) * 100);
            return (
              <article className="pity-card" key={pool.key}>
                <div className="pity-card__head">
                  <GameMark game={pool.game} small />
                  <div>
                    <strong>{pool.label}</strong>
                    <span>{GAME_META[pool.game].name} · UID {showUid(pool.uid)} · 累計 {pool.total} 抽</span>
                  </div>
                  <b>{pool.current}<small> / {pool.cap}</small></b>
                </div>
                <div className="pity-track">
                  <i
                    style={{
                      width: `${percent}%`,
                      background: GAME_META[pool.game].accent,
                    }}
                  />
                  <span style={{ left: "82%" }} title="進度參考線" />
                </div>
                <div className="pity-card__foot">
                  <span>{pool.latestHigh ? `上次：${getItemLabel(pool.latestHigh).name}` : "尚未出金"}</span>
                  <span>距參考上限至多 {Math.max(0, pool.cap - pool.current)} 抽</span>
                </div>
              </article>
            );
          })}
        </div>
        {poolSummaries.length > POOL_PREVIEW_COUNT && (
          <div className="table-footer">
            <span>顯示 {visiblePools.length} / {poolSummaries.length} 個卡池</span>
            <button onClick={() => setShowAllPools((shown) => !shown)}>
              {showAllPools ? "只看抽數最多的卡池" : "顯示全部卡池"}
            </button>
          </div>
        )}
      </section>

      <section className="panel records-panel">
        <div className="records-heading">
          <div className="panel-heading">
            <div>
              <span className="section-index">05</span>
              <div><h2>記錄明細</h2><p>依名稱、種類或卡池快速尋找</p></div>
            </div>
          </div>
          <div className="records-tools">
            <label className="search-box">
              <span aria-hidden="true">⌕</span>
              <input
                value={query}
                onChange={(event) => {
                  setQuery(event.target.value);
                  setVisibleCount(12);
                }}
                placeholder="搜尋名稱或卡池"
                aria-label="搜尋抽卡記錄"
              />
            </label>
            <div className="rank-filter" aria-label="稀有度篩選">
              {(["all", "high", "mid"] as RankFilter[]).map((rank) => (
                <button
                  key={rank}
                  className={rankFilter === rank ? "is-active" : ""}
                  onClick={() => {
                    setRankFilter(rank);
                    setVisibleCount(12);
                  }}
                >
                  {rank === "all" ? "全部" : rank === "high" ? "5★ / S" : "4★ / A"}
                </button>
              ))}
            </div>
          </div>
        </div>
        <div className="table-wrap">
          <table>
            <thead>
              <tr>
                <th>遊戲</th>
                <th>時間</th>
                <th>獲得項目</th>
                <th>稀有度</th>
                <th>卡池</th>
                <th>UID</th>
              </tr>
            </thead>
            <tbody>
              {filteredRecords.slice(0, visibleCount).map((record) => (
                <RecordRow
                  key={`${record.game}:${record.uid}:${record.id}`}
                  record={record}
                  uid={showUid(record.uid)}
                />
              ))}
            </tbody>
          </table>
          {!filteredRecords.length && (
            <div className="table-empty">{gameRecords.length ? "找不到符合條件的記錄" : "尚無記錄"}</div>
          )}
        </div>
        <div className="table-footer">
          <span>顯示 {Math.min(visibleCount, filteredRecords.length)} / {filteredRecords.length} 筆</span>
          {visibleCount < filteredRecords.length && (
            <button onClick={() => setVisibleCount((count) => count + 20)}>載入更多</button>
          )}
        </div>
      </section>

      <footer>
        <div>
          <span className="brand-glyph" aria-hidden="true">✦</span>
          <div>
            <strong>星塵檔案 v{APP_VERSION}{indexVersion && <small> · 道具索引 {indexVersion}</small>}</strong>
            <p>非官方本機工具，與 HoYoverse／米哈遊無關。</p>
          </div>
        </div>
        <div className="footer-links">
          <a href="https://uigf.org/zh/standards/uigf.html" target="_blank" rel="noreferrer">支援 UIGF v4.2 ↗</a>
          <span>資料預設只保留在本機</span>
          {status.available && (
            <button
              onClick={importPrevious}
              disabled={importingPrevious}
              title="合併旁邊舊版星塵檔案資料夾裡的記錄；舊資料夾不會被更動"
            >
              {importingPrevious ? "讀取舊版中…" : "帶入舊版記錄"}
            </button>
          )}
          {status.available && (
            <button
              onClick={checkUpdates}
              disabled={checkingUpdates}
              title="向 GitHub 查詢有沒有新版程式與道具索引；不會送出你的任何資料"
            >
              {checkingUpdates ? "檢查中…" : "檢查更新"}
            </button>
          )}
          {status.available && (
            <label title="每次啟動時向 GitHub 查詢一次；不會送出你的任何資料">
              <input
                type="checkbox"
                checked={updateSettings.automatic}
                onChange={(event) => changeUpdateSettings({ automatic: event.target.checked })}
              />
              啟動時檢查
            </label>
          )}
          <label title="截圖或直播時，把畫面上的 UID 遮成 900•••01 這種形式；存檔與匯出不受影響">
            <input
              type="checkbox"
              checked={uidHidden}
              onChange={(event) => changeUidHidden(event.target.checked)}
            />
            隱藏 UID
          </label>
          {status.available && <button onClick={downloadDiagnostics}>下載診斷記錄</button>}
          {status.available && (
            <button onClick={shutdownService}>
              {desktopHost ? "關閉應用程式" : "停止本機服務"}
            </button>
          )}
        </div>
      </footer>

      <dialog
        ref={syncDialogRef}
        className="sync-modal"
        aria-labelledby="sync-title"
        onCancel={(event) => {
          event.preventDefault();
          closeSyncModal();
        }}
        onClose={() => setSyncOpen(false)}
        onMouseDown={(event) => {
          // The content fills the dialog, so only the backdrop hits the dialog itself.
          if (event.target === event.currentTarget) closeSyncModal();
        }}
      >
        {syncOpen && (
          <div className="sync-modal__body">
            <button className="modal-close" onClick={closeSyncModal} aria-label="關閉同步視窗">×</button>
            <span className="modal-kicker">LOCAL SYNC</span>
            <h2 id="sync-title">把最新記錄收進檔案</h2>
            <p className="modal-intro">先在遊戲內開啟一次抽卡歷史頁面，讓快取留下最新的臨時授權網址。</p>

            <div className="auto-sync">
              <div className="auto-sync__heading">
                <span><strong>從本機自動尋找</strong><small>每次只掃描你選的一款遊戲</small></span>
                <b>建議</b>
              </div>
              <div className="auto-sync__games" role="group" aria-label="選擇要自動同步的遊戲">
                {GAME_ORDER.map((game) => (
                  <button
                    key={game}
                    onClick={() => handleSync(true, game)}
                    disabled={syncing || copyingLink !== null}
                    aria-label={`自動尋找並同步${GAME_META[game].name}`}
                    aria-busy={syncingGame === game}
                  >
                    <GameMark game={game} small />
                    <span>
                      <strong>{GAME_META[game].name}</strong>
                      <small>{syncingGame === game ? "同步中…" : "只找這款遊戲"}</small>
                    </span>
                  </button>
                ))}
              </div>
              <label className="full-scan">
                <input
                  type="checkbox"
                  checked={fullScan}
                  onChange={(event) => setFullScan(event.target.checked)}
                  disabled={syncing}
                />
                <span>
                  完整重新掃描
                  <small>比對官方保留的全部記錄，補回以前漏掉的部分；需要較長時間</small>
                </span>
              </label>
            </div>

            {syncing && (
              <div className="sync-progress">
                <p role="status" aria-live="polite">
                  {syncProgress ? describeSyncProgress(syncProgress) : "正在開始同步…"}
                </p>
                <button onClick={() => syncAbortRef.current?.abort()}>取消</button>
                <progress
                  aria-label="已完成的卡池"
                  max={syncProgress?.poolCount || 1}
                  value={syncProgress?.poolIndex ? syncProgress.poolIndex - 1 : 0}
                />
              </div>
            )}
            {syncError && <p className="sync-error" role="alert">{syncError}</p>}

            <div className="sync-divider"><span>或手動貼入</span></div>
            <div className="manual-sync">
              <div className="manual-games" aria-label="選擇網址所屬遊戲">
                {GAME_ORDER.map((game) => (
                  <button
                    key={game}
                    className={syncGame === game ? "is-active" : ""}
                    onClick={() => setSyncGame(game)}
                  >
                    <GameMark game={game} small /> {GAME_META[game].name}
                  </button>
                ))}
              </div>
              <textarea
                value={syncUrl}
                onChange={(event) => setSyncUrl(event.target.value)}
                placeholder="貼上抽卡歷史頁的完整網址"
                aria-label="抽卡歷史網址"
                rows={3}
              />
              <button
                className="button button--dark"
                onClick={() => handleSync(false)}
                disabled={syncing || copyingLink !== null || !syncUrl.trim()}
              >
                使用這個網址同步
              </button>
            </div>

            <div className="sync-divider"><span>或複製給其他分析網站</span></div>
            <div className="link-copy">
              <p>找出最近在遊戲裡開啟的抽卡網址，確認有效後放進剪貼簿。拿到網址的人在失效前都能讀取你的抽卡紀錄，請只貼到信任的網站。</p>
              <div className="link-copy__games" role="group" aria-label="選擇要複製網址的遊戲">
                {GAME_ORDER.map((game) => (
                  <button
                    key={game}
                    onClick={() => copyLink(game)}
                    disabled={!status.available || syncing || copyingLink !== null}
                    aria-busy={copyingLink === game}
                  >
                    {copyingLink === game ? "確認網址中…" : `複製${GAME_META[game].name}網址`}
                  </button>
                ))}
              </div>
              {copyResult && (
                <p className={copyResult.ok ? "link-copy__done" : "sync-error"} role="status">
                  {copyResult.text}
                </p>
              )}
            </div>

            <aside className="security-note">
              <span aria-hidden="true">✓</span>
              <p><strong>臨時授權網址不會被保存</strong>診斷記錄也不含 AuthKey、完整網址或完整 UID。</p>
            </aside>
            {!status.available && (
              <p className="service-hint">這個預覽目前只能匯入檔案；請開啟下載包裡的「啟動星塵檔案」使用自動掃描。</p>
            )}
          </div>
        )}
      </dialog>

      {toast && <div className="toast" role="status">{toast}</div>}
    </main>
  );
}

function RecordRow({ record, uid }: { record: PullRecord; uid: string }) {
  const item = getItemLabel(record);
  return (
    <tr>
      <td><GameMark game={record.game} small /><span className="mobile-game-name">{GAME_META[record.game].name}</span></td>
      <td><time>{record.time.slice(0, 10)}<small>{record.time.slice(11, 16)}</small></time></td>
      <td>
        <div className="record-item">
          <ItemImage record={record} />
          <div><strong>{item.name}</strong><small>{item.type}</small></div>
        </div>
      </td>
      <td><span className={`rarity rarity--${getRarityLevel(record)}`}>{getRarityLabel(record)}</span></td>
      <td>{getRecordPoolLabel(record)}</td>
      <td><code>{uid}</code></td>
    </tr>
  );
}
