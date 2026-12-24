// Keeps local/metadata/item-index.json up to date: the id, name, kind and rarity
// of every item in the three games. The workflow .github/workflows/item-index.yml
// runs this twice a day and publishes the result without a person looking at it.
// New items and corrected names are fine; anything that would change what is
// already stored on a player's computer stops the run. The pictures of the items
// follow the index (see item-images.mjs); a change to either makes a new version.
//
//   node build/update-item-index.mjs            write a new version if there is one
//   node build/update-item-index.mjs --accept   write it even if a check objects
//   node build/update-item-index.mjs --notes    describe the current version
import { createHash } from "node:crypto";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { describeImages, readImages, updateImages, writeImages } from "./item-images.mjs";

const SOURCE_URL = "https://hoyo-gacha-v1.lgou2w.com/GachaMetadata/v2/index.json";
const DICTIONARY_URL = "https://api.uigf.org/dict/genshin/all.json";
const INDEX_PATH = resolve(import.meta.dirname, "../local/metadata/item-index.json");
const NOTES_PATH = resolve(import.meta.dirname, "../work/item-index-notes.md");

const GAMES = [
  { key: "hk4e", business: 0, name: "原神" },
  { key: "hkrpg", business: 1, name: "星穹鐵道" },
  { key: "nap", business: 2, name: "絕區零" },
];
// One game version brings about ten items. Far more than that is a mistake.
const MAX_NEW_ITEMS = 40;
// Names also end up in release notes, so nothing that Markdown would act on.
const SAFE_NAME = /^[^\p{C}<>@\\`|*_]{1,80}$/u;

/** Must match ConvertTo-GenshinNameKey in local/StarDustArchive.ps1. */
function nameKey(name) {
  return name.normalize("NFKC").trim().toLowerCase().replace(/\s+/g, " ");
}

function listItems(categories) {
  return categories.flatMap(({ type, items }) => (
    items.map(([id, rank, name]) => ({ id, rank, name, type }))
  ));
}

function rarity(game, rank) {
  return game === "nap" ? { 4: "S 級", 3: "A 級", 2: "B 級" }[rank] ?? `${rank} 級` : `${rank}★`;
}

export function compareVersions(left, right) {
  const [a, b] = [left, right].map((version) => version.split(".").map(Number));
  for (let index = 0; index < Math.max(a.length, b.length); index += 1) {
    const difference = (a[index] ?? 0) - (b[index] ?? 0);
    if (difference) return difference;
  }
  return 0;
}

/** Today's date in UTC+8. A second version on one day gets a fourth number. */
export function nextVersion(current, now = new Date()) {
  const today = new Date(now.getTime() + 8 * 60 * 60 * 1000)
    .toISOString().slice(0, 10).replaceAll("-", ".");
  const [year, month, day, revision = 1] = current.split(".");
  const date = [year, month, day].join(".");
  return compareVersions(today, date) > 0 ? today : `${date}.${Number(revision) + 1}`;
}

export function buildIndex(metadata, { version, sha1 }) {
  const games = {};
  const namesById = new Map();
  const idsByName = new Map();
  for (const { key, business, name: game } of GAMES) {
    const categories = metadata.find((entry) => entry.Business === business)?.Categories ?? [];
    if (!categories.length) throw new Error(`來源沒有${game}的資料`);
    games[key] = categories.map(({ Entries, I18n }) => {
      const localized = Object.values(I18n);
      if (!I18n["zh-tw"] || localized.some((language) => language.Entries.length !== Entries.length)) {
        throw new Error(`${game}的名稱與編號數量不一致`);
      }
      if (key === "hk4e") {
        // Genshin's API sends no ids, only names in the language of the request.
        Entries.forEach(([id], index) => {
          for (const language of localized) {
            const name = language.Entries[index].normalize("NFKC").trim();
            if (!name) continue;
            namesById.set(String(id), (namesById.get(String(id)) ?? new Set()).add(name));
            idsByName.set(nameKey(name), (idsByName.get(nameKey(name)) ?? new Set()).add(String(id)));
          }
        });
      }
      return {
        type: I18n["zh-tw"].Category,
        items: Entries.map(([id, rank], index) => [String(id), rank, I18n["zh-tw"].Entries[index]]),
      };
    });
  }

  return {
    schemaVersion: 1,
    version,
    source: {
      project: "lgou2w/HoYo.Gacha",
      url: SOURCE_URL,
      sha1,
      license: "HoYo.Gacha project: MIT OR Apache-2.0; game names remain property of their rights holders",
    },
    games,
    // Both travelers have the same name, so that name leads to neither of them.
    genshinNames: [...namesById]
      .map(([id, names]) => [id, [...names].filter((name) => idsByName.get(nameKey(name)).size === 1).sort()])
      .filter(([, names]) => names.length > 0)
      .sort(([left], [right]) => left - right),
  };
}

/** One item per line, so that a commit shows exactly which items are new. */
export function formatIndex({ games, genshinNames, ...head }) {
  const lines = (rows, indent) => rows.map((row) => `${indent}${JSON.stringify(row)}`).join(",\n");
  const categories = ({ type, items }) => `      { "type": ${JSON.stringify(type)}, "items": [\n${lines(items, "        ")}\n      ] }`;
  return `{
${Object.entries(head).map(([key, value]) => `  ${JSON.stringify(key)}: ${JSON.stringify(value)},`).join("\n")}
  "games": {
${Object.entries(games).map(([key, list]) => `    ${JSON.stringify(key)}: [\n${list.map(categories).join(",\n")}\n    ]`).join(",\n")}
  },
  "genshinNames": [
${lines(genshinNames, "    ")}
  ]
}
`;
}

export function compareIndexes(before, after) {
  const changes = { added: [], renamed: [], removed: [], altered: [] };
  for (const { key: game } of GAMES) {
    const known = new Map(listItems(before.games[game]).map((item) => [item.id, item]));
    for (const item of listItems(after.games[game])) {
      const old = known.get(item.id);
      known.delete(item.id);
      if (!old) changes.added.push({ game, ...item });
      else if (old.rank !== item.rank || old.type !== item.type) changes.altered.push({ game, old, ...item });
      else if (old.name !== item.name) changes.renamed.push({ game, old, ...item });
    }
    for (const item of known.values()) changes.removed.push({ game, ...item });
  }
  return changes;
}

/** `dictionary` is a second, independent source of Genshin names, if it answered. */
export function findProblems(before, after, dictionary = null) {
  const problems = [];
  const { added, removed, altered } = compareIndexes(before, after);
  for (const { key, name: game } of GAMES) {
    const items = listItems(after.games[key]);
    if (new Set(items.map(({ id }) => id)).size !== items.length) problems.push(`${game}有重複的編號`);
    for (const { id, rank, name } of items) {
      if (!/^\d{4,8}$/.test(id) || ![1, 2, 3, 4, 5].includes(rank) || !SAFE_NAME.test(name)) {
        problems.push(`${game} ${id} 的內容不合格式`);
      }
    }
    const count = added.filter((item) => item.game === key).length;
    if (count > MAX_NEW_ITEMS) problems.push(`${game}一次多了 ${count} 個項目`);
    for (const { id, name } of removed.filter((item) => item.game === key)) {
      problems.push(`${game} ${id}「${name}」不見了`);
    }
    for (const { id, rank, type, old } of altered.filter((item) => item.game === key)) {
      problems.push(`${game} ${id}「${old.name}」由 ${rarity(key, old.rank)}${old.type}變成 ${rarity(key, rank)}${type}`);
    }
  }

  // A wrong id for a Genshin name would be written into the players' records.
  const known = new Map(before.genshinNames.flatMap(([id, names]) => names.map((name) => [nameKey(name), id])));
  const others = new Map();
  for (const language of ["chs", "cht", "en", "jp"]) {
    for (const [name, id] of Object.entries(dictionary?.[language] ?? {})) {
      others.set(nameKey(name), (others.get(nameKey(name)) ?? new Set()).add(String(id)));
    }
  }
  const namesNow = new Map(after.genshinNames);
  for (const [id, names] of before.genshinNames) {
    // A corrected name replaces another one. A name that two items share by now
    // is left out, and would no longer lead to any id.
    const now = namesNow.get(id) ?? [];
    if (now.length < names.length) {
      problems.push(`原神 ${id} 的名稱「${names.filter((name) => !now.includes(name)).join("、")}」不再對應到編號`);
    }
  }
  for (const [id, names] of after.genshinNames) {
    for (const name of names) {
      const old = known.get(nameKey(name));
      if (old && old !== id) problems.push(`原神「${name}」的編號由 ${old} 變成 ${id}`);
      const other = others.get(nameKey(name));
      if (other && !other.has(id)) problems.push(`原神「${name}」的編號是 ${id}，但 UIGF 記載為 ${[...other].join("、")}`);
    }
  }
  return problems;
}

export function describeIndex(index, changes = null, images = "") {
  const lines = [];
  for (const { key, name: game } of GAMES) {
    const added = changes?.added.filter((item) => item.game === key) ?? [];
    const renamed = changes?.renamed.filter((item) => item.game === key) ?? [];
    if (!added.length && !renamed.length) continue;
    lines.push(`**${game}**`, "");
    for (const { name, type, rank } of added) lines.push(`- 新增${type}「${name}」（${rarity(key, rank)}）`);
    for (const { name, old } of renamed) lines.push(`- 「${old.name}」改為「${name}」`);
    lines.push("");
  }
  const totals = GAMES.map(({ key, name }) => `${name} ${listItems(index.games[key]).length}`).join("、");
  lines.push(
    `${images}共收錄${totals} 個項目。`,
    "",
    "這是星塵檔案的道具索引與頭像，不是程式。v1.3.0 以上的星塵檔案會自動發現它，按「更新索引」就會套用，不必重新下載程式；頭像從 v1.5.0 開始支援。",
    "",
    `資料來自 HoYo.Gacha（SHA-1 \`${index.source.sha1}\`）。每張頭像的來源記在 \`local/metadata/item-images.json\`，圖片的權利屬於 HoYoverse。`,
  );
  return `${lines.join("\n")}\n`;
}

