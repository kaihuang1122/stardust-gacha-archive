// The checks that stand between the source of the item index and every player.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import {
  buildIndex,
  compareIndexes,
  compareVersions,
  describeIndex,
  findProblems,
  formatIndex,
  nextVersion,
} from "../build/update-item-index.mjs";

const text = await readFile(new URL("../local/metadata/item-index.json", import.meta.url), "utf8");
const current = JSON.parse(text);

/** A changed copy of the current index. */
function changed(edit) {
  const index = JSON.parse(text);
  edit(index);
  return index;
}

function category(entries, names) {
  return {
    Entries: entries,
    I18n: Object.fromEntries(Object.entries(names).map(([language, [type, ...items]]) => (
      [language, { Category: type, Entries: items }]
    ))),
  };
}

test("versions are dates in UTC+8 that always grow", () => {
  const evening = new Date("2026-12-24T16:30:00Z"); // already the 25th in Taiwan
  assert.equal(nextVersion("2026.12.24", evening), "2026.12.25");
  assert.equal(nextVersion("2026.12.25", evening), "2026.12.25.2");
  assert.equal(nextVersion("2026.12.25.2", evening), "2026.12.25.3");
  assert.equal(nextVersion("2026.12.25", new Date("2027-01-05T00:00:00Z")), "2027.01.05");
  assert.equal(nextVersion("2027.01.05", evening), "2027.01.05.2", "a wrong clock must not go back");
  assert.ok(compareVersions("2026.12.25.2", "2026.12.25") > 0);
  assert.ok(compareVersions("2026.12.9", "2026.12.10") < 0);
  assert.equal(compareVersions("2026.12.09", "2026.12.9"), 0);
});

test("reads the source and leaves out names that lead to two items", () => {
  const metadata = [
    {
      Business: 0,
      Categories: [category([[10000005, 5], [10000007, 5], [10000089, 5]], {
        "zh-tw": ["角色", "旅行者", "旅行者", "芙寧娜"],
        "zh-cn": ["角色", "旅行者", "旅行者", "芙宁娜"],
        "en-us": ["Character", "Traveler", "Traveler", "Furina"],
      })],
    },
    { Business: 1, Categories: [category([[20019, 3]], { "zh-tw": ["光錐", "調和"], "en-us": ["Light Cone", "Mediation"] })] },
    { Business: 2, Categories: [category([[1011, 3]], { "zh-tw": ["代理人", "安比"], "en-us": ["Agent", ""] })] },
    { Business: 3, Categories: [] },
  ];
  const index = buildIndex(metadata, { version: "2026.12.24", sha1: "0".repeat(40) });
  assert.deepEqual(index.games, {
    hk4e: [{ type: "角色", items: [["10000005", 5, "旅行者"], ["10000007", 5, "旅行者"], ["10000089", 5, "芙寧娜"]] }],
    hkrpg: [{ type: "光錐", items: [["20019", 3, "調和"]] }],
    nap: [{ type: "代理人", items: [["1011", 3, "安比"]] }],
  });
  assert.deepEqual(index.genshinNames, [["10000089", ["Furina", "芙宁娜", "芙寧娜"]]]);

  const uneven = structuredClone(metadata);
  uneven[1].Categories[0].I18n["en-us"].Entries.push("One name too many");
  assert.throws(() => buildIndex(uneven, { version: "1", sha1: "" }), /數量不一致/);
  assert.throws(() => buildIndex(metadata.slice(0, 2), { version: "1", sha1: "" }), /絕區零/);
});

test("the committed index is complete and written by the script", () => {
  assert.equal(formatIndex(current), text);
  assert.match(current.version, /^\d{4}\.\d{2}\.\d{2}(\.\d+)?$/);
  assert.deepEqual(findProblems(current, current), []);
  assert.ok(text.split("\n").some((line) => line.trim() === '["10000089",5,"芙寧娜"],'), "one line per item");
});

test("new items and corrected names pass", () => {
  const after = changed(({ games, genshinNames }) => {
    games.hk4e[0].items.push(["99999999", 5, "新角色"]);
    games.nap[1].items[0][2] = "新譯名";
    genshinNames.push(["99999999", ["New One", "新角色"]]);
    genshinNames[0][1][0] = "Corrected";
  });
  const oldName = current.games.nap[1].items[0][2];
  assert.deepEqual(findProblems(current, after, { cht: { 新角色: 99999999 }, en: { "New One": 99999999 } }), []);
  const notes = describeIndex(after, compareIndexes(current, after));
  assert.match(notes, /\*\*原神\*\*\n\n- 新增角色「新角色」（5★）/);
  assert.ok(notes.includes(`**絕區零**\n\n- 「${oldName}」改為「新譯名」`));
  assert.doesNotMatch(notes, /\*\*星穹鐵道\*\*/);
  assert.doesNotMatch(describeIndex(current), /新增/);
});

test("anything that would change stored records stops the update", () => {
  const cases = {
    不見了: ({ games }) => games.hkrpg[0].items.pop(),
    "由 5★角色變成 4★角色": ({ games }) => { games.hk4e[0].items[0][1] = 4; },
    變成: ({ games }) => { games.nap[2].items.push(games.nap[1].items.pop()); },
    重複的編號: ({ games }) => games.nap[0].items.push(games.nap[1].items[0]),
    不合格式: ({ games }) => games.hk4e[0].items.push(["99999999", 5, "<img src=x>"]),
    "一次多了 41 個": ({ games }) => {
      for (let index = 0; index < 41; index += 1) games.hkrpg[1].items.push([String(99990000 + index), 3, `光錐${index}`]);
    },
    "的編號由": ({ genshinNames }) => {
      [genshinNames[0][1], genshinNames[1][1]] = [genshinNames[1][1], genshinNames[0][1]];
    },
    不再對應到編號: ({ genshinNames }) => genshinNames[0][1].pop(),
  };
  for (const [expected, edit] of Object.entries(cases)) {
    const problems = findProblems(current, changed(edit));
    assert.ok(problems.some((problem) => problem.includes(expected)), `${expected}: ${problems}`);
  }
  for (const item of [["", 5, "無編號"], ["99999999", 6, "六星"], ["99999999", 5, ""], ["99999999", 5, "a".repeat(81)], ["99999999", 5, "換\n行"]]) {
    assert.ok(findProblems(current, changed(({ games }) => games.hk4e[0].items.push(item))).length, JSON.stringify(item));
  }
});

test("a second source has to agree on the ids of Genshin names", () => {
  const [id, [name]] = current.genshinNames[0];
  assert.deepEqual(findProblems(current, current, { en: { [name]: Number(id), "Only there": 1 } }), []);
  const problems = findProblems(current, current, { en: { [name.toUpperCase()]: 99999998 } });
  assert.equal(problems.length, 1);
  assert.match(problems[0], /UIGF 記載為 99999998/);
});
