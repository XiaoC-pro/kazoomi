import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/ech_adapter.dart';
import 'package:kazumi/request/core/network_error_mapper.dart';
import 'package:kazumi/request/core/network_exception.dart';
import 'package:kazumi/services/network/bangumi_acceleration.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/utils/bangumi_mirror_credentials.dart';
import 'package:kazumi/utils/constants.dart';
import 'package:kazumi/utils/crypto.dart';

class BangumiClient {
  BangumiClient._();

  static final BangumiClient instance = BangumiClient._();

  Future<dynamic> get(
    String url, {
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    String? accessToken,
    CancelToken? cancelToken,
  }) => _request(
    'GET',
    url,
    queryParameters: queryParameters,
    requiresAuth: requiresAuth,
    accessToken: accessToken,
    cancelToken: cancelToken,
  );

  Future<dynamic> post(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool requiresAuth = false,
    CancelToken? cancelToken,
  }) => _request(
    'POST',
    url,
    data: data,
    queryParameters: queryParameters,
    requiresAuth: requiresAuth,
    cancelToken: cancelToken,
  );

  /// 本次运行内已被证伪的路由（镜像 401、直连被墙等），避免每条请求都重复撞超时。
  static final Set<BangumiAcceleration> _unusableRoutes = {};

  Future<dynamic> _request(
    String method,
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    required bool requiresAuth,
    String? accessToken,
    CancelToken? cancelToken,
  }) async {
    final uri = Uri.parse(url);
    final routes = _routeChain(uri, requiresAuth);
    if (routes.isEmpty) {
      throw NetworkException(
        type: NetworkExceptionType.connectionError,
        message: '番剧接口当前没有可用线路（直连被阻断、镜像未配置凭证）',
      );
    }

    Object? lastError;
    for (final route in routes) {
      try {
        return await _send(
          method,
          url,
          uri,
          route,
          data: data,
          queryParameters: queryParameters,
          requiresAuth: requiresAuth,
          accessToken: accessToken,
          cancelToken: cancelToken,
        );
      } on DioException catch (e) {
        final status = e.response?.statusCode;
        // 401/403 说明这条线路不认我们（镜像缺签名凭证等），本次运行不再重试
        if (status == 401 || status == 403) {
          _unusableRoutes.add(route);
        }
        final mapped = await NetworkErrorMapper.mapException(e);
        lastError = mapped;
        final clientError = status != null &&
            status >= 400 &&
            status < 500 &&
            status != 401 &&
            status != 403 &&
            status != 408 &&
            status != 429;
        // 参数/权限类错误换线路也没用，直接失败
        if (clientError) throw mapped;
      } on NetworkException catch (e) {
        lastError = e;
      }
    }

    if (lastError is NetworkException) throw lastError;
    throw NetworkException(
      type: NetworkExceptionType.unknown,
      message: '番剧接口不可用',
      rawError: lastError,
    );
  }

  Future<dynamic> _send(
    String method,
    String url,
    Uri uri,
    BangumiAcceleration route, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    required bool requiresAuth,
    String? accessToken,
    CancelToken? cancelToken,
  }) async {
    final response = await DioFactory.bangumiDio.request(
      route == BangumiAcceleration.mirror
          ? ApiEndpoints.bangumiMirrorDomain +
                uri.path +
                (uri.hasQuery ? '?${uri.query}' : '')
          : url,
      data: data,
      queryParameters: queryParameters,
      options: Options(
        method: method,
        headers: _headers(
          route: route,
          requiresAuth: requiresAuth,
          accessToken: accessToken,
          method: method,
          path: uri.path,
          data: data,
        ),
        extra: route == BangumiAcceleration.ech ? echExtra : null,
      ),
      cancelToken: cancelToken,
    );
    return response.data;
  }

  /// 首选线路后面追加备用线路：直连被墙 → 镜像 → ECH。
  List<BangumiAcceleration> _routeChain(Uri uri, bool requiresAuth) {
    final primary = _route(uri, requiresAuth);
    if (!ApiEndpoints.bangumiPublicApiHosts.contains(uri.host)) {
      return [primary];
    }

    final chain = <BangumiAcceleration>[primary];
    if (requiresAuth) {
      // 带 token 的请求只走 ECH，镜像不接受 token
      return const [BangumiAcceleration.ech];
    }
    for (final route in const [
      BangumiAcceleration.direct,
      BangumiAcceleration.ech,
      BangumiAcceleration.mirror,
    ]) {
      if (!chain.contains(route)) chain.add(route);
    }
    if (_mirrorCredentialsMissing) {
      chain.remove(BangumiAcceleration.mirror);
    }
    return chain.where((route) => !_unusableRoutes.contains(route)).toList();
  }

  bool get _mirrorCredentialsMissing =>
      bangumiMirrorCredentials['id']!.isEmpty ||
      bangumiMirrorCredentials['value']!.isEmpty;

  /// Requests carrying the access token only reach the official API over ECH.
  BangumiAcceleration _route(Uri uri, bool requiresAuth) {
    if (!ApiEndpoints.bangumiPublicApiHosts.contains(uri.host)) {
      return BangumiAcceleration.direct;
    }
    return requiresAuth ? BangumiAcceleration.ech : BangumiAcceleration.current;
  }

  Map<String, dynamic> _headers({
    required BangumiAcceleration route,
    required bool requiresAuth,
    String? accessToken,
    required String method,
    required String path,
    Object? data,
  }) {
    final headers = <String, dynamic>{...bangumiHTTPHeader};
    final token =
        (accessToken ??
                GStorage.getSetting<String>(SettingsKeys.bangumiAccessToken))
            .trim();
    if (requiresAuth && route == BangumiAcceleration.ech && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    if (route == BangumiAcceleration.mirror &&
        _isProtectedMirrorPath(method, path)) {
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final body = data == null ? '' : jsonEncode(data);
      headers['X-AppId'] = bangumiMirrorCredentials['id'];
      headers['X-Timestamp'] = timestamp;
      headers['X-Signature'] = generateBangumiMirrorSearchSignature(
        method: method,
        path: path,
        body: body,
        timestamp: timestamp,
      );
    }
    return headers;
  }

  bool _isProtectedMirrorPath(String method, String path) {
    if (method == 'POST' && path == '/v0/search/subjects') {
      return true;
    }
    if (method != 'GET') {
      return false;
    }
    return path.startsWith('/p1/subjects/') && path.endsWith('/comments') ||
        path.startsWith('/p1/episodes/') && path.endsWith('/comments') ||
        path.startsWith('/p1/characters/') && path.endsWith('/comments');
  }
}
