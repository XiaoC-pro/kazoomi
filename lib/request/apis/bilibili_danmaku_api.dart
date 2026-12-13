import 'dart:convert';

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

  static Map<String, dynamic> _headers() => {
        'user-agent': getRandomUA(),
        'referer': _referer,
        'origin': 'https://www.bilibili.com',
      };

  static NetworkException _wrap(Object e, String what) => NetworkException(
        type: NetworkExceptionType.connectionError,
        message: '$what: ${e is DioException ? (e.message ?? e.type.name) : e}',
        rawError: e,
      );

  /// Search bangumi seasons by title.
  static Future<List<BiliSeason>> searchSeason(String keyword) async {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) {
      return const [];
    }
    try {
      final resp = await DioFactory.pluginDio.get(
        _searchApi,
        queryParameters: {
          'search_type': 'media_bangumi',
          'keyword': trimmed,
        },
        options: Options(headers: _headers()),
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
          seasonId: rawSeasonId is int
              ? rawSeasonId
              : int.tryParse('$rawSeasonId') ?? 0,
          title: _stripTags('${e['title'] ?? ''}'),
          episodeCount: int.tryParse('${e['ep_size'] ?? 0}') ?? 0,
        );
      }).where((e) => e.seasonId != 0).toList();
    } on DioException catch (e) {
      throw _wrap(e, 'bilibili season search failed');
    }
  }

  /// Fetch every episode of a season, each carrying the cid needed for danmaku.
  static Future<List<BiliEpisode>> seasonEpisodes(int seasonId) async {
    try {
      final resp = await DioFactory.pluginDio.get(
        _seasonApi,
        queryParameters: {'season_id': seasonId},
        options: Options(headers: _headers()),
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
  static Future<List<DanmakuEntry>> danmakuByCid(int cid) async {
    try {
      final resp = await DioFactory.pluginDio.get(
        '$_commentHost/$cid.xml',
        options: Options(
          headers: _headers(),
          responseType: ResponseType.plain,
        ),
      );
      final xml = resp.data;
      if (xml is! String || xml.isEmpty) {
        return const [];
      }
      return parseDanmakuXml(xml);
    } on DioException catch (e) {
      throw _wrap(e, 'bilibili danmaku failed');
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
