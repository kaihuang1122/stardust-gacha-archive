// Which source a picture comes from, and when another one may replace it.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import {
  describeImages,
  findByName,
  formatList,
  imageType,
  packImages,
  readImages,
  SOURCES,
  unpackImages,
  updateImages,
} from "../build/item-images.mjs";

const FURINA = { games: { hk4e: [{ type: "角色", items: [["10000089", 5, "芙寧娜"]] }] } };

/** Something that starts like a picture and says where it came from. */
const picture = (code) => Buffer.from(code === "A" ? `\0\0\0\x1cftypavif from ${code}` : `\x89PNG\r\n\x1a\n from ${code}`, "latin1");
const pictureOf = (image) => image && `${image.source} ${image.type} ${image.bytes.toString("latin1").slice(-1)}`;

/** Stands in for all five sources; only those in `having` have the picture of Furina. */
function internet(having, answers = {}) {
  const asked = [];
  const lists = {
    "gi.yatta.moe/api": { data: { items: having.includes("B") ? { 10000089: { icon: "UI_AvatarIcon_Furina" } } : {} } },
    "sg-public-api.hoyolab.com": { data: { all_avatar: having.includes("C") ? [{ id: 10000089, icon: "https://tools.example/f.png" }] : [], all_weapon: [] } },
    "sg-wiki-api-static.hoyolab.com": { data: { total: "1", list: [{ name: having.includes("D") ? "芙寧娜" : "別人", icon_url: "https://wiki.example/f.png" }] } },
    "raw.githubusercontent.com": having.includes("E") ? { 10000089: { SideIconName: "/ui/UI_AvatarIcon_Side_Furina.png" } } : {},
  };
  const pictures = { A: "hoyo-gacha-v1.lgou2w.com", B: "gi.yatta.moe/assets", C: "tools.example", D: "wiki.example", E: "enka.network" };
  const request = async (address) => {
    const list = Object.keys(lists).find((part) => address.includes(part));
    if (list) return Buffer.from(JSON.stringify(lists[list]));
    const [code] = Object.entries(pictures).find(([, part]) => address.includes(part));
    asked.push(code);
    if (code in answers) return answers[code]();
    return having.includes(code) ? picture(code) : null;
  };
  return { request, asked, log: () => {} };
}

test("takes the first source that has a picture, in the order A to E", async () => {
  assert.deepEqual(SOURCES.map(({ code }) => code), ["A", "B", "C", "D", "E"]);
  for (const [having, expected] of [["ABCDE", "A"], ["BCDE", "B"], ["CDE", "C"], ["DE", "D"], ["E", "E"]]) {
    const images = new Map();
    const net = internet([...having]);
    const changes = await updateImages(FURINA, images, net);
    assert.equal(images.get("hk4e/10000089").source, expected);
    assert.equal(images.get("hk4e/10000089").bytes.toString("latin1").at(-1), expected);
    assert.equal(net.asked.at(-1), expected, "nothing is downloaded after the first hit");
    assert.deepEqual(changes.added.map(({ to }) => to), [expected]);
  }
  const images = new Map();
  await updateImages(FURINA, images, internet([]));
  assert.equal(images.size, 0);
});

test("only a source that comes earlier replaces a picture", async () => {
  const images = new Map();
  await updateImages(FURINA, images, internet(["C"]));

  const worse = internet(["D", "E"]);
  assert.deepEqual(await updateImages(FURINA, images, worse), { added: [], replaced: [], removed: [] });
  assert.equal(pictureOf(images.get("hk4e/10000089")), "C png C", "C stays although only D and E have one now");
  assert.ok(!worse.asked.includes("D") && !worse.asked.includes("E"), "worse sources are not even asked");

  const better = await updateImages(FURINA, images, internet(["B", "C"]));
  assert.deepEqual(better.replaced.map(({ from, to }) => `${from}>${to}`), ["C>B"]);
  assert.match(describeImages(better), /- 「芙寧娜」由 HoYoLAB 養成工具 換成 Project Yatta/);
  await updateImages(FURINA, images, internet(["A", "B"]));
  assert.equal(pictureOf(images.get("hk4e/10000089")), "A avif A");

  const settled = internet(["A", "B", "C", "D", "E"]);
  await updateImages(FURINA, images, settled);
  assert.deepEqual(settled.asked, [], "a picture from A is final");
  assert.equal(describeImages({ added: [], replaced: [], removed: [] }), "");
});

