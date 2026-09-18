# Launchbit

Launchbit 是一款以 Swift 與 AppKit 製作的原生 macOS App 啟動器，操作方向接近經典 Launchpad。它提供全螢幕應用程式網格、分頁、資料夾、搜尋與拖曳排序，不需要外部套件、帳號或網路服務。

> 目前版本：1.2.0（22）  
> 最低系統需求：macOS 14  
> 目標作業系統版本：macOS 27
> 目前建置目標：Apple Silicon（arm64）

## 主要功能

- 從 `/Applications`、`~/Applications` 與 macOS 系統 App 目錄掃描應用程式。
- 支援名稱、別名、縮寫、中文拼音及拼音首字母搜尋。
- 支援觸控板、滑鼠、鍵盤與分頁圓點切換頁面。
- 可拖曳排序、跨頁移動、建立資料夾及把 App 移入或移出資料夾。
- 拖到最後一頁右側時可建立新分頁。
- 內建圖示大小、網格、桌布模糊、快捷鍵、觸發角及 App 來源等設定。
- 啟動後可在背景待命，從 Dock、`⌥ Space` 或已設定的觸發方式開啟／收起。
- 第一次啟動時可沿用舊版 Orbit 的版面設定。

## 專案結構

```text
Launchbit/
├── Sources/            # AppKit 應用程式原始碼
├── Resources/          # Info.plist 與 App 圖示來源
├── Tests/              # 版面、搜尋、分頁與匯入測試
├── Tools/              # App 圖示產生器
├── Package.swift       # Swift Package 定義
└── build.sh            # 編譯、封裝、產生圖示及簽章
```

`build/`、`dist/` 與 Swift 快取都是可重新產生的內容，因此不納入 Git。

## 建置需求

請先安裝以下任一工具鏈：

- Xcode；或
- Xcode Command Line Tools。

確認工具鏈可用：

```bash
xcrun --sdk macosx --show-sdk-path
xcrun swiftc --version
```

若 Xcode 尚未完成首次啟動設定，可明確指定 Command Line Tools：

```bash
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
```

## 建置 App

在專案根目錄執行：

```bash
bash build.sh
```

建置腳本會完成以下工作：

1. 以 `Resources/LaunchbitIcon.png` 產生完整的 `.icns`。
2. 將 Swift 原始碼編譯成 arm64 執行檔。
3. 建立 `dist/Launchbit.app`。
4. 套用本機 ad-hoc 簽章並驗證 App 套件。

完成後可直接開啟：

```bash
open dist/Launchbit.app
```

也可以將 `Launchbit.app` 複製到 `/Applications`。目前的 ad-hoc 簽章適合本機測試；若要公開分發，仍需使用 Apple Developer ID 重新簽章並完成公證。

## 執行測試

目前測試是獨立的 Swift 測試程式，不依賴第三方測試框架：

```bash
mkdir -p build/module-cache
SDK="$(xcrun --sdk macosx --show-sdk-path)"
xcrun swiftc -swift-version 5 -sdk "$SDK" \
  -module-cache-path "$PWD/build/module-cache" \
  Sources/Core.swift Tests/main.swift \
  -o build/core-tests
./build/core-tests
```

成功時會輸出 `PASS` 及通過的檢查數量。也可以另外驗證設定檔與 App 簽章：

```bash
plutil -lint Resources/Info.plist
codesign --verify --strict --verbose=2 dist/Launchbit.app
```

## 開發與診斷

可直接在 Xcode 開啟 `Package.swift` 進行編輯；正式 `.app` 封裝仍以 `build.sh` 為準。

列出 Launchbit 掃描到的 App：

```bash
dist/Launchbit.app/Contents/MacOS/Launchbit --diagnose
```

使用獨立的暫存設定啟動 UI，避免更動日常版面：

```bash
open -n dist/Launchbit.app --args --isolated --show
```

隔離模式會將版面資料放在暫存目錄的 `Launchbit-UI-Test/layout.json`。

## 設定與資料

Launchbit 的版面與偏好設定儲存在：

```text
~/Library/Application Support/LaunchbitLauncher/layout.json
```

若第一次啟動時尚未建立 Launchbit 設定，但存在下列舊版 Orbit 設定，Launchbit 會複製並沿用它；舊檔不會被刪除：

```text
~/Library/Application Support/OrbitLauncher/layout.json
```

設定頁亦支援匯出及匯入 JSON。匯入前會在相同設定目錄建立時間戳備份。

## 常用操作

| 操作 | 方法 |
| --- | --- |
| 開啟／收起 | Dock 圖示或 `⌥ Space` |
| 搜尋 | 直接輸入關鍵字 |
| 啟動 App | 點擊圖示，或以方向鍵選擇後按 Enter |
| 換頁 | 觸控板、滑鼠滾輪、拖曳空白處、分頁圓點或 `⌘←`／`⌘→` |
| 建立資料夾 | 將 App 拖到另一個 App 中央短暫停留 |
| 跨頁拖曳 | 將 App 拖到目前網格左右邊緣 |
| 設定 | 右下角齒輪或 `⌘,` |
| 重新掃描 | `⌘R` |
| 關閉目前畫面 | Esc |
| 完全結束 | `⌘Q` |

## 隱私與限制

- Launchbit 是獨立實作，不使用 LaunchOS 的程式碼或圖像資源。
- App 掃描與版面設定皆在本機處理，不需要登入或連線到外部服務。
- 目前僅建置 arm64，尚未提供 Intel 通用二進位檔。
- 專案不包含自動更新、Developer ID 簽章或 Apple 公證流程。
