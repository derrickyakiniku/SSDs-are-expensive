============================================================
  SmartShrink (Apple Silicon) — 安裝與開啟指南
============================================================

【第一步 / Step 1】安裝
將 SmartShrink.app 拖入旁邊的 Applications（應用程式）資料夾。
Drag SmartShrink.app into the Applications folder.

------------------------------------------------------------
【簽章限制說明 / Signing Note】
SmartShrink 採用 Ad-hoc 簽章並啟用 Hardened Runtime，未使用付費
Apple Developer ID 憑證，亦未完成 Apple Notarization（公證）。
因此首次在新 Mac 開啟時會出現 Gatekeeper 攔截提示；更新／重新編譯後，
macOS 也可能再次詢問資料夾存取權限。

------------------------------------------------------------
【第二步 / Step 2】macOS 正式開啟流程（仍要打開 / Open Anyway）
If macOS blocks SmartShrink ("Apple could not verify..."):
------------------------------------------------------------
  1. 雙擊開啟 SmartShrink.app，看到攔截視窗後點擊「完成 / Done」。
  2. 開啟「系統設定 (System Settings)」→「隱私權與安全性 (Privacy & Security)」。
  3. 往下滑到安全性區域，找到「已封鎖使用 SmartShrink」。
  4. 點擊「仍要打開 / 強制開啟 (Open Anyway)」→ 輸入開機密碼確認。
  5. 完成！以後每次直接雙擊即可開啟。

------------------------------------------------------------
【首次使用提示 / First Run】
僅支援 Apple Silicon (M1 / M2 / M3 / M4+) Mac。
若新 Mac 上尚未安裝官方簽章版 HandBrakeCLI，開啟 SmartShrink 後可一鍵
自動下載並驗證 HandBrake 官方 Developer ID 簽章。
============================================================
