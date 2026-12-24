import { useState } from "react";
import { getAccountKey } from "../lib/accounts";
import { getItemLabel } from "../lib/items";
import { getAveragePity, getPoolId, type PityEvent, type PoolSummary } from "../lib/stats";
import { GAME_META, getRecordPoolLabel } from "../lib/types";
import ItemImage from "./ItemImage";

const HISTORY_PREVIEW_COUNT = 20;

/** The account that pulled last, and the pool it uses most. The pools come sorted by use. */
function getDefaultPool(pools: PoolSummary[]): PoolSummary | undefined {
  if (!pools.length) return undefined;
  const latest = pools.reduce((a, b) => (b.lastPullAt > a.lastPullAt ? b : a));
  return pools.find((pool) => getAccountKey(pool) === getAccountKey(latest));
}

function PullBar({ pulls, cap, atLeast }: { pulls: number; cap: number; atLeast: boolean }) {
  return (
    <div className="history-track">
      <div
        className={`history-bar${atLeast ? " history-bar--at-least" : ""}`}
        style={{ "--share": Math.min(1, pulls / cap) } as React.CSSProperties}
      >
        <span>{atLeast && "至少 "}{pulls} 抽</span>
      </div>
    </div>
  );
}

/** How many pulls each gold item took, for one pool of one account at a time. */
export default function PullHistory({
  pools,
  events,
  showUid,
}: {
  pools: PoolSummary[];
  events: PityEvent[];
  showUid: (uid: string) => string;
}) {
  const [chosenPool, setChosenPool] = useState("");
  const [showAll, setShowAll] = useState(false);

  const accounts = [...new Set(pools.map(getAccountKey))].sort();
  const poolsOf = (account: string) => pools.filter((pool) => getAccountKey(pool) === account);
  // The filters at the top of the page can hide the chosen pool for a while.
  const pool = pools.find(({ key }) => key === chosenPool) ?? getDefaultPool(pools);
  const golds = events.filter(({ record }) => getPoolId(record) === pool?.key);
  const average = getAveragePity(golds);

  const changeAccount = (account: string) => {
    const own = poolsOf(account);
    const samePool = own.find(({ game, type }) => game === pool?.game && type === pool.type);
    setChosenPool((samePool ?? own[0]).key);
  };

  return (
    <section className="panel history-panel">
      <div className="panel-heading">
        <div>
          <span className="section-index">03</span>
          <div><h2>出金歷史</h2><p>每次出金用了幾抽，最新的在最上面</p></div>
        </div>
        {pool && accounts.length > 1 && (
          <select
            className="history-account"
            aria-label="出金歷史的帳號"
            value={getAccountKey(pool)}
            onChange={(event) => changeAccount(event.target.value)}
          >
            {accounts.map((account) => {
              const { game, uid } = poolsOf(account)[0];
              return (
                <option key={account} value={account}>
                  {GAME_META[game].name} · UID {showUid(uid)}
                </option>
              );
            })}
          </select>
        )}
      </div>
      {!pool && <div className="table-empty">同步或匯入後，這裡會顯示每次出金用了幾抽</div>}
      {pool && (
        <>
          <div className="game-tabs history-tabs" role="group" aria-label="切換卡池">
            {poolsOf(getAccountKey(pool)).map(({ key, label, highCount }) => (
              <button
                key={key}
                className={key === pool.key ? "is-active" : ""}
                aria-pressed={key === pool.key}
                onClick={() => setChosenPool(key)}
              >
                {label} <span>{highCount}</span>
              </button>
            ))}
          </div>
          <ol className="history-list">
            <li className="history-row history-row--current">
              <span className="item-image" aria-hidden="true">?</span>
              <strong>目前已墊</strong>
              <PullBar pulls={pool.current} cap={pool.cap} atLeast={!golds.length} />
            </li>
            {(showAll ? golds : golds.slice(0, HISTORY_PREVIEW_COUNT)).map(({ record, pity, complete }) => (
              <li
                className="history-row"
                key={record.id}
                title={complete
                  ? `${getRecordPoolLabel(record)} · ${record.time}`
                  : "更早的記錄不在檔案裡，實際抽數可能更多"}
              >
                <ItemImage record={record} />
                <strong>{getItemLabel(record).name}</strong>
                <PullBar pulls={pity} cap={pool.cap} atLeast={!complete} />
                <time>{record.time.slice(0, 10)}</time>
              </li>
            ))}
          </ol>
          <div className="table-footer">
            <span>滿格為 {pool.cap} 抽保底{average !== null && ` · 平均 ${average} 抽`}</span>
            {golds.length > HISTORY_PREVIEW_COUNT && (
              <button onClick={() => setShowAll((shown) => !shown)}>
                {showAll ? `只看最近 ${HISTORY_PREVIEW_COUNT} 次` : `顯示全部 ${golds.length} 次`}
              </button>
            )}
          </div>
        </>
      )}
    </section>
  );
}
