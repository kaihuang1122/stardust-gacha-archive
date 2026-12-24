// Builds both offline indexes from one pinned copy of HoYo.Gacha's metadata:
//   genshin-item-map.json  name (any language) -> id, because Genshin's API sends no id
//   item-details.json      id -> category, rarity, name, because UIGF files may hold only ids
import { readFile, mkdir, writeFile } from "node:fs/promises";
import { createHash } from "node:crypto";
import { dirname, resolve } from "node:path";

const projectRoot = resolve(import.meta.dirname, "..");
const inputPath = resolve(
  process.argv[2] ?? resolve(projectRoot, "work/HoYo-GachaMetadata-latest.json"),
);
const outputPath = resolve(
  process.argv[3] ?? resolve(projectRoot, "local/metadata/genshin-item-map.json"),
);
const expectedDataSha1 = (
  process.argv[4] ?? "f19a58317b02c78ebc719d80293298ee20632fa2"
).toLowerCase();

const inputBytes = await readFile(inputPath);
const dataSha1 = createHash("sha1").update(inputBytes).digest("hex");
if (!/^[0-9a-f]{40}$/.test(expectedDataSha1) || dataSha1 !== expectedDataSha1) {
  throw new Error(
    `Metadata SHA-1 mismatch: expected ${expectedDataSha1}, received ${dataSha1}.`,
  );
}
const metadata = JSON.parse(inputBytes.toString("utf8"));
const generatedAt = new Date(Date.now() + 8 * 60 * 60 * 1000)
  .toISOString()
  .slice(0, 10);
const genshin = metadata.find((entry) => entry.Business === 0);
if (!genshin || !Array.isArray(genshin.Categories)) {
  throw new Error("The input does not contain HoYo.Gacha Genshin metadata.");
}

const namesById = new Map();
for (const category of genshin.Categories) {
  for (const localized of Object.values(category.I18n ?? {})) {
    category.Entries.forEach(([id], index) => {
      const name = String(localized.Entries?.[index] ?? "").normalize("NFKC").trim();
      if (!name) return;
      const key = String(id);
      const names = namesById.get(key) ?? new Set();
      names.add(name);
      namesById.set(key, names);
    });
  }
}

// Keep any emergency additions explicit and reviewable instead of silently
// downloading mutable metadata at runtime.
const reviewedSupplements = [];
for (const supplement of reviewedSupplements) {
  const names = namesById.get(supplement.id) ?? new Set();
  supplement.names.forEach((name) => names.add(name.normalize("NFKC").trim()));
  namesById.set(supplement.id, names);
}

const idsByName = new Map();
for (const [id, names] of namesById) {
  for (const name of names) {
    const key = name.toLocaleLowerCase("en-US");
    const ids = idsByName.get(key) ?? new Set();
    ids.add(id);
    idsByName.set(key, ids);
  }
}
const ambiguousNames = new Set(
  [...idsByName].filter(([, ids]) => ids.size > 1).map(([name]) => name),
);

const items = [...namesById]
  .map(([id, names]) => [
    id,
    [...names]
      .filter((name) => !ambiguousNames.has(name.toLocaleLowerCase("en-US")))
      .sort((left, right) => left.localeCompare(right, "en")),
  ])
  .filter(([, names]) => names.length > 0)
  .sort(([left], [right]) => Number(left) - Number(right));

const source = {
  project: "lgou2w/HoYo.Gacha",
  asset: "tauri/src/assets/GachaMetadata.json",
  updater: "https://hoyo-gacha-v1.lgou2w.com/GachaMetadata/v2/index.json",
  dataSha1,
  license: "HoYo.Gacha project: MIT OR Apache-2.0; game names remain property of their rights holders",
};
const output = {
  schemaVersion: 1,
  generatedAt,
  source,
  supplements: reviewedSupplements.map(({ id, source }) => ({ id, source })),
  ambiguousNames: [...ambiguousNames].sort((left, right) => left.localeCompare(right, "en")),
  items,
};

await mkdir(dirname(outputPath), { recursive: true });
await writeFile(outputPath, `${JSON.stringify(output)}\n`, "utf8");
console.log(`Wrote ${items.length} Genshin items to ${outputPath}`);

const games = {};
for (const [business, game] of [[0, "hk4e"], [1, "hkrpg"], [2, "nap"]]) {
  games[game] = metadata.find((entry) => entry.Business === business).Categories.map((category) => {
    const localized = category.I18n["zh-tw"];
    return {
      type: localized.Category,
      items: category.Entries.map(([id, rank], index) => [String(id), rank, localized.Entries[index]]),
    };
  });
}
const detailsPath = resolve(dirname(outputPath), "item-details.json");
await writeFile(detailsPath, `${JSON.stringify({ schemaVersion: 1, generatedAt, source, games })}\n`, "utf8");
console.log(`Wrote ${Object.values(games).flat().flatMap(({ items }) => items).length} item details to ${detailsPath}`);
