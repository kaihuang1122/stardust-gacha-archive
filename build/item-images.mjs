// Keeps one picture for every item of the index: the pictures themselves are in
// local/metadata/item-images.zip, and local/metadata/item-images.json says which
// source each of them came from. The sources are asked in the order below, and
// the first one that has a picture wins. Later runs ask only the sources that
// come before the one in use, so a better picture replaces a worse one, never the
// other way round. Pictures that are not in use are not kept.
import { readFile, writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { crc32 } from "node:zlib";

const PACK_PATH = resolve(import.meta.dirname, "../local/metadata/item-images.zip");
const LIST_PATH = resolve(import.meta.dirname, "../local/metadata/item-images.json");
// The page shows them at 40 pixels at most. Anything this big is not an icon.
const MAX_BYTES = 200 * 1024;
const KINDS = { 角色: "Character", 代理人: "Character", 武器: "Weapon", 光錐: "Weapon", 音擎: "Weapon", 邦布: "Bangboo" };
// The official image server scales on request. The face is at the top.
const SCALED = "?x-oss-process=image/resize,w_128/crop,x_0,y_0,w_128,h_128/format,webp";

const WIKI = {
  hk4e: { app: "genshin", menus: { Character: "2", Weapon: "4" } },
  hkrpg: { app: "hsr", menus: { Character: "104", Weapon: "107" } },
  nap: { app: "zzz", menus: { Character: "8", Weapon: "11", Bangboo: "15" } },
};

async function readWiki({ app, menus }, kind, json) {
  const page = (number) => json(`https://sg-wiki-api-static.hoyolab.com/hoyowiki/${app}/wapi/get_entry_page_list`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Referer: "https://wiki.hoyolab.com/",
      "x-rpc-language": "zh-tw",
      "x-rpc-wiki_app": app,
    },
    body: JSON.stringify({ filters: [], menu_id: menus[kind], page_num: number, page_size: 50, use_es: true }),
  });
  const entries = [];
  for (let number = 1; ; number += 1) {
    const { data } = await page(number);
    entries.push(...data.list);
    if (!data.list.length || entries.length >= Number(data.total)) return entries;
  }
}

const plainName = (name) => name.normalize("NFKC").toLowerCase().replace(/[^\p{L}\p{N}]/gu, "");

/** The wiki has no ids, and it lists the agents of Zenless Zone Zero by their full names. */
export function findByName(name, entries) {
  const wanted = plainName(name);
  if (!wanted) return null;
  const names = entries.map((entry) => [plainName(entry.name), entry]);
  const same = names.filter(([other]) => other === wanted);
  const found = same.length ? same : names.filter(([other]) => other.startsWith(wanted) || other.endsWith(wanted));
  return found.length === 1 ? found[0][1] : null;
}

/** Each source answers with the address of a picture, or with nothing. */
export const SOURCES = [
  {
    code: "A",
    name: "HoYo.Gacha",
    home: "https://github.com/lgou2w/HoYo.Gacha",
    locate({ game, kind, id }) {
      const folder = { hk4e: "GenshinImpact", hkrpg: "HonkaiStarRail", nap: "ZenlessZoneZero" }[game];
      return `https://hoyo-gacha-v1.lgou2w.com/${folder}/${kind}/${id}.avif`;
    },
  },
  {
    code: "B",
    name: "Project Yatta",
    home: "https://gi.yatta.moe",
    async locate({ game, kind, id }, json) {
      if (game === "hkrpg") {
        return `https://sr.yatta.moe/hsr/assets/UI/${kind === "Weapon" ? "equipment" : "avatar"}/${id}.png`;
      }
      if (game !== "hk4e") return null;
      const { data } = await json(`https://gi.yatta.moe/api/v2/cht/${kind === "Weapon" ? "weapon" : "avatar"}`);
      return data.items[id] && `https://gi.yatta.moe/assets/UI/${data.items[id].icon}.png`;
    },
  },
  {
    code: "C",
    name: "HoYoLAB 養成工具",
    home: "https://act.hoyolab.com",
    async locate({ game, id }, json) {
      if (game === "nap") return null;
      const tool = game === "hk4e" ? "simulatoros/config?" : "rpgsimulator/config?game=hkrpg&";
      const { data } = await json(`https://sg-public-api.hoyolab.com/event/${tool}lang=zh-tw`);
      const address = game === "hk4e"
        ? [...data.all_avatar, ...data.all_weapon].find((entry) => String(entry.id) === id)?.icon
        : [...data.avatar, ...data.equipment].find((entry) => String(entry.item_id) === id)?.icon_url;
      return address && address + SCALED;
    },
  },
  {
    code: "D",
    name: "HoYoWiki",
    home: "https://wiki.hoyolab.com",
    async locate({ game, kind, name, nameIsShared }, json) {
      if (nameIsShared) return null;
      const address = findByName(name, await readWiki(WIKI[game], kind, json))?.icon_url;
      return address && address + SCALED;
    },
  },
  {
    code: "E",
    name: "Enka.Network",
    home: "https://github.com/EnkaNetwork/API-docs",
    async locate({ game, kind, id }, json) {
      if (kind === "Bangboo") return null;
      const store = `https://raw.githubusercontent.com/EnkaNetwork/API-docs/master/store/${{ hk4e: "gi", hkrpg: "hsr", nap: "zzz" }[game]}`;
      const entry = (await json(`${store}/${kind === "Weapon" ? "weapons" : "avatars"}.json`))[id];
      const path = entry?.Icon ?? entry?.CircleIcon ?? entry?.AvatarSideIconPath ?? entry?.ImagePath
        ?? entry?.SideIconName?.replace("_Side_", "_");
      return path && `https://enka.network${path}`;
    },
  },
];

