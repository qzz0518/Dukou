## 更新日志

- **长聊天消息选取与续传定位提速约 3 倍**：已加载数千条历史记录的长聊天中，按键焦点校验、「全部本机消息」起点边界判断与断点续传子控件轮询均改为读取极小段 `AXChildren` 切片，避免每次按键跨进程复制整张消息列表，覆盖按条数、「上次之后」、「全部本机消息」及断点续传全流程（[#26](https://github.com/qzz0518/Dukou/pull/26)）。

特别感谢 [@MrReasonable](https://github.com/MrReasonable) 贡献 [#26](https://github.com/qzz0518/Dukou/pull/26)！

## Changelog

- **~3× faster message selection and resume positioning in long chats**: Focus checks, “All local messages” start-boundary checks, and resume sub-element polls now inspect small `AXChildren` slices instead of copying the entire message list across IPC on every key press — speeding up by-count, “New since last”, “All local messages”, and interrupted-export resume walks ([#26](https://github.com/qzz0518/Dukou/pull/26)).

Special thanks to [@MrReasonable](https://github.com/MrReasonable) for contributing [#26](https://github.com/qzz0518/Dukou/pull/26)!