test("keeps only pictures that are in use", async () => {
  const images = new Map();
  await updateImages(FURINA, images, internet(["B"]));
  await updateImages(FURINA, images, internet(["A", "B"]));
  const pack = packImages(images).toString("latin1");
  assert.ok(pack.includes("hk4e/10000089.avif") && !pack.includes("10000089.png"));

  const changes = await updateImages({ games: { hk4e: [{ type: "角色", items: [] }] } }, images, internet([]));
  assert.deepEqual(changes.removed, [{ key: "hk4e/10000089" }]);
  assert.equal(images.size, 0);
});

test("passes over a source that fails or sends something else", async () => {
  const answers = {
    "an error": () => { throw new Error("HTTP 503"); },
    "a web page": () => Buffer.from("<!doctype html><title>Not found</title>"),
    "nothing": () => Buffer.alloc(0),
    "a poster": () => Buffer.concat([picture("A"), Buffer.alloc(300 * 1024)]),
  };
  for (const [what, answer] of Object.entries(answers)) {
    const images = new Map();
    await updateImages(FURINA, images, internet(["A", "B"], { A: answer }));
    assert.equal(images.get("hk4e/10000089")?.source, "B", what);
  }

  const many = { games: { hk4e: [{ type: "角色", items: Array.from({ length: 60 }, (_, index) => [String(10000100 + index), 5, `角色${index}`]) }] } };
  const net = internet([], { A: answers["an error"] });
  const messages = [];
  await updateImages(many, new Map(), { ...net, log: (message) => messages.push(message) });
  assert.ok(net.asked.filter((code) => code === "A").length < 20, "a source that is down is left alone");
  assert.equal(messages.filter((message) => message.includes("HoYo.Gacha")).length, 1);
});

test("matches the wiki by name only when there is no doubt", () => {
  const entries = ["星見雅", "月城柳", "妮可·德瑪拉", "三月七", "旅行者（風）", "旅行者（岩）"].map((name) => ({ name }));
  assert.equal(findByName("雅", entries).name, "星見雅");
  assert.equal(findByName("妮可", entries).name, "妮可·德瑪拉");
  assert.equal(findByName("三月七", entries).name, "三月七");
  for (const name of ["旅行者", "見", "？", "艾蓮"]) assert.equal(findByName(name, entries), null, name);
});

test("does not give two items of the same name one picture", async () => {
  const twins = { games: { hk4e: [{ type: "角色", items: [["10000005", 5, "芙寧娜"], ["10000007", 5, "芙寧娜"]] }] } };
  const images = new Map();
  await updateImages(twins, images, internet(["D"]));
  assert.equal(images.size, 0);
});

test("the pack is an ordinary ZIP file that only changes with its pictures", () => {
  const images = new Map([
    ["nap/53019", { source: "D", type: "webp", bytes: Buffer.from("RIFF\0\0\0\0WEBP") }],
    ["hk4e/10000089", { source: "A", type: "avif", bytes: picture("A") }],
  ]);
  const pack = packImages(images);
  assert.deepEqual(packImages(new Map([...images].reverse())), pack);
  const list = { images: { hk4e: [["10000089", "A"]], nap: [["53019", "D"]] } };
  assert.deepEqual([...unpackImages(pack, list)].sort(), [...images].sort());
  assert.throws(() => unpackImages(pack, { images: { hk4e: [["10000089", "A"]] } }), /不符/);
  assert.throws(() => unpackImages(pack, { images: { ...list.images, hkrpg: [["1001", "A"]] } }), /不一致/);
  const damaged = Buffer.from(pack);
  damaged[60] ^= 1;
  assert.throws(() => unpackImages(damaged, list), /不符/);
});

test("the committed pictures belong to the committed index", async () => {
  const read = (name) => readFile(new URL(`../local/metadata/${name}`, import.meta.url));
  const index = JSON.parse(await read("item-index.json"));
  const images = await readImages();
  assert.equal(formatList(index, images), String(await read("item-images.json")), "one line per item, in the order of the index");
  assert.deepEqual(packImages(images), await read("item-images.zip"));

  const known = new Set(Object.entries(index.games).flatMap(([game, categories]) => (
    categories.flatMap(({ items }) => items.map(([id]) => `${game}/${id}`))
  )));
  for (const [key, { source, type, bytes }] of images) {
    assert.ok(known.has(key), key);
    assert.ok(SOURCES.some(({ code }) => code === source), `${key} from ${source}`);
    assert.equal(imageType(bytes), type, key);
  }
  assert.ok(images.size >= known.size * 0.99, `${images.size} pictures for ${known.size} items`);
});