const sourceName = (code) => SOURCES.find((source) => source.code === code)?.name ?? code;

export function imageType(bytes) {
  if (bytes.toString("latin1", 4, 12) === "ftypavif") return "avif";
  if (bytes.toString("latin1", 0, 8) === "\x89PNG\r\n\x1a\n") return "png";
  if (bytes.toString("latin1", 0, 4) === "RIFF" && bytes.toString("latin1", 8, 12) === "WEBP") return "webp";
  return null;
}

/** Nothing for "no such file"; an error when the source does not answer properly. */
async function load(address, options = {}) {
  for (let attempt = 1; ; attempt += 1) {
    try {
      const response = await fetch(address, {
        ...options,
        headers: { "User-Agent": "Mozilla/5.0", ...options.headers },
        signal: AbortSignal.timeout(20_000),
      });
      if (response.ok) return Buffer.from(await response.arrayBuffer());
      if (response.status < 500 && response.status !== 429) return null;
      throw new Error(`HTTP ${response.status}`);
    } catch (error) {
      if (attempt === 3) throw error;
      await new Promise((done) => setTimeout(done, attempt * 1000));
    }
  }
}

function listItems({ games }) {
  return Object.entries(games).flatMap(([game, categories]) => categories.flatMap(({ type, items }) => {
    const names = Map.groupBy(items, ([, , name]) => name);
    return items.map(([id, , name]) => ({
      key: `${game}/${id}`, game, id, name, kind: KINDS[type], nameIsShared: names.get(name).length > 1,
    }));
  }));
}

/** Changes `images`, a map from "hk4e/10000089" to { source, type, bytes }, and tells what it did. */
export async function updateImages(index, images, { request = load, log = console.log } = {}) {
  const items = listItems(index);
  const changes = { added: [], replaced: [], removed: [] };
  const known = new Set(items.map(({ key }) => key));
  for (const key of [...images.keys()].filter((other) => !known.has(other))) {
    images.delete(key);
    changes.removed.push({ key });
  }

  // Every list is read once, whoever asks for it first. A source that fails is
  // left alone for the rest of this run; the next one starts afresh.
  const lists = new Map();
  const json = (address, options) => {
    const key = `${address} ${options?.body ?? ""}`;
    if (!lists.has(key)) {
      lists.set(key, request(address, options).then((bytes) => {
        if (!bytes) throw new Error(`找不到 ${address}`);
        return JSON.parse(bytes);
      }));
    }
    return lists.get(key);
  };
  const failed = new Set();
  const find = async (source, item) => {
    if (failed.has(source.code)) return null;
    try {
      const address = await source.locate(item, json);
      const bytes = address ? await request(address) : null;
      const type = bytes && bytes.length <= MAX_BYTES ? imageType(bytes) : null;
      return type && { source: source.code, type, bytes };
    } catch (error) {
      if (!failed.has(source.code)) log(`頭像來源 ${source.code}（${source.name}）這次無法使用：${error.message}`);
      failed.add(source.code);
      return null;
    }
  };

  const queue = items.filter(({ kind }) => kind);
  await Promise.all(Array.from({ length: 8 }, async () => {
    for (let item = queue.shift(); item; item = queue.shift()) {
      const current = images.get(item.key);
      const place = SOURCES.findIndex(({ code }) => code === current?.source);
      for (const source of SOURCES.slice(0, place < 0 ? SOURCES.length : place)) {
        const image = await find(source, item);
        if (!image) continue;
        images.set(item.key, image);
        changes[current ? "replaced" : "added"].push({ ...item, from: current?.source, to: source.code });
        break;
      }
    }
  }));
  const order = new Map(items.map(({ key }, position) => [key, position]));
  for (const list of [changes.added, changes.replaced]) list.sort((a, b) => order.get(a.key) - order.get(b.key));
  return changes;
}

