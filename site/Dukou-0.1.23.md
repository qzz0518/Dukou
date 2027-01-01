## 更新日志

- 快捷微信转发新增对英文版和繁体中文版微信的支持。
- 首次转发弹出微信「功能使用须知」时会等待用户确认，自动关闭 ZIP 导出提示框，并在 macOS 限制辅助功能点击微信时给出明确提示。
- 大幅提升微信 4.2.2 上的多选与分批转发稳定性：适配消息列表重建、实时翻译消息（含引用回复）、超高消息、独立聊天窗口以及分享面板关闭后的翻页衔接。
- 点击前确认微信窗口与分享菜单已真正在最前（兼容中文等系统语言），保持「全部可转发消息」在最早消息紧贴顶部时正常工作，并完善 `latest.json` 失败诊断日志。

特别感谢 [@MrReasonable](https://github.com/MrReasonable) 贡献 [#23](https://github.com/qzz0518/Dukou/pull/23)，带来英文与繁体中文微信支持以及微信 4.2.2 多选和转发稳定性的大量改进。

## Changelog

- Quick WeChat forward now supports WeChat in English and Traditional Chinese, in addition to Simplified Chinese.
- Wait for you to accept WeChat’s forwarding terms notice on first use, automatically dismiss the ZIP export notice, and report clearly when macOS restricts Accessibility clicks for WeChat.
- Improved message selection and multi-batch reliability on WeChat 4.2.2 across list rebuilds, live auto-translated messages (including quoted replies), tall messages, popped-out chat windows, and post-share sheet dismissal.
- Wait until WeChat’s window and Share menu are truly on top before clicking (including on localized macOS systems), keep “All forwardable messages” working when the oldest message sits flush at the top of the list, and improve failure diagnostics in `latest.json`.

Special thanks to [@MrReasonable](https://github.com/MrReasonable) for contributing [#23](https://github.com/qzz0518/Dukou/pull/23), bringing English and Traditional Chinese WeChat support along with extensive WeChat 4.2.2 reliability improvements.