async function download(url) {
  for (let attempt = 1; ; attempt += 1) {
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(30_000) });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      return Buffer.from(await response.arrayBuffer());
    } catch (error) {
      if (attempt === 3) throw new Error(`無法下載 ${url}：${error.message}`);
      await new Promise((done) => setTimeout(done, attempt * 2000));
    }
  }
}

/** The index as it should be now, and what changed. Nothing if a person has to decide. */
async function findUpdate(before) {
  const { Latest: sha1 } = JSON.parse(await download(SOURCE_URL));
  if (!/^[0-9a-f]{40}$/.test(sha1)) throw new Error("來源的版本清單格式不正確");
  if (sha1 === before.source.sha1) return { index: before };
  const bytes = await download(new URL(`${sha1}.json`, SOURCE_URL));
  if (createHash("sha1").update(bytes).digest("hex") !== sha1) throw new Error("下載的資料與核對碼不符");

  const after = buildIndex(JSON.parse(bytes), { version: before.version, sha1 });
  const content = ({ games, genshinNames }) => JSON.stringify([games, genshinNames]);
  if (content(before) === content(after)) {
    console.log("來源有新版本，但三款遊戲的道具沒有變動");
    return { index: before };
  }

  const dictionary = await download(DICTIONARY_URL).then(JSON.parse).catch((error) => {
    console.log(`略過與 UIGF 的核對：${error.message}`);
    return null;
  });
  const problems = findProblems(before, after, dictionary);
  if (problems.length) {
    console.error(`有 ${problems.length} 處變動需要人工確認：\n- ${problems.join("\n- ")}`);
    if (!process.argv.includes("--accept")) {
      console.error("確認沒有問題後，加上 --accept 再執行一次；在 GitHub 上則是手動執行「更新道具索引與頭像」並勾選確認。");
      process.exitCode = 1;
      return null;
    }
  }
  return { index: after, changes: compareIndexes(before, after) };
}

async function main() {
  const before = JSON.parse(await readFile(INDEX_PATH, "utf8"));
  if (process.argv.includes("--notes")) {
    process.stdout.write(describeIndex(before));
    return;
  }

  const update = await findUpdate(before);
  if (!update) return;
  const images = await readImages();
  const imageChanges = await updateImages(update.index, images);
  const imagesChanged = Object.values(imageChanges).some((list) => list.length > 0);
  if (!update.changes && !imagesChanged) {
    console.log(`道具索引 ${before.version} 已是最新`);
    return;
  }

  // Both files carry one version, so a program that has the index has its pictures.
  const index = { ...update.index, version: nextVersion(before.version) };
  await mkdir(dirname(NOTES_PATH), { recursive: true });
  await writeFile(INDEX_PATH, formatIndex(index));
  if (imagesChanged) await writeImages(index, images);
  await writeFile(NOTES_PATH, describeIndex(index, update.changes, describeImages(imageChanges)));
  console.log(`道具索引 ${before.version} → ${index.version}`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) await main();
