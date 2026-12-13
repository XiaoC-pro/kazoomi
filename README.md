<div align=center>

<h1>kazoomi</h1>

<img src="assets/images/logo/logo_rounded.png" width=200></img>

<img src="https://img.shields.io/badge/Flutter-03A9F4?style=for-the-badge&logo=flutter&logoColor=white"></img>
<img src="https://img.shields.io/badge/Dart-00B4AB?style=for-the-badge&logo=Dart&logoColor=white"></img>

<p><b>kazumi 整合了 Syncplay「一起看」的 fork，由 deepseek 制作。</b></p>

<p>保留 Kazumi 全部能力（自定义 XPath 规则采集、在线播放、Anime4K 实时超分、弹幕、评论），
并在播放页侧栏新增「一起看」页签，让多个设备同步播放同一集。绝赞开发中 (～￣▽￣)～</p>
</div>

## kazoomi 是什么

上游 [Kazumi](https://github.com/Predidit/Kazumi) 使用 Flutter 开发，基于自定义规则采集番剧并在线观看。
kazoomi 是它的 fork：**只改动播放页侧栏那一页 UI**，在「选集」与「评论」之间插入「一起看」，
底层接入开源同步观看协议 [Syncplay](https://syncplay.pl/) 的客户端协议实现，
可直接使用公共 Syncplay 服务器，也能一键在本机开一个 Syncplay 兼容房主服务器。

## 一起看（Watch Party）

播放页右侧侧栏：**选集 · 一起看 · 评论**。

- **公共服务器**：内置 Syncplay 官方公共服务器（`syncplay.pl` 的 8995 / 8996 / 8997 / 8998 / 8999 端口），填同一个房间号即可加入同一场。
- **本机开房**：不依赖公网，应用内置一个 Syncplay 兼容房主服务器（默认端口 `8999`），把屏幕上显示的地址分享给朋友即可。
- **UU 加速器通用联机房**：没有公网 IP 时，用 UU 的「通用联机房」把双方拉进同一个虚拟局域网，
  在本机开房的地址列表里选带「虚拟局域网」标记的那个地址（通常是 `198.18.x.x` / `198.19.x.x`）即可一起看。
- **局域网**：同一 WiFi 下直接选本机地址。

房间内支持：成员列表、延迟显示、聊天、房主切集自动同步（房主换集时客户端跟随）、播放位置漂移纠正（>1s 才纠偏，避免来回拉锯）。

## 版本

发行版按 `kazoomi-a1`、`kazoomi-a2`、`kazoomi-a3` … 递增命名，对应的应用内版本号为 `1.0.0-aN`。

| 版本 | 内容 |
| --- | --- |
| `kazoomi-a1` | 播放页侧栏新增「一起看」，接入 Syncplay（公共服务器 / 本机开房） |
| `kazoomi-a2` | 关闭上游自动更新与更新弹窗；图标换成白底 + 黑色 Z；界面可见文案统一为 kazoomi |

## 支持平台

- **Windows 10 及以上**：kazoomi 只发布 Windows x64 便携版（`kazoomi-aN-windows-x64.zip`）。
- 其余平台（Android / macOS / Linux / iOS / HarmonyOS）沿用上游 Kazumi 代码，本 fork 不再构建、也不再发布。

## 构建

```bash
flutter pub get
flutter build windows --release
```

产物：`build/windows/x64/runner/Release/kazoomi.exe`

## 致谢与许可

- 上游项目：[Predidit/Kazumi](https://github.com/Predidit/Kazumi)（GPL-3.0）
- 一起看协议与公共服务器：[Syncplay](https://syncplay.pl/)
- 本 fork 的整合与修改：deepseek

本项目遵循 GPL-3.0，详见 [LICENSE](LICENSE)。
