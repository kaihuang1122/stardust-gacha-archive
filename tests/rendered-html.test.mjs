import assert from "node:assert/strict";
import { access, readdir, readFile } from "node:fs/promises";
import test from "node:test";

async function render() {
  const workerUrl = new URL("../dist/server/index.js", import.meta.url);
  workerUrl.searchParams.set("test", `${process.pid}-${Date.now()}`);
  const { default: worker } = await import(workerUrl.href);

  return worker.fetch(
    new Request("http://localhost/", { headers: { accept: "text/html" } }),
    {
      ASSETS: { fetch: async () => new Response("Not found", { status: 404 }) },
    },
    { waitUntil() {}, passThroughOnException() {} },
  );
}

test("server-renders the finished Traditional Chinese archive", async () => {
  const response = await render();
  assert.equal(response.status, 200);
  assert.match(response.headers.get("content-type") ?? "", /^text\/html\b/i);

  const html = await response.text();
  assert.match(html, /<html lang="zh-Hant">/i);
  assert.match(html, /星塵檔案/);
  assert.match(html, /本機抽卡檔案館/);
  assert.match(html, /同步記錄/);
  assert.match(html, /支援 UIGF v4\.2/);
  assert.match(html, /og\.png/);
  assert.doesNotMatch(html, /codex-preview|react-loading-skeleton|Starter Project/i);
});

test("keeps secrets out of persistent browser state", async () => {
  const [component, uigf, packageJson] = await Promise.all([
    readFile(new URL("../app/components/GachaArchive.tsx", import.meta.url), "utf8"),
    readFile(new URL("../app/lib/uigf.ts", import.meta.url), "utf8"),
    readFile(new URL("../package.json", import.meta.url), "utf8"),
  ]);

  assert.match(component, /臨時授權網址不會被保存/);
  assert.match(component, /localStorage\.setItem\(LOCAL_CACHE_KEY, JSON\.stringify\(toUigf/);
  assert.doesNotMatch(component, /localStorage\.setItem\([^\n]*(authkey|syncUrl)/i);
  assert.match(uigf, /version:\s*"v4\.2"/);
  assert.match(uigf, /record\.uigfGachaType/);
  assert.doesNotMatch(packageJson, /react-loading-skeleton/);
});

test("offers a separate automatic sync action for each game", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  assert.match(component, /GAME_ORDER\.map\(\(game\) =>[\s\S]*handleSync\(true, game\)/);
  assert.match(component, /automatic \? \{ game: targetGame \}/);
  assert.match(component, /syncAbortRef\.current\?\.abort\(\)/);
  assert.match(component, /每次只掃描你選的一款遊戲/);
  assert.doesNotMatch(component, /自動尋找可用遊戲/);
});

test("keeps service health separate from archive parsing and reports safe client diagnostics", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  assert.match(component, /Promise\.allSettled/);
  assert.match(component, /setStatus\(\{ \.\.\.statusResult\.value, available: true \}\)/);
  assert.match(component, /本機服務已連線，但檔案未載入/);
  assert.match(component, /\/api\/diagnostics\/client-error/);
  assert.match(component, /CLIENT_ERROR_MESSAGE_LIMIT = 240/);
});

test("draws the monthly chart only from records that exist", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  // Every game used to get a visible line, even in a month without a record.
  assert.match(component, /GAME_ORDER\.filter\(\(game\) => bucket\.byGame\[game\] > 0\)\.map/);
  assert.match(component, /height: `\$\{\(bucket\.total \/ maxMonth\) \* 100\}%`/);
});

test("provides a game-qualified account selector for the whole dashboard", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  assert.match(component, /className="account-picker"/);
  assert.match(component, /全部帳號（彙總/);
  assert.match(component, /getScopedRecords\(archive\.records, gameFilter, effectiveAccountFilter\)/);
  assert.match(component, /UID \{showUid\(pool\.uid\)\}/);
});

test("shows complete UIDs unless the player hides them, everywhere at once", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  // One import and one use: every UID on the page follows the same switch.
  assert.equal(component.match(/maskUid/g).length, 2);
  assert.match(component, /const showUid = uidHidden \? maskUid : \(uid: string\) => uid;/);
  assert.doesNotMatch(component, /UID \$?\{[a-zA-Z]+\.uid\}|uid=\{[a-zA-Z]+\.uid\}|<code>\{record\.uid\}/);
  assert.match(component, /<PullHistory [^>]*showUid=\{showUid\}/);
  // Read before any record appears, or a hidden UID would flash up at the start.
  const settingRead = component.indexOf("setUidHidden(loadUidHidden())");
  assert.ok(settingRead > 0 && settingRead < component.indexOf("setArchive(localArchive)"));
});

test("offers explicit full, current-game, and current-account UIGF exports", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  assert.match(component, /<strong>完整檔案<\/strong>/);
  assert.match(component, /<strong>目前遊戲<\/strong>/);
  assert.match(component, /<strong>目前帳號<\/strong>/);
  assert.match(component, /scopeArchiveForUigf\(archive, \{ kind: "game"/);
  assert.match(component, /kind: "account"/);
  assert.match(component, /CSV 完整檔案/);
  assert.match(component, /privateAccountFileLabel\(selectedAccount\.uid\)/);
  assert.doesNotMatch(component, /filenameScope\s*=.*\$\{selectedAccount\.uid\}/);
});

test("copies a link without ever holding it, and warns about sharing it", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  assert.match(component, /fetch\("\/api\/link\/copy"/);
  assert.doesNotMatch(component, /navigator\.clipboard|json\.url/);
  assert.match(component, /請只貼到信任的網站/);
});

test("looks for updates through the local service only, and can be told not to", async () => {
  const [component, updates] = await Promise.all([
    readFile(new URL("../app/components/GachaArchive.tsx", import.meta.url), "utf8"),
    readFile(new URL("../app/lib/updates.ts", import.meta.url), "utf8"),
  ]);

  assert.doesNotMatch(updates, /https?:/);
  assert.match(component, /if \(settings\.automatic\)/);
  assert.match(component, /啟動時檢查/);
  assert.match(component, /略過這一版/);
});

test("bridges the footer shutdown action to the desktop host", async () => {
  const component = await readFile(
    new URL("../app/components/GachaArchive.tsx", import.meta.url),
    "utf8",
  );

  assert.match(component, /getDesktopHostBridge/);
  assert.match(component, /bridge\.postMessage\(\{ type: "close-app" \}\)/);
  assert.match(component, /desktopHost \? "關閉應用程式" : "停止本機服務"/);
});

test("ships a local build with exactly the files its page uses", async () => {
  const folder = new URL("../release/app/", import.meta.url);
  const html = await readFile(new URL("index.html", folder), "utf8");
  const used = [...html.matchAll(/(?:src|href)="\.\/([^"]+)"/g)].map((match) => match[1]);
  for (const style of used.filter((path) => path.endsWith(".css"))) {
    const css = await readFile(new URL(style, folder), "utf8");
    used.push(...[...css.matchAll(/url\(\.\/([^)]+)\)/g)].map((match) => `assets/${match[1]}`));
  }
  const shipped = (await readdir(folder, { recursive: true, withFileTypes: true }))
    .filter((entry) => entry.isFile() && entry.name !== "index.html")
    .map((entry) => `assets/${entry.name}`)
    .sort();
  assert.deepEqual(shipped, used.sort());
  for (const game of ["hk4e", "hkrpg", "nap"]) {
    assert.ok(shipped.some((path) => path.startsWith(`assets/${game}-`)), `the icon of ${game}`);
  }
  await access(new URL("../public/og.png", import.meta.url));
});
