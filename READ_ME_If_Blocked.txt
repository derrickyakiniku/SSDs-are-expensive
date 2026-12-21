============================================================
  SmartShrink 4.1 (Apple Silicon) — 安装与打开指南
============================================================

【第一步 / Step 1】安装
把 SmartShrink.app 拖到旁边的 Applications（应用程序）文件夹。
Drag SmartShrink.app into the Applications folder.

------------------------------------------------------------
【第二步 / Step 2】如果 macOS 提示“无法打开”或“Apple 无法验证”
If macOS blocks SmartShrink ("Apple could not verify..."):
------------------------------------------------------------

方法 A（推荐，只需点两下，无需终端 / Recommended GUI):
  1. 双击打开 SmartShrink.app，看到拦截弹窗后点击「完成 / Done」。
  2. 打开「系统设置 (System Settings)」→「隐私与安全性 (Privacy & Security)」。
  3. 往下滑到安全性区域，找到 "已阻止使用 SmartShrink"。
  4. 点击「仍要打开 (Open Anyway)」→ 输入开机密码确认。
  5. 完成！以后每次直接双击就能打开。

方法 B（终端一键放行 / Terminal one-liner):
  打开「终端 (Terminal)」，粘贴并回车：
  xattr -cr /Applications/SmartShrink.app

------------------------------------------------------------
【首次使用提示 / First Run】
仅支持 Apple Silicon (M1/M2/M3/M4+) Mac。
如果新 Mac 上尚未安装 HandBrakeCLI，打开 SmartShrink 后会自动下载并
验证 HandBrake 官方签名（无需 Homebrew 或终端）。
============================================================
