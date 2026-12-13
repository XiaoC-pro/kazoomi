import 'dart:math';

/// 匹配 kazoomi 的 `a1` / `a2` 预发布序号，例如 `1.0.0-a1+1` 与 `kazoomi-a2`。
int? _alphaNumber(String version) {
  final match = RegExp(r'a(\d+)').firstMatch(version);
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

bool needUpdate(String localVersion, String remoteVersion) {
  final localAlpha = _alphaNumber(localVersion);
  final remoteAlpha = _alphaNumber(remoteVersion);
  if (localAlpha != null && remoteAlpha != null) {
    // kazoomi 的版本号是 1.0.0-aN，序号越大越新。
    return remoteAlpha > localAlpha;
  }

  final localVersionList = localVersion.split('.');
  final remoteVersionList = remoteVersion.split('.');
  final maxLength = max(localVersionList.length, remoteVersionList.length);
  for (var i = 0; i < maxLength; i++) {
    final localSegment = i < localVersionList.length
        ? _numericSegment(localVersionList[i])
        : 0;
    final remoteSegment = i < remoteVersionList.length
        ? _numericSegment(remoteVersionList[i])
        : 0;
    if (remoteSegment > localSegment) {
      return true;
    } else if (remoteSegment < localSegment) {
      return false;
    }
  }
  return false;
}

/// 取版本段里的前导数字，遇到 `-`、`+` 或非数字字符即停止，避免格式异常时抛异常。
int _numericSegment(String segment) {
  final match = RegExp(r'^\d+').firstMatch(segment);
  if (match == null) return 0;
  return int.tryParse(match.group(0)!) ?? 0;
}