export function describeImages(changes) {
  const { added, replaced } = changes;
  if (!added.length && !replaced.length) return "";
  const lines = ["**頭像**", ""];
  if (added.length > 40) lines.push(`- 新增 ${added.length} 張`);
  else for (const { name, to } of added) lines.push(`- 新增「${name}」（${sourceName(to)}）`);
  for (const { name, from, to } of replaced) lines.push(`- 「${name}」由 ${sourceName(from)} 換成 ${sourceName(to)}`);
  return `${lines.join("\n")}\n\n`;
}

/** One item per line, so that a commit shows where every new picture came from. */
export function formatList(index, images) {
  const items = Map.groupBy(listItems(index).filter(({ key }) => images.has(key)), ({ game }) => game);
  const sources = SOURCES.map(({ code, name, home }) => `    "${code}": ${JSON.stringify(`${name} ${home}`)}`);
  const games = [...items].map(([game, list]) => (
    `    "${game}": [\n${list.map(({ key, id }) => `      ["${id}","${images.get(key).source}"]`).join(",\n")}\n    ]`
  ));
  return `{
  "schemaVersion": 1,
  "sources": {
${sources.join(",\n")}
  },
  "images": {
${games.join(",\n")}
  }
}
`;
}

/** An ordinary ZIP file without compression: pictures are compressed already. */
export function packImages(images) {
  const files = [];
  const directory = [];
  let offset = 0;
  for (const [key, { type, bytes }] of [...images].sort(([a], [b]) => (a < b ? -1 : 1))) {
    const name = Buffer.from(`${key}.${type}`);
    // Version 2.0, stored, and always the same date: equal pictures, equal file.
    const header = Buffer.alloc(26);
    header.writeUInt16LE(20, 0);
    header.writeUInt16LE(0x21, 8);
    header.writeUInt32LE(crc32(bytes), 10);
    header.writeUInt32LE(bytes.length, 14);
    header.writeUInt32LE(bytes.length, 18);
    header.writeUInt16LE(name.length, 22);
    const place = Buffer.alloc(14);
    place.writeUInt32LE(offset, 10);
    files.push(Buffer.from("PK\x03\x04"), header, name, bytes);
    directory.push(Buffer.from("PK\x01\x02"), Buffer.from([20, 0]), header, place, name);
    offset += 30 + name.length + bytes.length;
  }
  const central = Buffer.concat(directory);
  const end = Buffer.alloc(22);
  end.write("PK\x05\x06", "latin1");
  end.writeUInt16LE(images.size, 8);
  end.writeUInt16LE(images.size, 10);
  end.writeUInt32LE(central.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...files, central, end]);
}

/** Reads what packImages and formatList wrote. */
export function unpackImages(pack, list) {
  const sources = new Map(Object.entries(list.images).flatMap(([game, rows]) => (
    rows.map(([id, source]) => [`${game}/${id}`, source])
  )));
  const images = new Map();
  const end = pack.lastIndexOf("PK\x05\x06", undefined, "latin1");
  let entry = pack.readUInt32LE(end + 16);
  for (let left = pack.readUInt16LE(end + 10); left > 0; left -= 1) {
    const size = pack.readUInt32LE(entry + 20);
    const nameLength = pack.readUInt16LE(entry + 28);
    const file = pack.readUInt32LE(entry + 42);
    const [key, type] = pack.toString("latin1", entry + 46, entry + 46 + nameLength).split(".");
    const bytes = pack.subarray(file + 30 + nameLength, file + 30 + nameLength + size);
    if (!sources.has(key) || pack.readUInt32LE(entry + 16) !== crc32(bytes)) throw new Error(`圖包裡的 ${key} 與來源表不符`);
    images.set(key, { source: sources.get(key), type, bytes });
    entry += 46 + nameLength;
  }
  if (images.size !== sources.size) throw new Error("圖包與來源表的數量不一致");
  return images;
}

export async function readImages() {
  try {
    const [pack, list] = await Promise.all([readFile(PACK_PATH), readFile(LIST_PATH, "utf8")]);
    return unpackImages(pack, JSON.parse(list));
  } catch (error) {
    if (error.code !== "ENOENT") throw error;
    return new Map();
  }
}

export async function writeImages(index, images) {
  await writeFile(PACK_PATH, packImages(images));
  await writeFile(LIST_PATH, formatList(index, images));
}
