## 更新日志

- 适配 macOS 27.3+「系统与App保护覆盖」授权引导：自动将 Dukou 登记到 `+ › 最近请求`，在「系统设置」窗口旁停靠实时四步悬浮引导卡片（不遮挡授权弹窗），并准确识别仅单应用授权与开启完整权限后需重新打开 Dukou 的状态。
- 右键点击消息前自动将超出屏幕边缘的微信聊天窗口拉回显示器可见区域（无法移动时给出明确提示），修复微信窗口伸出屏幕右侧时自发消息无法弹出「多选」菜单的问题（[#21](https://github.com/qzz0518/Dukou/issues/21)）。
- 修复连续表情包、空文本消息气泡或常驻浮层导致的键盘多选卡住问题，以及分批导出中断后点击「继续」时因普通模式消息子控件焦点与进入多选初始列表焦点导致的续传失败。
- 在 `latest.json` 旁保留 `last-failure.json`，避免后续运行覆盖上一次失败的诊断日志。

感谢 [@Sigejiao](https://github.com/Sigejiao) 提交 [#21](https://github.com/qzz0518/Dukou/issues/21) 并附上完整诊断日志。

## Changelog

- Guided authorization for macOS 27.3+ **System & App Protection Override**: pre-registers Dukou under `+ › Recently Requested`, perches a live 4-step floating guide card beside System Settings without covering sheets, and clearly detects per-app partial access as well as when Dukou needs to be reopened after granting full access.
- Automatically pull off-screen WeChat chat windows back into the display’s visible area before right-clicking messages (or report clearly if the window cannot be moved), fixing multi-select menu failures on right-aligned messages when WeChat extends past a screen edge ([#21](https://github.com/qzz0518/Dukou/issues/21)).
- Fixed keyboard range selection stalls in chats with consecutive stickers, empty-text bubbles, or persistent overlays, and fixed interrupted multi-batch exports failing when clicking **Continue** to resume across normal-mode message sub-elements and initial multi-select list focus.
- Preserve `last-failure.json` alongside `latest.json` so subsequent runs do not overwrite failure diagnostics.

Thanks to [@Sigejiao](https://github.com/Sigejiao) for reporting [#21](https://github.com/qzz0518/Dukou/issues/21) with detailed diagnostic logs.
