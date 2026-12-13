import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:kazumi/modules/danmaku/danmaku_module.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/network_exception.dart';
import 'package:kazumi/utils/http_headers.dart';

/// Bilibili season / episode / danmaku source.
///
/// Why: DanDanPlay needs build-time credentials (AppId + AppSecret) that a
/// self-built fork does not have. Bilibili's public endpoints need no key, so
/// they serve as a fallback danmaku source: search -> episodes -> cid -> xml.
///
/// Bilibili risk control answers `412` when the client has no `buvid3` cookie
/// or fires requests back to back, so this client bootstraps a cookie from the
/// main site once, paces its calls and retries a `412` after a short delay.
class BiliSeason {
  final int seasonId;
  final String title;
  final int episodeCount;

  const BiliSeason({
    required this.seasonId,
    required this.title,
    required this.episodeCount,
  });
}

class BiliEpisode {
  final int cid;
  final String title;
  final int index;

  const BiliEpisode({
    required this.cid,
    required this.title,
    required this.index,
  });
}

class BilibiliDanmakuApi {
  BilibiliDanmakuApi._();

  static const String _referer = 'https://www.bilibili.com/';
  static const String _searchApi =
      'https://api.bilibili.com/x/web-interface/search/type';
  static const String _seasonApi =
      'https://api.bilibili.com/pgc/view/web/season';
  static const String _commentHost = 'https://comment.bilibili.com';

  static String _cookie = '';
  static int _lastCallMs = 0;

  static Map<String, dynamic> _headers() {
    final headers = <String, dynamic>{
      'user-agent': getRandomUA(),
      'referer': _referer,
    };
    if (_cookie.isNotEmpty) {
      headers['cookie'] = _cookie;
    }
    return headers;
  }

  static NetworkException _wrap(Object e, String what) => NetworkException(
        type: NetworkExceptionType.connectionError,
        message: '$what: ${e is DioException ? (e.message ?? e.type.name) : e}',
        rawError: e,
      );

  /// Pulls `buvid3` / `buvid4` from the main site; without it the API answers 412.
  static Future<void> _ensureCookie() async {
    if (_cookie.isNotEmpty) {
      return;
    }
    try {
      final resp = await DioFactory.pluginDio.get(
        _referer,
        options: Options(
          headers: {
            'user-agent': getRandomUA(),
            'accept':
                'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
            'accept-language': 'zh-CN,zh;q=0.9,en;q=0.8',
          },
          responseType: ResponseType.plain,
          validateStatus: (_) => true,
          followRedirects: true,
        ),
      );
      final raw = resp.headers['set-cookie'];
      final cookies = <String>[];
      if (raw != null) {
        for (final item in raw) {
          final pair = item.split(';').first.trim();
          if (pair.startsWith('buvid3=') || pair.startsWith('buvid4=')) {
            cookies.add(pair);
          }
        }
      }
      if (cookies.isNotEmpty) {
        _cookie = cookies.join('; ');
      }
    } catch (_) {
      // A cookie is nice to have, never fatal.
    }
  }

