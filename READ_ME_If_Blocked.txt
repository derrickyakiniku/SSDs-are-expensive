============================================================
  SmartShrink 4.1 (Apple Silicon) — 安裝與開啟指南
============================================================

【第一步 / Step 1】安裝
將 SmartShrink.app 拖入旁邊的 Applications（應用程式）資料夾。
Drag SmartShrink.app into the Applications folder.

------------------------------------------------------------
【第二步 / Step 2】如果 macOS 提示「無法開啟」或「Apple 無法驗證」
If macOS blocks SmartShrink ("Apple could not verify..."):
------------------------------------------------------------

方法 A（推薦，只需點兩下，無需終端機 / Recommended GUI）：
  1. 雙擊開啟 SmartShrink.app，看到攔截視窗後點擊「完成 / Done」。
  2. 開啟「系統設定 (System Settings)」→「隱私權與安全性 (Privacy & Security)」。
  3. 往下滑到安全性區域，找到「已封鎖使用 SmartShrink」。
  4. 點擊「強制開啟 (Open Anyway)」→ 輸入開機密碼確認。
  5. 完成！以後每次直接雙擊即可開啟。

方法 B（終端機一鍵放行 / Terminal one-liner）：
  開啟「終端機 (Terminal)」，貼上並按下 Enter：
  xattr -cr /Applications/SmartShrink.app

------------------------------------------------------------
【首次使用提示 / First Run】
僅支援 Apple Silicon (M1 / M2 / M3 / M4+) Mac。
若新 Mac 上尚未安裝 HandBrakeCLI，開啟 SmartShrink 後可一鍵自動下載並
驗證 HandBrake 官方簽章（無需 Homebrew 或終端機）。
============================================================
