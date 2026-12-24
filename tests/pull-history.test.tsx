import assert from "node:assert/strict";
import test from "node:test";
import { renderToStaticMarkup } from "react-dom/server";
import PullHistory from "../app/components/PullHistory";
import { setItemIndex } from "../app/lib/items";
import { getPityEvents, getPoolSummaries } from "../app/lib/stats";
import type { PullRecord } from "../app/lib/types";

const GENSHIN = { game: "hk4e", uid: "900000001" } as const;
const STAR_RAIL = { game: "hkrpg", uid: "800000001" } as const;

let pullCount = 0;

/** A gold item after each number of pulls, then some pulls without one. */
function pulls(
  account: Pick<PullRecord, "game" | "uid">,
  gachaType: string,
  date: string,
  golds: number[],
  since: number,
): PullRecord[] {
  const pull = (name: string, rank: number): PullRecord => ({
    ...account,
    gachaType,
    id: `1736${String(pullCount += 1).padStart(15, "0")}`,
    itemId: "",
    itemType: "",
    name,
    rank,
    count: "1",
    time: `${date} 12:00:00`,
  });
  return [
    ...golds.flatMap((count, index) => [
      ...Array.from({ length: count - 1 }, () => pull("一般", 3)),
      pull(`金 ${index + 1}`, 5),
    ]),
    ...Array.from({ length: since }, () => pull("一般", 3)),
  ];
}

function render(records: PullRecord[]) {
  const html = renderToStaticMarkup(
    <PullHistory
      pools={getPoolSummaries(records)}
      events={getPityEvents(records)}
      showUid={(uid) => `遮蔽${uid.slice(-1)}`}
    />,
  );
  const bars = [...html.matchAll(/<strong>([^<]*)<\/strong>.*?--share:([\d.]+)"><span>([^<]*)<\/span>/g)]
    .map(([, name, share, label]) => `${name}｜${Math.round(Number(share) * 90)}/90｜${label}`);
  return { html, bars, text: html.replace(/<[^>]+>/g, "|") };
}

test("draws every gold pull of the pool in use, newest first", () => {
  const { bars, text } = render([
    ...pulls(GENSHIN, "301", "2025-01-01", [80, 80, 80], 0),
    ...pulls(STAR_RAIL, "11", "2026-01-01", [70, 1, 90], 12),
    ...pulls(STAR_RAIL, "12", "2026-01-02", [30], 3),
  ]);

  // The account that pulled last, and the pool it uses most.
  assert.match(text, /角色活動躍遷 \|3\|/);
  assert.match(text, /光錐活動躍遷 \|1\|/);
  assert.doesNotMatch(text, /角色活動祈願/);
  // Nobody knows how many pulls came before the first one in the archive.
  assert.deepEqual(bars, ["目前已墊｜12/90｜12 抽", "金 3｜90/90｜90 抽", "金 2｜1/90｜1 抽", "金 1｜70/90｜至少 70 抽"]);
  assert.match(text, /滿格為 90 抽保底 · 平均 46 抽/);
});

test("names the accounts to choose from the way the page shows UIDs", () => {
  const { text } = render([
    ...pulls(GENSHIN, "301", "2025-01-01", [80], 0),
    ...pulls(STAR_RAIL, "11", "2026-01-01", [70], 0),
  ]);
  assert.match(text, /原神 · UID 遮蔽1\|/);
  assert.match(text, /星穹鐵道 · UID 遮蔽1\|/);
  assert.doesNotMatch(text, /[89]00000001/);
  assert.doesNotMatch(render(pulls(GENSHIN, "301", "2025-01-01", [80], 0)).html, /<select/);
});

test("shows a pool without a gold pull, and never draws past the guarantee", () => {
  assert.deepEqual(render(pulls(GENSHIN, "301", "2025-01-01", [], 20)).bars, ["目前已墊｜20/90｜至少 20 抽"]);
  // An item of unknown rarity can hide a gold pull.
  assert.deepEqual(render(pulls(GENSHIN, "301", "2025-01-01", [9, 95], 0)).bars.slice(0, 2), ["目前已墊｜0/90｜0 抽", "金 2｜90/90｜95 抽"]);
});

test("keeps a long history short until asked", () => {
  const twenty = render(pulls(GENSHIN, "301", "2025-01-01", Array(20).fill(2), 0));
  assert.equal(twenty.bars.length, 21);
  assert.doesNotMatch(twenty.text, /顯示全部/);
  const more = render(pulls(GENSHIN, "301", "2025-01-01", Array(21).fill(2), 0));
  assert.equal(more.bars.length, 21);
  assert.match(more.bars[1], /^金 21｜/);
  assert.match(more.text, /顯示全部 21 次/);
});

test("shows the picture of every item that the index knows", () => {
  setItemIndex({ version: "2026.12.24", games: { hk4e: [{ type: "角色", items: [["10000089", 5, "芙寧娜"]] }], hkrpg: [], nap: [] } });
  const records = pulls(GENSHIN, "301", "2025-01-01", [2, 3], 0);
  const [, newest] = records.filter(({ rank }) => rank === 5);
  newest.itemId = "10000089";
  const { html } = render(records);
  assert.deepEqual(html.match(/<img src="[^"]*"/g), ['<img src="/item-images/hk4e/10000089?v=2026.12.24"']);
  assert.match(html, /item-image--high" aria-hidden="true"><img [^>]*><\/span><strong>芙寧娜/);
  assert.match(html, /item-image--high" aria-hidden="true">✦<\/span><strong>金 1/);
  assert.match(html, /aria-hidden="true">\?<\/span><strong>目前已墊/);
});

test("says what will appear while there are no records", () => {
  assert.match(render([]).text, /同步或匯入後，這裡會顯示每次出金用了幾抽/);
});
