import 'package:dio/dio.dart';

import '../auth/token_manager.dart';

class TokenRefreshInterceptor extends Interceptor {
  TokenRefreshInterceptor({
    required this.baseUrl,
    required this.refreshEndpoint,
    required this.tokenManager,
    required this.dio,
  }) : _refreshDio = Dio(
         BaseOptions(
           baseUrl: baseUrl,
           connectTimeout: const Duration(seconds: 15),
           receiveTimeout: const Duration(seconds: 15),
         ),
       );

  static const _retryKey = 'auth_retry';

  final String baseUrl;
  final String refreshEndpoint;
  final TokenManager tokenManager;
  final Dio dio;
  final Dio _refreshDio;

  Future<String?>? _refreshFuture;

  void dispose() => _refreshDio.close();

  @override
  Future<void> onError(
    DioException err,
    ErrorInterceptorHandler handler,
  ) async {
    if (!_shouldRefresh(err)) {
      handler.next(err);
      return;
    }

    final newToken = await _getNewAccessToken(err);

    if (newToken == null) {
      handler.next(err);
      return;
    }

    try {
      final response = await _retry(err.requestOptions, newToken);

      handler.resolve(response);
    } on DioException catch (retryError) {
      handler.next(retryError);
    }
  }

  bool _shouldRefresh(DioException err) {
    final options = err.requestOptions;

    return err.response?.statusCode == 401 &&
        options.extra[_retryKey] != true &&
        options.headers['Authorization'] != null &&
        options.path != refreshEndpoint;
  }

  Future<String?> _getNewAccessToken(DioException err) {
    return _refreshFuture ??= _refreshAccessToken(err).whenComplete(() {
      _refreshFuture = null;
    });
  }

  Future<String?> _refreshAccessToken(DioException err) async {
    // Another request may have already refreshed the token while this one was in flight.
    final currentToken = await tokenManager.accessToken;
    final failedAuth = err.requestOptions.headers['Authorization'];

    if (currentToken != null &&
        currentToken.isNotEmpty &&
        failedAuth != 'Bearer $currentToken') {
      return currentToken;
    }

    final epoch = tokenManager.sessionEpoch;
    final refreshToken = await tokenManager.refreshToken;

    if (refreshToken == null || refreshToken.isEmpty) {
      await _clearSessionIfCurrent(epoch);
      return null;
    }

    try {
      final response = await _refreshDio.get<dynamic>(
        refreshEndpoint,
        options: Options(headers: {'Authorization': 'Bearer $refreshToken'}),
      );

      final data = response.data;
      final newAccess = data is Map<String, dynamic>
          ? data['accessToken']
          : null;
      final newRefresh = data is Map<String, dynamic>
          ? data['refreshToken']
          : null;

      if (newAccess is! String || newAccess.isEmpty) {
        return null;
      }

      final saved = await tokenManager.saveTokens(
        access: newAccess,
        refresh: newRefresh is String ? newRefresh : null,
        expectedEpoch: epoch,
      );

      return saved ? newAccess : null;
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      
      if (status == 401 || status == 403) {
        await _clearSessionIfCurrent(epoch);
      }
      return null;
    }
  }

  Future<void> _clearSessionIfCurrent(int epoch) async {
    if (epoch == tokenManager.sessionEpoch) {
      await tokenManager.clearSession();
    }
  }

  Future<Response<dynamic>> _retry(RequestOptions options, String newToken) {
    options.headers['Authorization'] = 'Bearer $newToken';
    options.extra[_retryKey] = true;
    return dio.fetch<dynamic>(options);
  }
}