  static Future<void> _pace() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final wait = 250 - (now - _lastCallMs);
    if (wait > 0) {
      await Future<void>.delayed(Duration(milliseconds: wait));
    }
    _lastCallMs = DateTime.now().millisecondsSinceEpoch;
  }

  /// GET with a `412` retry (risk control usually clears after a short pause).
  static Future<Response<dynamic>> _get(
    String url, {
    Map<String, dynamic>? query,
    ResponseType responseType = ResponseType.json,
  }) async {
    await _ensureCookie();
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      await _pace();
      try {
        final resp = await DioFactory.pluginDio.get(
          url,
          queryParameters: query,
          options: Options(
            headers: _headers(),
            responseType: responseType,
            validateStatus: (_) => true,
            // bangumi/pgc 接口偶发 5s+，用默认超时会直接被判失败
            connectTimeout: const Duration(seconds: 15),
            receiveTimeout: const Duration(seconds: 25),
            sendTimeout: const Duration(seconds: 15),
          ),
        );
        final status = resp.statusCode ?? 0;
        if (status == 412) {
          _cookie = '';
          await _ensureCookie();
          await Future<void>.delayed(Duration(milliseconds: 600 + attempt * 800));
          continue;
        }
        if (status < 200 || status >= 300) {
          throw DioException(
            requestOptions: resp.requestOptions,
            response: resp,
            message: 'HTTP $status',
          );
        }
        return resp;
      } on DioException catch (e) {
        lastError = e;
        await Future<void>.delayed(Duration(milliseconds: 400 + attempt * 600));
      }
    }
    throw lastError ?? 'bilibili request failed';
  }

  /// Search bangumi seasons by title. Tries the raw title first, then a
  /// punctuation-stripped variant (`孤独摇滚！` -> `孤独摇滚`).
  static Future<List<BiliSeason>> searchSeason(String keyword) async {
    final candidates = _keywordVariants(keyword);
    for (final candidate in candidates) {
      try {
        final seasons = await _searchOnce(candidate);
        if (seasons.isNotEmpty) {
          return seasons;
        }
      } on DioException catch (e) {
        throw _wrap(e, 'bilibili season search failed');
      }
    }
    return const [];
  }

  static List<String> _keywordVariants(String keyword) {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) {
      return const [];
    }
    final variants = <String>{trimmed};
    // Drop bracketed suffixes such as `孤独摇滚！Re:` / `（第2季）`.
    var stripped = trimmed.replaceAll(RegExp(r'[！!～~].*$'), '').trim();
    stripped = stripped.replaceAll(RegExp(r'[（(【\[].*?[）)】\]]'), '').trim();
    if (stripped.isNotEmpty) {
      variants.add(stripped);
    }
    return variants.toList();
  }

  static Future<List<BiliSeason>> _searchOnce(String keyword) async {
    final resp = await _get(
      _searchApi,
      query: {
        'search_type': 'media_bangumi',
        'keyword': keyword,
      },
    );
    final data = resp.data;
    if (data is! Map || data['code'] != 0) {
      return const [];
    }
    final results =
        (data['data'] is Map ? data['data']['result'] : null) as List?;
    if (results == null || results.isEmpty) {
      return const [];
    }
    return results.whereType<Map>().map((e) {
      final rawSeasonId = e['season_id'] ?? e['pgc_season_id'] ?? 0;
      return BiliSeason(
        seasonId:
            rawSeasonId is int ? rawSeasonId : int.tryParse('$rawSeasonId') ?? 0,
        title: _stripTags('${e['title'] ?? ''}'),
        episodeCount: int.tryParse('${e['ep_size'] ?? 0}') ?? 0,
      );
    }).where((e) => e.seasonId != 0).toList();
  }

  /// Fetch every episode of a season, each carrying the cid needed for danmaku.
  static Future<List<BiliEpisode>> seasonEpisodes(int seasonId) async {
    try {
      final resp = await _get(
        _seasonApi,
        query: {'season_id': seasonId},
      );
      final data = resp.data;
      if (data is! Map || data['code'] != 0) {
        return const [];
      }
      final episodes =
          (data['result'] is Map ? data['result']['episodes'] : null) as List?;
      if (episodes == null) {
        return const [];
      }
      return episodes.whereType<Map>().map((e) {
        final cid = e['cid'];
        return BiliEpisode(
          cid: cid is int ? cid : int.tryParse('$cid') ?? 0,
          title: '${e['title'] ?? ''}',
          index: int.tryParse('${e['title'] ?? 0}') ?? 0,
        );
      }).where((e) => e.cid != 0).toList();
    } on DioException catch (e) {
      throw _wrap(e, 'bilibili episode list failed');
    }
  }

  /// Pull the danmaku xml of one cid and convert it into DanmakuEntry list.
  ///
  /// `comment.bilibili.com` answers `Content-Encoding: deflate` with a **raw**
  /// deflate stream (no zlib header), which Dart's HttpClient does not undo, so
  /// the payload is fetched as bytes and inflated here.
  static Future<List<DanmakuEntry>> danmakuByCid(int cid) async {
    try {
      final resp = await _get(
        '$_commentHost/$cid.xml',
        responseType: ResponseType.bytes,
      );
      final xml = _inflateXml(resp.data);
      if (xml.isEmpty) {
        return const [];
      }
      return parseDanmakuXml(xml);
    } on DioException catch (e) {
      throw _wrap(e, 'bilibili danmaku failed');
    }
  }

  static String _inflateXml(dynamic payload) {
    List<int>? bytes;
    if (payload is List<int>) {
      bytes = payload;
    } else if (payload is String) {
      // Already decoded by the transport.
      return payload;
    }
    if (bytes == null || bytes.isEmpty) {
      return '';
    }
    try {
      if (bytes.length > 2 && bytes[0] == 0x1f && bytes[1] == 0x8b) {
        return utf8.decode(GZipCodec().decode(bytes), allowMalformed: true);
      }
      if (bytes.length > 2 && bytes[0] == 0x78) {
        return utf8.decode(ZLibCodec().decode(bytes), allowMalformed: true);
      }
      return utf8.decode(
        ZLibCodec(raw: true).decode(bytes),
        allowMalformed: true,
      );
    } catch (_) {
      // Not compressed after all.
      return utf8.decode(bytes, allowMalformed: true);
    }
  }

  static final RegExp _entryPattern =
      RegExp(r'<d p="([^"]*)">(.*?)</d>', dotAll: true);

  /// Bilibili xml entry: `p="time,mode,fontSize,color,timestamp,pool,uid,rowid"`.
  static List<DanmakuEntry> parseDanmakuXml(String xml) {
    final result = <DanmakuEntry>[];
    for (final match in _entryPattern.allMatches(xml)) {
      final parts = match.group(1)!.split(',');
      if (parts.length < 4) {
        continue;
      }
      final time = double.tryParse(parts[0]);
      final mode = int.tryParse(parts[1]) ?? 1;
      final colorValue = int.tryParse(parts[3]) ?? 0xFFFFFF;
      final message = _decodeXmlEntities(match.group(2) ?? '');
      if (time == null || message.trim().isEmpty) {
        continue;
      }
      result.add(DanmakuEntry(
        message: message,
        time: time,
        // Bilibili: 1/2/3 scroll, 4 bottom, 5 top; map onto DanDanPlay 1/4/5.
        type: mode == 4 ? 4 : (mode == 5 ? 5 : 1),
        color: Color(0xFF000000 | (colorValue & 0xFFFFFF)),
        source: '[BiliBili]',
      ));
    }
    return result;
  }

  static String _decodeXmlEntities(String value) => value
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&#39;', "'")
      .replaceAll('&apos;', "'");

  static String _stripTags(String value) =>
      value.replaceAll(RegExp(r'<[^>]*>'), '');
}
