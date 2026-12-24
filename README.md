# 星塵檔案

原神、崩壞：星穹鐵道與絕區零的 Windows 本機抽卡記錄擷取與可視化工具。

星塵檔案會從遊戲本機 Web 快取尋找短效抽卡授權網址，直接向米哈遊／HoYoverse 官方 API 取得記錄，再以 UIGF v4.2 保存於電腦。沒有帳號登入、代理憑證、注入、遙測或雲端同步。

## 已完成的功能

- 原神、星穹鐵道、絕區零與多 UID 整合檔案。
- 多帳號下拉選單可依「遊戲＋UID」切換；總覽、圖表、最近出金、保底與明細會一起套用同一範圍。
- 原神、星穹鐵道與絕區零各有獨立自動同步按鍵；每次只掃描使用者選擇的一款遊戲。
- 支援 HoYoPlay 登錄的自訂安裝位置、執行中的遊戲位置、LocalLow 日誌與常見新舊 launcher 位置。
- 按遊戲與卡池增量分頁、去重、保留已從官方頁面消失的舊記錄；需要時可勾選「完整重新掃描」，補回以前漏掉的部分。
- 同步時會顯示進度，可隨時取消；取消後不會留下只抓到一半的記錄。
- 支援現行卡池：原神的集錄祈願與溯光祈願、星穹鐵道的聯動躍遷、絕區零的獨家重映與音擎回響。原神日後新增的卡池類型會自動從官方清單偵測。
- 原神官方回應缺少 `item_id` 時，會用隨程式附帶的道具索引補齊。索引還不認識的新角色或武器會照常保存與計入保底，不會中斷同步或匯出。
- 啟動時檢查有沒有新版程式或新的道具索引。索引可以直接在畫面上更新，不必重新下載程式。
- 可以把找到的抽卡網址複製到剪貼簿，拿去其他分析網站使用。
- 介面一律顯示繁體中文名稱，即使同步當時遊戲使用其他語言；存檔與匯出仍保留官方原本的內容。
- 總抽數、高稀有度數量、平均出金、每個共享保底卡池的目前進度。
- 出金歷史長條圖：每個卡池每次出金用了幾抽、目前已墊幾抽，長度與漸層顏色都以保底上限為滿格。
- 月份分布、最近出金、搜尋與稀有度篩選。
- 可把舊版資料夾裡的記錄一次合併進來（頁尾「帶入舊版記錄」），舊資料夾只會被讀取。
- UIGF v4.x 匯入，也接受只有道具 ID 的檔案；可將完整檔案、目前遊戲或目前帳號匯出為 UIGF v4.2；CSV 維持完整匯出。
- Windows 內建 PowerShell 本機服務，不需另外安裝資料庫。
- 瀏覽器模式可單獨匯入 UIGF；完整版則將資料寫入本機檔案。

## 快速開始

1. 解壓縮發行包。
2. 雙擊 `星塵檔案.exe`。介面會直接顯示在應用程式視窗；不會另外開啟瀏覽器或命令視窗。工具只會監聽 `127.0.0.1`，不會開放給區域網路。
3. 在欲更新的遊戲中開啟一次祈願／躍遷／調頻歷史頁面。
4. 回到星塵檔案，按「同步記錄」，再選擇「原神」、「星穹鐵道」或「絕區零」。每次只會尋找並同步所選遊戲。

抽卡網址只有約 24 小時效期。若畫面說網址已過期，請在遊戲裡重新打開一次歷史頁面，再同步一次。

想把記錄交給其他分析網站時，在「同步記錄」視窗下方按「複製原神網址」（或星穹鐵道、絕區零）。工具會先向官方確認網址仍然有效，只留下查詢記錄需要的部分，再放進剪貼簿；Windows 的剪貼簿歷程記錄與雲端剪貼簿不會保留它。拿到網址的人在失效前都能讀取你的抽卡記錄，請只貼到信任的網站。

