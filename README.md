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
- 原神官方回應缺少 `item_id` 時，會用隨程式附帶的離線索引補齊。索引還不認識的新角色或武器會照常保存與計入保底，不會中斷同步或匯出。
- 介面一律顯示繁體中文名稱，即使同步當時遊戲使用其他語言；存檔與匯出仍保留官方原本的內容。
- 總抽數、高稀有度數量、平均出金、每個共享保底卡池的目前進度。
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

同一款遊戲若收進多個 UID，遊戲分頁右側會出現「查看帳號」選單。「全部帳號」會明確顯示為彙總；選擇指定 UID 後，整個儀表板都只顯示該帳號。UIGF 匯出可選完整檔案、目前遊戲的所有帳號，或目前選定的單一帳號；名稱搜尋、稀有度與畫面顯示筆數不會裁掉匯出資料。

關閉應用程式視窗時，本機服務也會一併停止。頁尾在桌面版會顯示「關閉應用程式」；`啟動星塵檔案.cmd`、`停止星塵檔案.cmd` 與 `local/啟動星塵檔案.cmd` 保留作為救援入口。

桌面視窗使用 Microsoft Edge WebView2。Windows 11 通常已內建；若系統缺少執行環境，程式會顯示安裝指引，而不會靜默失敗。

資料預設保存在發行包內的 `local/data/archive.json`。移動工具時，保留整個 `local/data` 資料夾即可。

更新到新版時，把新版解壓縮到舊版資料夾旁邊，開啟後按「帶入舊版記錄」。工具會尋找旁邊與上一層的舊版資料夾，只補上目前沒有的記錄。同一時間只能開啟一份星塵檔案；若舊版還開著，新版會請你先關閉它。

自訂 HoYoPlay 位置會優先從 `GameInstallPath` 登錄取得；舊版或其他位置則會從執行中的遊戲、LocalLow 的 `Player.log`／`Player-prev.log`／`output_log.txt` 與常見 launcher 位置判定。若仍找不到，可在同步視窗手動貼入遊戲抽卡歷史頁的完整網址；直接的 `getGachaLog` API 網址也支援。工具只接受經驗證的官方 HTTPS host/path，頁面網址只會用來取得查詢參數，再改送固定白名單 API。

執行期間會在 `local/data/logs/service.jsonl` 寫入可輪替的診斷記錄，最多約 10 MiB。介面頁尾可按「下載診斷記錄」；內容不含 AuthKey、完整網址、請求內容或完整 UID，每次錯誤也會顯示可對照的診斷編號。

離線道具索引位於 `local/metadata/`：`genshin-item-map.json` 供原神由名稱找 ID，`item-details.json` 收錄三款遊戲的名稱、種類與稀有度。遇到索引尚未收錄的新項目時，畫面會提示「更新道具索引」；按下後才會從 `api.uigf.org` 下載公開的名稱表，不會送出任何個人資料，更新後會自動補上先前缺少的 ID。工具不會產生偽造的 ID、名稱或稀有度。

第一次由新版寫入舊資料之前，以及每次匯入之前，原本的 `archive.json` 會先複製到 `local/data/backups/`。匯入前的備份保留最近 10 份，升級前的備份不會自動刪除。

每次存檔都會把前一版留成 `local/data/archive.previous.json`。如果 `archive.json` 損壞或不見，下次開啟會自動改用最近一份可讀的版本，並在畫面上說明；損壞的檔案會移到 `local/data/backups/`，不會刪除。想從頭開始時，請關閉程式後刪除整個 `local/data` 資料夾。

## 匯入與備份

- 「匯入 UIGF」會按 `(遊戲, UID, 記錄 ID)` 合併；檔案裡缺少的欄位不會蓋掉已知的內容。
- 原神千星奇域（UIGF 的 `hk4e_ugc`）目前不會保存；匯入時會說明略過了幾筆。
- 「匯出 → 完整檔案」適合完整備份；「目前遊戲」包含該遊戲所有 UID；「目前帳號」只包含下拉選單選定的遊戲與 UID。
- UIGF 內保留真正 UID 以維持相容性，畫面與目前帳號的檔名只使用遮罩標示。
- 「CSV 完整檔案」適合試算表分析，不會跟隨目前範圍，也不建議作為唯一備份。
- 官方抽卡頁只保留有限時間；請定期同步與匯出 UIGF。

## 隱私與安全

