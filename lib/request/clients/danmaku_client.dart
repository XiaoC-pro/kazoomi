import 'package:dio/dio.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/network_error_mapper.dart';
import 'package:kazumi/request/core/network_exception.dart';
import 'package:kazumi/utils/dandan_credentials.dart';
import 'package:kazumi/utils/http_headers.dart';
import 'package:kazumi/utils/crypto.dart';

class DanmakuClient {
  DanmakuClient._();

  static final DanmakuClient instance = DanmakuClient._();

  /// DanDanPlay 要求每个请求带 AppId + 签名，凭证在构建期通过
  /// `--dart-define=DANDANAPI_APPID/DANDANAPI_KEY` 注入。缺失时接口只会回 403，
  /// 这里提前给出可读原因，避免用户以为是「弹幕坏了」。
  static bool get credentialsConfigured =>
      dandanCredentials['id']!.isNotEmpty &&
      dandanCredentials['value']!.isNotEmpty;

  Future<dynamic> get(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, dynamic> headers = const {},
    CancelToken? cancelToken,
  }) async {
    if (!credentialsConfigured) {
      throw const NetworkException(
        type: NetworkExceptionType.badResponse,
        message: '未配置弹幕接口凭证（构建时缺少 DANDANAPI_APPID / DANDANAPI_KEY），无法获取弹幕',
        statusCode: 403,
      );
    }

    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final uri = Uri.parse(url);
    final requestHeaders = <String, dynamic>{
      'user-agent': getRandomUA(),
      'referer': '',
      'X-Auth': 1,
      'X-AppId': dandanCredentials['id'],
      'X-Timestamp': timestamp,
      'X-Signature': generateDandanSignature(uri.path, timestamp),
      ...headers,
    };

    try {
      final response = await DioFactory.apiDio.get(
        url,
        queryParameters: queryParameters,
        options: Options(headers: requestHeaders),
        cancelToken: cancelToken,
      );
      return response.data;
    } on DioException catch (e) {
      final mapped = await NetworkErrorMapper.mapException(e);
      if (mapped.statusCode == 403 || mapped.statusCode == 401) {
        throw NetworkException(
          type: NetworkExceptionType.badResponse,
          message: '弹幕接口拒绝请求（凭证无效或已过期）',
          statusCode: mapped.statusCode,
          rawError: e,
        );
      }
      throw mapped;
    }
  }
}
