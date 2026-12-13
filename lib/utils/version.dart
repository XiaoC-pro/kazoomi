import 'dart:math';

/// Maps kazoomi pre-release tags (`a1`, `a2`, ... then `b1`, `b2`, ...) so that
/// `1.0.0-b1+5` is considered newer than `1.0.0-a4+4`.
int? _alphaNumber(String version) {
  final match = RegExp(r'(?:^|[-+.])([a-z])(\d+)').firstMatch(version);
  if (match == null) return null;
  final letter = match.group(1)!.codeUnitAt(0) - 96; // a=1, b=2, ...
  final number = int.tryParse(match.group(2)!) ?? 0;
  return letter * 1000 + number;
}

bool needUpdate(String localVersion, String remoteVersion) {
  final localAlpha = _alphaNumber(localVersion);
  final remoteAlpha = _alphaNumber(remoteVersion);
  if (localAlpha != null && remoteAlpha != null) {
    // kazoomi versions look like 1.0.0-aN; the bigger N is the newer build.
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

/// Takes the leading digits of one version segment and stops at `-`, `+` or
/// any non digit, so an unexpected format never throws.
int _numericSegment(String segment) {
  final match = RegExp(r'^\d+').firstMatch(segment);
  if (match == null) return 0;
  return int.tryParse(match.group(0)!) ?? 0;
}
