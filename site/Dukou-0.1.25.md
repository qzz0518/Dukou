## 更新日志

- **新增「上次之后」增量 Markdown 笔记同步**：快捷微信转发新增「上次之后」范围，在所选文件夹中自动定位该聊天已有的 Markdown 笔记（支持移动或重命名后的笔记目录），仅从最新消息往回导出到上次结束处并原地追加新消息与附件，完整保留笔记内的手动编辑、Obsidian 属性字段、补充附件、纯文本记录与 HTML 预览（[#24](https://github.com/qzz0518/Dukou/issues/24)、[#25](https://github.com/qzz0518/Dukou/pull/25)）。
- **修复英文版微信导出日期解析**：支持识别英文版微信 `Chat History.txt` 中的 `yyyy-M-d HH:mm` 时间格式，并优先识别简繁中英文原生根目录文本记录，使英文版微信导出的 Markdown 笔记、HTML 预览和消息条数统计正常工作（[#25](https://github.com/qzz0518/Dukou/pull/25)）。

特别感谢 [@MrReasonable](https://github.com/MrReasonable) 提出 [#24](https://github.com/qzz0518/Dukou/issues/24) 并贡献 [#25](https://github.com/qzz0518/Dukou/pull/25)！

## Changelog

- **New “New since last” incremental Markdown note sync**: Quick WeChat Forward can now find a chat’s existing exported Markdown note in the chosen folder (even after moving or renaming it), export backwards only to where that note ended, and append newly arrived messages and attachments in place while preserving your inline edits, Obsidian front-matter properties, supplemental attachments, plain-text transcript, and HTML preview ([#24](https://github.com/qzz0518/Dukou/issues/24), [#25](https://github.com/qzz0518/Dukou/pull/25)).
- **Fixed English WeChat export date parsing**: Recognize `yyyy-M-d HH:mm` timestamps in `Chat History.txt` and prioritize native root transcripts across Simplified Chinese, Traditional Chinese, and English so Markdown notes, HTML previews, and message counts work properly when WeChat runs in English ([#25](https://github.com/qzz0518/Dukou/pull/25)).

Special thanks to [@MrReasonable](https://github.com/MrReasonable) for proposing [#24](https://github.com/qzz0518/Dukou/issues/24) and contributing [#25](https://github.com/qzz0518/Dukou/pull/25)!
