"use client";

import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react";
import { DEMO_ARCHIVE } from "../lib/demo-data";
import {
  ALL_ACCOUNTS,
  getAccountKey,
  getScopedAccounts,
  getScopedRecords,
  maskUid,
  normalizeAccountFilter,
  type AccountFilter,
} from "../lib/accounts";
import {
  getAveragePity,
  getMonthlyBuckets,
  getPityEvents,
  getPoolSummaries,
} from "../lib/stats";
import {
  GAME_META,
  getRarityLabel,
  getPoolLabel,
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
  mergeArchives,
  parseUigf,
  toCsv,
  toUigf,
} from "../lib/uigf";
import { scopeArchiveForUigf } from "../lib/export-scope";
import "./gacha-archive.css";

const GAME_ORDER: GameKey[] = ["hk4e", "hkrpg", "nap"];
const LOCAL_CACHE_KEY = "stardust-archive-uigf-v4";
const CLIENT_ERROR_MESSAGE_LIMIT = 240;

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
  const meta = GAME_META[game];
  return (
    <span
      className={`game-mark${small ? " game-mark--small" : ""}`}
      style={{ "--game-accent": meta.accent } as React.CSSProperties}
      aria-hidden="true"
    >
      {meta.short}
    </span>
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

export default function GachaArchive() {
  const [archive, setArchive] = useState<ArchiveState>(DEMO_ARCHIVE);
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
  const [toast, setToast] = useState<string | null>(null);
  const [archiveLoadError, setArchiveLoadError] = useState<string | null>(null);
  const desktopHost = useSyncExternalStore(
    subscribeDesktopHost,
    getDesktopHostSnapshot,
    getDesktopHostServerSnapshot,
  );
  const fileInputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    let cancelled = false;
    const hydrate = async () => {
      const saved = localStorage.getItem(LOCAL_CACHE_KEY);
      if (saved) {
        try {
          const localArchive = archiveFromUigf(JSON.parse(saved), "import");
          if (localArchive.records.length && !cancelled) setArchive(localArchive);
        } catch {
          localStorage.removeItem(LOCAL_CACHE_KEY);
        }
      }

      const statusRequest = fetch("/api/status", { cache: "no-store" }).then(async (response) => {
        if (!response.ok) throw new Error(`status HTTP ${response.status}`);
        return response.json() as Promise<Omit<ServiceStatus, "available">>;
      });
      const archiveRequest = fetchServiceArchive("hydrate");
      const [statusResult, archiveResult] = await Promise.allSettled([
        statusRequest,
        archiveRequest,
      ]);
      if (cancelled) return;

      const serviceAvailable = statusResult.status === "fulfilled";
      if (serviceAvailable) {
        setStatus({ ...statusResult.value, available: true });
      } else {
        setStatus({ available: false });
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
    const timer = window.setTimeout(() => setToast(null), 3600);
    return () => window.clearTimeout(timer);
  }, [toast]);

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
        return [record.name, record.itemType, getPoolLabel(record.game, record.gachaType)]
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
    if (syncing) return;
    setSyncOpen(false);
    setSyncUrl("");
  };

  const handleImport = async (file: File) => {
    try {
      const raw = await file.text();
      const json = JSON.parse(raw);
      const normalized = parseUigf(json);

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
      setToast(`已匯入 ${file.name}`);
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
    setSyncing(true);
    setSyncingGame(automatic ? targetGame : null);
    try {
      const response = await fetch("/api/sync", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(
          automatic ? { game: targetGame } : { url: syncUrl.trim(), game: syncGame },
        ),
      });
      const json = await response.json().catch(() => ({}));
      if (!response.ok) {
        const message = json.error?.message ?? json.message ?? "同步失敗";
        const diagnostic = json.diagnosticId ? `（診斷編號 ${json.diagnosticId}）` : "";
        throw new Error(`${message}${diagnostic}`);
      }
      const next = await fetchServiceArchive("sync_refresh");
      setArchive(next);
      setArchiveLoadError(null);
      setStatus((current) => ({
        ...current,
        available: true,
        lastSync: new Date().toISOString(),
      }));
      setSyncOpen(false);
      setSyncUrl("");
      const resultSummary = Array.isArray(json.results)
        ? json.results.map((result: { game: GameKey; status?: string; added?: number }) => {
            const name = GAME_META[result.game]?.name ?? result.game;
            if (result.status === "synced") {
              const added = result.added ?? 0;
              return added > 0 ? `${name} +${added}` : `${name}已是最新`;
            }
            if (result.status === "not_found") return `${name}略過`;
            return `${name}未完成`;
          }).join("、")
        : "";
      setToast(
        `同步完成${resultSummary ? `：${resultSummary}` : ""}；目前共有 ${formatCompact(next.records.length)} 筆記錄`,
      );
    } catch (error) {
      setToast(error instanceof Error ? error.message : "同步失敗");
    } finally {
      setSyncing(false);
      setSyncingGame(null);
      setSyncUrl("");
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
      scopeLabel = `${GAME_META[selectedAccount.game].name} UID ${maskUid(selectedAccount.uid)}`;
      filenameScope = `-${GAME_META[selectedAccount.game].name}-${privateAccountFileLabel(selectedAccount.uid)}`;
    }

    if (!scopedArchive.records.length) {
      setToast("目前範圍沒有可匯出的抽卡記錄");
      return;
    }

    let serialized: string;
    try {
      serialized = JSON.stringify(toUigf(scopedArchive), null, 2);
    } catch (error) {
      const message = error instanceof Error ? error.message : "資料不完整，無法匯出 UIGF";
      setToast(message);
      if (status.available) reportClientError("export.validation_failed", error, target);
      return;
    }

    if (target === "all" && status.available && archive.source === "service") {
      window.location.assign("/api/export/uigf");
      return;
    }

    downloadText(
      `星塵檔案-UIGF-v4.2${filenameScope}-${new Date().toISOString().slice(0, 10)}.json`,
      serialized,
      "application/json;charset=utf-8",
    );
    setToast(`已匯出 ${scopeLabel} 的 UIGF`);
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
                    ? `${GAME_META[selectedAccount.game].name} · UID ${maskUid(selectedAccount.uid)} · ${formatCompact(accountExportRecords.length)} 筆`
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
            <span>更新於 {formatRelativeTime(archive.updatedAt)}</span>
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
                        {GAME_META[game].name} · UID {maskUid(account.uid)}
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
            ? `${GAME_META[deepestPool.game].name} · UID ${maskUid(deepestPool.uid)}`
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
                  <div className="month-value">{bucket.total || ""}</div>
                  <div className="bar-track">
                    <div
                      className="bar-stack"
                      style={{ height: `${Math.max(bucket.total ? 8 : 0, (bucket.total / maxMonth) * 100)}%` }}
                    >
                      {GAME_ORDER.map((game) => {
                        const share = bucket.total ? (bucket.byGame[game] / bucket.total) * 100 : 0;
                        return (
                          <i
                            key={game}
                            style={{ height: `${share}%`, background: GAME_META[game].accent }}
                            title={`${GAME_META[game].name}：${bucket.byGame[game]} 抽`}
                          />
                        );
                      })}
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
          <div className="gold-list">
            {pityEvents.slice(0, 4).map(({ record, pity }) => (
              <div className="gold-row" key={`${record.game}:${record.uid}:${record.id}`}>
                <GameMark game={record.game} />
                <div>
                  <strong>{record.name}</strong>
                  <span>{getPoolLabel(record.game, record.gachaType)} · UID {maskUid(record.uid)} · {record.time.slice(0, 10)}</span>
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

      <section className="panel pity-panel">
        <div className="panel-heading">
          <div>
            <span className="section-index">03</span>
            <div><h2>保底進度</h2><p>依遊戲、帳號與共享保底卡池分開計算</p></div>
          </div>
          <span className="panel-note">依各卡池機制的參考上限</span>
        </div>
        <div className="pity-grid">
          {poolSummaries.slice(0, 6).map((pool) => {
            const percent = Math.min(100, (pool.current / pool.cap) * 100);
            return (
              <article className="pity-card" key={pool.key}>
                <div className="pity-card__head">
                  <GameMark game={pool.game} small />
                  <div>
                    <strong>{pool.label}</strong>
                    <span>{GAME_META[pool.game].name} · UID {maskUid(pool.uid)} · 累計 {pool.total} 抽</span>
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
                  <span>{pool.latestHigh ? `上次：${pool.latestHigh.name}` : "尚未出金"}</span>
                  <span>距參考上限至多 {Math.max(0, pool.cap - pool.current)} 抽</span>
                </div>
              </article>
            );
          })}
        </div>
      </section>

      <section className="panel records-panel">
        <div className="records-heading">
          <div className="panel-heading">
            <div>
              <span className="section-index">04</span>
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
                <RecordRow key={`${record.game}:${record.uid}:${record.id}`} record={record} />
              ))}
            </tbody>
          </table>
          {!filteredRecords.length && (
            <div className="table-empty">找不到符合條件的記錄</div>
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
          <div><strong>星塵檔案</strong><p>非官方本機工具，與 HoYoverse／米哈遊無關。</p></div>
        </div>
        <div className="footer-links">
          <a href="https://uigf.org/zh/standards/uigf.html" target="_blank" rel="noreferrer">支援 UIGF v4.2 ↗</a>
          <span>資料預設只保留在本機</span>
          {status.available && <button onClick={downloadDiagnostics}>下載診斷記錄</button>}
          {status.available && (
            <button onClick={shutdownService}>
              {desktopHost ? "關閉應用程式" : "停止本機服務"}
            </button>
          )}
        </div>
      </footer>

      {syncOpen && (
        <div className="modal-backdrop" role="presentation" onMouseDown={closeSyncModal}>
          <section
            className="sync-modal"
            role="dialog"
            aria-modal="true"
            aria-labelledby="sync-title"
            onMouseDown={(event) => event.stopPropagation()}
          >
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
                    disabled={syncing}
                    aria-label={`自動尋找並同步${GAME_META[game].name}`}
                    aria-busy={syncingGame === game}
                  >
                    <GameMark game={game} small />
                    <span>
                      <strong>{GAME_META[game].name}</strong>
                      <small>{syncingGame === game ? "正在尋找並同步…" : "只找這款遊戲"}</small>
                    </span>
                  </button>
                ))}
              </div>
              <p className="visually-hidden" role="status" aria-live="polite">
                {syncingGame ? `正在尋找並同步${GAME_META[syncingGame].name}` : ""}
              </p>
            </div>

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
                disabled={syncing || !syncUrl.trim()}
              >
                使用這個網址同步
              </button>
            </div>

            <aside className="security-note">
              <span aria-hidden="true">✓</span>
              <p><strong>臨時授權網址不會被保存</strong>診斷記錄也不含 AuthKey、完整網址或完整 UID。</p>
            </aside>
            {!status.available && (
              <p className="service-hint">這個預覽目前只能匯入檔案；請開啟下載包裡的「啟動星塵檔案」使用自動掃描。</p>
            )}
          </section>
        </div>
      )}

      {toast && <div className="toast" role="status">{toast}</div>}
    </main>
  );
}

function RecordRow({ record }: { record: PullRecord }) {
  return (
    <tr>
      <td><GameMark game={record.game} small /><span className="mobile-game-name">{GAME_META[record.game].name}</span></td>
      <td><time>{record.time.slice(0, 10)}<small>{record.time.slice(11, 16)}</small></time></td>
      <td><strong>{record.name}</strong><small>{record.itemType}</small></td>
      <td><span className={`rarity rarity--${isHighRarity(record) ? "high" : isMidRarity(record) ? "mid" : "base"}`}>{getRarityLabel(record)}</span></td>
      <td>{getPoolLabel(record.game, record.gachaType)}</td>
      <td><code>{maskUid(record.uid)}</code></td>
    </tr>
  );
}