畫面會顯示完整的 UID。要截圖或直播時，勾選頁尾的「隱藏 UID」，就會遮成 `900•••01` 這種形式；存檔與匯出不受影響。

同一款遊戲若收進多個 UID，遊戲分頁右側會出現「查看帳號」選單。「全部帳號」會明確顯示為彙總；選擇指定 UID 後，整個儀表板都只顯示該帳號。UIGF 匯出可選完整檔案、目前遊戲的所有帳號，或目前選定的單一帳號；名稱搜尋、稀有度與畫面顯示筆數不會裁掉匯出資料。

關閉應用程式視窗時，本機服務也會一併停止。頁尾在桌面版會顯示「關閉應用程式」；`啟動星塵檔案.cmd`、`停止星塵檔案.cmd` 與 `local/啟動星塵檔案.cmd` 保留作為救援入口。

桌面視窗使用 Microsoft Edge WebView2。Windows 11 通常已內建；若系統缺少執行環境，程式會顯示安裝指引，而不會靜默失敗。

資料預設保存在發行包內的 `local/data/archive.json`。移動工具時，保留整個 `local/data` 資料夾即可。

程式啟動時會查詢[發布頁面](https://github.com/kaihuang1122/stardust-gacha-archive/releases)，有新版程式或新的道具索引時在畫面上提示。不想自動檢查，就取消頁尾的「啟動時檢查」；之後仍可隨時按「檢查更新」。

更新到新版時，沿用同一個資料夾：先關閉程式，再把壓縮檔裡「星塵檔案」資料夾的內容複製進來，並選擇取代檔案。壓縮檔不含 `local/data`，所以抽卡記錄不會被動到；不要刪除整個資料夾再換上新的。新版第一次開啟時會先備份原本的記錄。

如果記錄散在好幾個版本的資料夾裡，把它們放在目前資料夾的旁邊，再按頁尾的「帶入舊版記錄」。工具會尋找旁邊與上一層的舊版資料夾，只補上目前沒有的記錄。同一時間只能開啟一份星塵檔案；若舊版還開著，新版會請你先關閉它。

自訂 HoYoPlay 位置會優先從 `GameInstallPath` 登錄取得；舊版或其他位置則會從執行中的遊戲、LocalLow 的 `Player.log`／`Player-prev.log`／`output_log.txt` 與常見 launcher 位置判定。若仍找不到，可在同步視窗手動貼入遊戲抽卡歷史頁的完整網址；直接的 `getGachaLog` API 網址也支援。工具只接受經驗證的官方 HTTPS host/path，頁面網址只會用來取得查詢參數，再改送固定白名單 API。

執行期間會在 `local/data/logs/service.jsonl` 寫入可輪替的診斷記錄，最多約 10 MiB。介面頁尾可按「下載診斷記錄」；內容不含 AuthKey、完整網址、請求內容或完整 UID，每次錯誤也會顯示可對照的診斷編號。

道具索引 `local/metadata/item-index.json` 收錄三款遊戲的名稱、種類與稀有度，並供原神由名稱找 ID。遊戲推出新角色或武器後，GitHub 上會自動發布新的索引；在畫面上按「更新索引」，工具就會下載、核對 SHA-256，並補上先前缺少的 ID。下載的索引存放在 `local/data/item-index.json`，如果損壞或比內附的還舊，就會改用內附的版本。工具不會產生偽造的 ID、名稱或稀有度。

第一次由新版寫入舊資料之前，以及每次匯入之前，原本的 `archive.json` 會先複製到 `local/data/backups/`。匯入前的備份保留最近 10 份，升級前的備份不會自動刪除。

每次存檔都會把前一版留成 `local/data/archive.previous.json`。如果 `archive.json` 損壞或不見，下次開啟會自動改用最近一份可讀的版本，並在畫面上說明；損壞的檔案會移到 `local/data/backups/`，不會刪除。想從頭開始時，請關閉程式後刪除整個 `local/data` 資料夾。

## 匯入與備份

- 「匯入 UIGF」會按 `(遊戲, UID, 記錄 ID)` 合併；檔案裡缺少的欄位不會蓋掉已知的內容。
- 原神千星奇域（UIGF 的 `hk4e_ugc`）目前不會保存；匯入時會說明略過了幾筆。
- 「匯出 → 完整檔案」適合完整備份；「目前遊戲」包含該遊戲所有 UID；「目前帳號」只包含下拉選單選定的遊戲與 UID。
- UIGF 與 CSV 內保留完整 UID 以維持相容性；「目前帳號」的檔名只標示頭尾幾碼。
- 「CSV 完整檔案」適合試算表分析，不會跟隨目前範圍，也不建議作為唯一備份。
- 官方抽卡頁只保留有限時間；請定期同步與匯出 UIGF。

## 隱私與安全

- 抽卡網址中的 `authkey` 具有短效讀取權限，應視為秘密。
- 星塵檔案只在同步期間將網址保留於記憶體，不寫入資料檔、日誌、瀏覽器儲存空間或匯出檔。只有你按下「複製…網址」時才會放進剪貼簿。
- 同步只連線到三款遊戲的官方 `mihoyo.com`／`hoyoverse.com` API host；不跟隨跨站重新導向。
- 除此之外只會連線到 GitHub，用來檢查與下載更新。請求只帶程式名稱與版本，不含抽卡記錄、UID 或網址；和開啟任何網站一樣，GitHub 會看到你的 IP 位址。取消「啟動時檢查」後，只有你按下按鈕才會連線。
- 本機服務只回應 `127.0.0.1`，會拒絕來自其他網站的請求，也不允許其他網站嵌入這個頁面。
- 不讀取帳號密碼、Cookie、SToken、程序記憶體，也不安裝代理或根憑證。
- 工具不會修改、清除或關閉遊戲快取與程序。

## 技術結構

- `app/`：React／TypeScript 可視化介面與 UIGF 轉換。
- `desktop/`：Windows WinForms／WebView2 桌面宿主、圖示與建置腳本。
- `standalone/`：可由本機服務載入的靜態入口。
- `local/`：PowerShell 5.1+ 快取掃描、官方 API 同步與本機 HTTP 服務。
- `local/metadata/`：道具索引與授權聲明；索引由 `build/update-item-index.mjs` 產生。
- `.github/workflows/`：自動更新並發布道具索引。
- `release/app/`：完成建置的離線前端。
- `tests/`：成品渲染、資料層、本機服務與桌面程式測試。

開發環境需要 Node.js 22.13+。安裝依賴後可使用 `pnpm run dev` 預覽、`pnpm run build:all` 建置、`pnpm test` 驗證介面，以及 `pnpm run test:service` 驗證本機服務。服務測試使用暫存資料夾，不會動到 `local/data`；執行前請先關閉星塵檔案。完成前端建置後，在 Windows PowerShell 5.1 執行 `desktop/build.ps1` 會取得官方 WebView2 SDK、編譯 x64 宿主，並在 `desktop/bin` 產生可直接執行的完整目錄；`build/package-release.ps1` 可再建立 Windows 與原始碼壓縮包。

## 版本與發行

原始碼以 git 管理，`main` 是最新的開發狀態。程式與道具索引各有自己的版本，所以新角色推出時不必重新發行程式：

| | 標籤 | 發布時機 |
| --- | --- | --- |
| 程式 | `v1.3.0` | 功能有改動時手動發行，標籤內附發行說明 |
| 道具索引 | `data-2026.12.24` | 有新角色或武器時自動發布；同一天的第二版是 `data-2026.12.24.2` |

- `git tag -n1`：列出所有版本。
- `git show v1.2.0`：查看某一版的發行說明與改動。
- `git diff v1.1.1 v1.2.0`：比較兩個版本。

v1.0.0 至 v1.2.0 的 commit 由當時的原始碼壓縮包重建，內容逐位元組相同。v1.1.2 的檔案已遺失，因此沒有對應的 commit。

抽卡資料（`local/data/`）、相依套件、桌面程式的建置結果與發行壓縮包都不會進入版本控制；離線前端 `release/app/` 則會，讓桌面程式不必先建置前端也能編譯。

### 道具索引

`.github/workflows/item-index.yml` 每天在台灣時間 11:17 與 23:17 執行，GitHub 忙碌時會晚一點：

1. `build/update-item-index.mjs` 從 HoYo.Gacha 下載最新的道具資料並與現有索引比對，再用 UIGF 的名稱表核對原神的 ID。
2. 如果只是新增項目或訂正名稱，通過測試後就會 commit 並發布；沒有變動則什麼都不做。
3. 如果有項目消失、ID、種類或稀有度改變，或一款遊戲一次新增超過 40 項，就會停下來並讓這次執行失敗。看過列出的變動、確認沒有問題後，到 Actions 頁面手動執行一次並勾選「我看過上次失敗時列出的變動…」。

儲存庫連續 60 天沒有任何活動時，GitHub 會停用排程，可以在 Actions 頁面重新啟用。

### 發行新版程式

1. 先執行 `git pull`，取回自動提交的道具索引，再更新版本號：`package.json`、`package-lock.json`、`app/lib/version.ts`、`local/StarDustArchive.ps1`、`desktop/MainForm.cs`、`desktop/Program.cs` 與 `desktop/app.manifest`。`pnpm test` 會檢查是否一致。
2. 照上一節建置並測試，連同 `release/app/` 一起 commit。
3. 執行 `build/package-release.ps1`，壓縮包與核對碼會輸出到 `outputs/`。
4. 寫好發行說明（第一行是標題，不加 `#`）並建立標籤：`git tag -a v1.3.0 --cleanup=whitespace -F 發行說明.md`。少了 `--cleanup=whitespace`，git 會把 `#` 開頭的小標題當成註解刪掉。
5. 推送並發布：`git push origin main v1.3.0`，再執行 `gh release create v1.3.0 outputs/StarDustArchive-Windows-v1.3.0.zip outputs/StarDustArchive-source-v1.3.0.zip outputs/SHA256SUMS-v1.3.0.txt --title "星塵檔案 v1.3.0" --notes-file 發行說明.md`。

已安裝的程式依發布頁面上最新的 `vX.Y.Z` 判斷有沒有新版，只推送標籤不會出現提示。儲存庫改名或搬家時，要一併修改 `local/StarDustArchive.ps1` 開頭的 `$script:ReleaseRepository`。

## 格式與研究依據

- [UIGF v4.2 官方規格](https://uigf.org/en/standards/uigf.html)：三款遊戲、多帳號與欄位格式。
- [Starward 抽卡核心](https://github.com/Scighost/Starward/tree/main/src/Starward.Core/Gacha)：現行 endpoint、卡池類型、分頁與區服處理參考。
- [HoYo.Gacha](https://github.com/lgou2w/HoYo.Gacha)：三遊戲本機 Chromium 快取擷取流程參考。
- [HoYo.Gacha metadata updater](https://hoyo-gacha-v1.lgou2w.com/GachaMetadata/v2/index.json)：道具索引的資料來源；索引內記錄來源的 SHA-1，並附 MIT 授權聲明。
- [UIGF-API](https://github.com/UIGF-org/UIGF-API)：發布新索引前，用來核對原神 ID 的公開名稱表。
- [HoYo.Gacha DiskCache 文件](https://github.com/lgou2w/HoYo.Gacha/blob/main/docs/DiskCache.md)：Chromium blockfile 快取格式參考。

星塵檔案是非官方社群工具，與米哈遊、HoYoverse 或 Cognosphere 無關。遊戲名稱、圖示與相關商標屬其權利人；程式內附三款遊戲的官方圖示，只用來標示記錄屬於哪一款遊戲，不適用本專案的授權條款。
