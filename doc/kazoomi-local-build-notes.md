# kazoomi 本地 Windows 构建说明（补充 `kazumi` 上游没有覆盖的坑）

本仓库是 kazumi 的 fork，Windows 发行包在本机构建。下面的问题都是上游 CI 之外才会遇到的，
说明清楚以便任何人复现 `kazoomi-a1` 这类版本。

## 1. 工具链与目录约定

```powershell
$tc = '.\\.toolchain'
$env:APPDATA       = "$tc\appdata"
$env:LOCALAPPDATA  = "$tc\appdata\Local"
$env:PUB_CACHE     = "$tc\pub-cache"
$env:TEMP          = "$tc\tmp"; $env:TMP = "$tc\tmp"
$env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn'
$env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn'
# 需要访问 GitHub / NuGet 时再挂代理
$env:HTTP_PROXY = 'http://127.0.0.1:7890'; $env:HTTPS_PROXY = $env:HTTP_PROXY
```

Flutter 3.50.3 / Dart 3.14.3，MSVC 14.44（VS 2022 BuildTools）。

## 2. `flutter build windows` 需要符号链接权限

`Building with plugins requires symlink support`（errno 1314）说明进程没有
`SeCreateSymbolicLinkPrivilege`。两种解法：

1. 开启开发者模式（`HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock\AllowDevelopmentWithoutDevLicense=1`）后重新登录；
2. 或者用一个先 `AdjustTokenPrivileges` 再 `CreateProcess` 的包装脚本启动 flutter，子进程会继承已启用的特权。

## 3. NuGet 依赖（webview_windows 插件）

`webview_windows` 的 `windows/CMakeLists.txt` 会下载 `nuget.exe` 并执行
`nuget install Microsoft.Web.WebView2 1.0.1210.39` 与 `Microsoft.Windows.ImplementationLibrary 1.0.220914.1`。
网络受限时先把两个 `.nupkg` 解包到 `build/windows/x64/packages/<PackageId>/`，
插件脚本检测到 `build/native/*.targets` 已存在就跳过 `nuget install`：

```
build/windows/x64/packages/Microsoft.Web.WebView2/build/native/Microsoft.Web.WebView2.targets
build/windows/x64/packages/Microsoft.Windows.ImplementationLibrary/build/native/Microsoft.Windows.ImplementationLibrary.targets
```

nupkg 地址：
`https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/1.0.1210.39/microsoft.web.webview2.1.0.1210.39.nupkg`

## 4. `ech_http` 的 CA bundle 撞 MSVC C2026

`ech_http` 把 200 KB 的 `cacert.pem` 直接塞进一个 raw string literal，MSVC 单字面量上限
16,380 字节，报 `error C2026: string too big, trailing characters truncated`。
补丁把 PEM 切成 16,000 字节一段的若干 raw string，运行时 `std::string` 拼接：

- `ca_bundle.h.in` 改为 `kRoots[]` 数组 + `roots_string()`；
- `CMakeLists.txt` 里用 `string(SUBSTRING)` 循环生成 `EH_CA_CHUNKS`。

## 5. 产物

```
build/windows/x64/runner/Release/
  kazoomi.exe
  flutter_windows.dll
  data/
  *.dll
```

打包成 `kazoomi-a1-windows-x64.zip` 后按版本号（a1、a2、a3 …）发 GitHub Release。
