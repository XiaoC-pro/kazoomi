# kazoomi a3 变更

## 修复

- **搜索（番剧搜索）恢复可用**
  `BangumiClient` 改为「多线路自动回退」：首选线路失败时依次尝试 直连 → ECH → 镜像，
  并且把已经返回 401/403 的线路在本次运行内标记为不可用，不再每条请求都去撞 12 秒超时。
  - 以前：加速模式选了「镜像」，但构建时没有注入 `KAZUMI_APPID/KAZUMI_KEY`，
    镜像返回 401 → 搜索页只显示「没有找到番剧」。
  - 现在：镜像不可用会自动落到直连（走系统代理/应用内代理），搜索恢复正常。

- **弹幕失败不再静默**
  DanDanPlay 每个请求都要带 AppId + 签名，凭证在构建期通过
  `--dart-define=DANDANAPI_APPID / DANDANAPI_KEY` 注入。缺凭证时接口只会回 403，
  以前只显示「服务器异常」。现在 `DanmakuClient` 直接给出原因：
  「未配置弹幕接口凭证（构建时缺少 DANDANAPI_APPID / DANDANAPI_KEY）」，
  凭证无效/过期时提示「弹幕接口拒绝请求（凭证无效或已过期）」。

## 构建与发布改为 GitHub Actions

- 新增 `.github/workflows/windows-release.yml`：打 `kazoomi-a*` tag（或手动 Run workflow）
  即在 windows-latest 上 `flutter build windows --release`，打包便携版 zip 并发布 Release。
- 构建时可选注入：
  - `KAZUMI_APPID` / `KAZUMI_KEY`（番剧镜像凭证，来自 Kazumi 官方，没有就别开镜像）
  - `DANDANAPI_APPID` / `DANDANAPI_KEY`（弹幕凭证，DanDanPlay 开放平台申请）
  - `SIGNING_PFX_BASE64` / `SIGNING_PFX_PASSWORD`（代码签名证书，可选）
- 本机不再需要 Visual Studio Build Tools。

## 版本

- `pubspec.yaml`：`1.0.0-a2+2` → `1.0.0-a3+3`，tag 自动为 `kazoomi-a3`。
- 仅发布 Windows 版本（a3 起不再出 Android/TV/Web 包）。