- 抽卡網址中的 `authkey` 具有短效讀取權限，應視為秘密。
- 星塵檔案只在同步期間將網址保留於記憶體，不寫入資料檔、日誌、瀏覽器儲存空間或匯出檔。
- 同步只連線到三款遊戲的官方 `mihoyo.com`／`hoyoverse.com` API host；不跟隨跨站重新導向。唯一的例外是你自己按下「更新道具索引」。
- 本機服務只回應 `127.0.0.1`，會拒絕來自其他網站的請求，也不允許其他網站嵌入這個頁面。
- 不讀取帳號密碼、Cookie、SToken、程序記憶體，也不安裝代理或根憑證。
- 工具不會修改、清除或關閉遊戲快取與程序。

## 技術結構

- `app/`：React／TypeScript 可視化介面與 UIGF 轉換。
- `desktop/`：Windows WinForms／WebView2 桌面宿主、圖示與建置腳本。
- `standalone/`：可由本機服務載入的靜態入口。
- `local/`：PowerShell 5.1+ 快取掃描、官方 API 同步與本機 HTTP 服務。
- `local/metadata/`：離線道具索引與授權聲明；由 `build/generate-genshin-item-map.mjs` 產生。
- `release/app/`：完成建置的離線前端。
- `tests/`：成品渲染、資料層、本機服務與桌面程式測試。

開發環境需要 Node.js 22.13+。安裝依賴後可使用 `pnpm run dev` 預覽、`pnpm run build:all` 建置、`pnpm test` 驗證介面，以及 `pnpm run test:service` 驗證本機服務。服務測試使用暫存資料夾，不會動到 `local/data`；執行前請先關閉星塵檔案。完成前端建置後，在 Windows PowerShell 5.1 執行 `desktop/build.ps1` 會取得官方 WebView2 SDK、編譯 x64 宿主，並在 `desktop/bin` 產生可直接執行的完整目錄；`build/package-release.ps1` 可再建立 Windows 與原始碼壓縮包。

## 版本與發行

原始碼以 git 管理。`main` 是最新的開發狀態；每個發行版本都有同名標籤，標籤內附當時的發行說明。

- `git tag -n1`：列出所有版本。
- `git show v1.2.0`：查看某一版的發行說明與改動。
- `git diff v1.1.1 v1.2.0`：比較兩個版本。

v1.0.0 至 v1.2.0 的 commit 由當時的原始碼壓縮包重建，內容逐位元組相同。v1.1.2 的檔案已遺失，因此沒有對應的 commit。

抽卡資料（`local/data/`）、相依套件、桌面程式的建置結果與發行壓縮包都不會進入版本控制；離線前端 `release/app/` 則會，讓桌面程式不必先建置前端也能編譯。

發行新版：

1. 更新版本號：`package.json`、`package-lock.json`、`app/lib/version.ts`、`local/StarDustArchive.ps1`、`desktop/MainForm.cs`、`desktop/Program.cs` 與 `desktop/app.manifest`。`pnpm test` 會檢查是否一致。
2. 照上一節建置並測試，連同 `release/app/` 一起 commit。
3. 執行 `build/package-release.ps1`，壓縮包與核對碼會輸出到 `outputs/`。
4. 建立標籤：`git tag -a v1.3.0 --cleanup=whitespace -F 發行說明.md`。少了 `--cleanup=whitespace`，git 會把 `#` 開頭的 Markdown 標題當成註解刪掉。

## 格式與研究依據

- [UIGF v4.2 官方規格](https://uigf.org/en/standards/uigf.html)：三款遊戲、多帳號與欄位格式。
- [Starward 抽卡核心](https://github.com/Scighost/Starward/tree/main/src/Starward.Core/Gacha)：現行 endpoint、卡池類型、分頁與區服處理參考。
- [HoYo.Gacha](https://github.com/lgou2w/HoYo.Gacha)：三遊戲本機 Chromium 快取擷取流程參考。
- [HoYo.Gacha metadata updater](https://hoyo-gacha-v1.lgou2w.com/GachaMetadata/v2/index.json)：離線道具索引來源；發行包固定 SHA-1 並附 MIT 授權聲明。
- [UIGF-API](https://github.com/UIGF-org/UIGF-API)：「更新道具索引」使用的公開名稱表，也用來交叉核對離線索引。
- [HoYo.Gacha DiskCache 文件](https://github.com/lgou2w/HoYo.Gacha/blob/main/docs/DiskCache.md)：Chromium blockfile 快取格式參考。

星塵檔案是非官方社群工具，與米哈遊、HoYoverse 或 Cognosphere 無關。遊戲名稱與相關商標屬其權利人；本專案不附帶遊戲圖片或官方素材。
