// Bangumi mirror API credentials for the search signature flow.
// Release/PR CI injects them via --dart-define=KAZUMI_APPID / KAZUMI_KEY.
//
// 自建构建没有 CI secret 时，回退到从上游发行版（Predidit/Kazumi 2.4.9）快照里
// 恢复出来的镜像凭证：镜像侧只校验 AppId+签名，这两个值就是上游客户端内置的那一套。
// 需要换用自己的凭证时，仍可用 --dart-define 覆盖。
const String _envId = String.fromEnvironment('KAZUMI_APPID');
const String _envValue = String.fromEnvironment('KAZUMI_KEY');

const String _fallbackId = 'kazumi-hh47hcih6xfodp50';
const String _fallbackValue = 'smbDNZlpgnd2GbGWcqBzfuM9xGc7abaTLobuMQOI043spQOf';

const Map<String, String> bangumiMirrorCredentials = {
  'id': _envId == '' ? _fallbackId : _envId,
  'value': _envValue == '' ? _fallbackValue : _envValue,
};
