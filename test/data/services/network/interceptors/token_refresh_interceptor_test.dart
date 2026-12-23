import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_app_template/src/data/services/network/auth/token_manager.dart';
import 'package:flutter_app_template/src/data/services/network/auth/token_store.dart';
import 'package:flutter_app_template/src/data/services/network/interceptors/access_token_interceptor.dart';
import 'package:flutter_app_template/src/data/services/network/interceptors/token_refresh_interceptor.dart';
import 'package:flutter_test/flutter_test.dart';

class _InMemoryTokenStore implements TokenStore {
  final Map<TokenKey, String> _values = {};

  @override
  Future<String?> read(TokenKey key) async => _values[key];

  @override
  Future<void> write(TokenKey key, String value) async {
    _values[key] = value;
  }

  @override
  Future<void> delete(TokenKey key) async {
    _values.remove(key);
  }

  @override
  Future<void> clear() async => _values.clear();
}

void main() {
  const refreshEndpoint = '/auth/refresh_token/';

  late HttpServer server;
  late String baseUrl;
  late _InMemoryTokenStore store;
  late TokenManager tokenManager;
  late Dio dio;
  late TokenRefreshInterceptor refreshInterceptor;
  late Future<void> Function(HttpRequest request) handleRequest;

  Future<void> sendJson(
    HttpRequest request,
    int statusCode,
    Map<String, dynamic> body,
  ) async {
    request.response.statusCode = statusCode;
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  Dio buildDio({bool attachAccessToken = true}) {
    final instance = Dio(
      BaseOptions(
        baseUrl: baseUrl,
        connectTimeout: const Duration(seconds: 5),
        receiveTimeout: const Duration(seconds: 5),
      ),
    );
    final interceptor = TokenRefreshInterceptor(
      baseUrl: baseUrl,
      refreshEndpoint: refreshEndpoint,
      tokenManager: tokenManager,
      dio: instance,
    );
    if (attachAccessToken) {
      instance.interceptors.add(
        AccessTokenInterceptor(tokenManager: tokenManager),
      );
    }
    instance.interceptors.add(interceptor);
    refreshInterceptor = interceptor;
    return instance;
  }

  setUp(() async {
    handleRequest = (request) => sendJson(request, 404, {'error': 'unhandled'});
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
    unawaited(
      server.forEach((request) async {
        await handleRequest(request);
      }),
    );

    store = _InMemoryTokenStore();
    tokenManager = TokenManager(store: store);
    await tokenManager.saveTokens(access: 'old-access', refresh: 'old-refresh');
    dio = buildDio();
  });

  tearDown(() async {
    refreshInterceptor.dispose();
    dio.close(force: true);
    tokenManager.dispose();
    await server.close(force: true);
  });

  test('refreshes on 401, saves top-level tokens, and retries request', () async {
    var refreshCalls = 0;
    String? refreshAuthHeader;
    String? refreshMethod;

    handleRequest = (request) async {
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      if (request.uri.path == refreshEndpoint) {
        refreshCalls++;
        refreshMethod = request.method;
        refreshAuthHeader = auth;
        await sendJson(request, 200, {
          'accessToken': 'new-access',
          'refreshToken': 'new-refresh',
        });
        return;
      }

      if (auth == 'Bearer new-access') {
        await sendJson(request, 200, {'ok': true});
        return;
      }
      await sendJson(request, 401, {'message': 'expired'});
    };

    final response = await dio.get<Map<String, dynamic>>('/protected');

    expect(response.statusCode, 200);
    expect(response.data, {'ok': true});
    expect(refreshCalls, 1);
    expect(refreshMethod, 'GET');
    expect(refreshAuthHeader, 'Bearer old-refresh');
    expect(await tokenManager.accessToken, 'new-access');
    expect(await tokenManager.refreshToken, 'new-refresh');
  });

  test('concurrent 401s trigger only one refresh call', () async {
    var refreshCalls = 0;
    var initialUnauthorizedCount = 0;
    final refreshStarted = Completer<void>();
    final allowRefreshToFinish = Completer<void>();

    handleRequest = (request) async {
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      if (request.uri.path == refreshEndpoint) {
        refreshCalls++;
        if (!refreshStarted.isCompleted) refreshStarted.complete();
        await allowRefreshToFinish.future;
        await sendJson(request, 200, {'accessToken': 'new-access'});
        return;
      }

      if (auth == 'Bearer new-access') {
        await sendJson(request, 200, {'path': request.uri.path});
        return;
      }

      initialUnauthorizedCount++;
      await sendJson(request, 401, {'message': 'expired'});
    };

    final futureA = dio.get<Map<String, dynamic>>('/a');
    final futureB = dio.get<Map<String, dynamic>>('/b');

    await refreshStarted.future;
    // Give the second 401 time to enter the interceptor and share _refreshFuture.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    allowRefreshToFinish.complete();

    final responses = await Future.wait([futureA, futureB]);

    expect(initialUnauthorizedCount, 2);
    expect(refreshCalls, 1);
    expect(responses[0].data, {'path': '/a'});
    expect(responses[1].data, {'path': '/b'});
  });

  test('staggered 401 with old token reuses already-refreshed token', () async {
    var refreshCalls = 0;
    final firstRefreshDone = Completer<void>();

    handleRequest = (request) async {
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      if (request.uri.path == refreshEndpoint) {
        refreshCalls++;
        await sendJson(request, 200, {'accessToken': 'new-access'});
        return;
      }

      if (auth == 'Bearer new-access') {
        if (request.uri.path == '/a' && !firstRefreshDone.isCompleted) {
          firstRefreshDone.complete();
        }
        await sendJson(request, 200, {'path': request.uri.path});
        return;
      }

      if (request.uri.path == '/b') {
        await firstRefreshDone.future;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await sendJson(request, 401, {'message': 'expired'});
    };

    final responses = await Future.wait([
      dio.get<Map<String, dynamic>>('/a'),
      dio.get<Map<String, dynamic>>('/b'),
    ]);

    expect(refreshCalls, 1);
    expect(responses[0].data, {'path': '/a'});
    expect(responses[1].data, {'path': '/b'});
  });

  test('retry 500 returns 500 and keeps refreshed session', () async {
    final sessionEvents = <bool>[];
    final sub = tokenManager.sessionStream.listen(sessionEvents.add);
    addTearDown(sub.cancel);

    handleRequest = (request) async {
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      if (request.uri.path == refreshEndpoint) {
        await sendJson(request, 200, {'accessToken': 'new-access'});
        return;
      }

      if (auth == 'Bearer new-access') {
        await sendJson(request, 500, {'message': 'server boom'});
        return;
      }
      await sendJson(request, 401, {'message': 'expired'});
    };

    await expectLater(
      dio.get<dynamic>('/protected'),
      throwsA(
        isA<DioException>().having((e) => e.response?.statusCode, 'status', 500),
      ),
    );

    expect(await tokenManager.accessToken, 'new-access');
    expect(await tokenManager.refreshToken, 'old-refresh');
    expect(sessionEvents, isNot(contains(false)));
  });

  test('refresh 500 keeps session intact', () async {
    handleRequest = (request) async {
      if (request.uri.path == refreshEndpoint) {
        await sendJson(request, 500, {'message': 'refresh down'});
        return;
      }
      await sendJson(request, 401, {'message': 'expired'});
    };

    await expectLater(
      dio.get<dynamic>('/protected'),
      throwsA(
        isA<DioException>().having((e) => e.response?.statusCode, 'status', 401),
      ),
    );

    expect(await tokenManager.accessToken, 'old-access');
    expect(await tokenManager.refreshToken, 'old-refresh');
  });

  test('refresh connection error keeps session intact', () async {
    handleRequest = (request) async {
      if (request.uri.path == refreshEndpoint) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        socket.destroy();
        return;
      }
      await sendJson(request, 401, {'message': 'expired'});
    };

    await expectLater(
      dio.get<dynamic>('/protected'),
      throwsA(
        isA<DioException>().having((e) => e.response?.statusCode, 'status', 401),
      ),
    );

    expect(await tokenManager.accessToken, 'old-access');
    expect(await tokenManager.refreshToken, 'old-refresh');
  });

  for (final status in [401, 403]) {
    test('refresh $status clears session and emits false', () async {
      final emitted = <bool>[];
      final sub = tokenManager.sessionStream.listen(emitted.add);
      addTearDown(sub.cancel);

      handleRequest = (request) async {
        if (request.uri.path == refreshEndpoint) {
          await sendJson(request, status, {'message': 'revoked'});
          return;
        }
        await sendJson(request, 401, {'message': 'expired'});
      };

      await expectLater(
        dio.get<dynamic>('/protected'),
        throwsA(
          isA<DioException>().having(
            (e) => e.response?.statusCode,
            'status',
            401,
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(await tokenManager.accessToken, isNull);
      expect(await tokenManager.refreshToken, isNull);
      expect(emitted, [false]);
    });
  }

  test('skips refresh without Authorization header or on refresh endpoint', () async {
    var refreshCalls = 0;
    refreshInterceptor.dispose();
    dio.close(force: true);
    dio = buildDio(attachAccessToken: false);

    handleRequest = (request) async {
      if (request.uri.path == refreshEndpoint) {
        refreshCalls++;
      }
      await sendJson(request, 401, {'message': 'unauthorized'});
    };

    await expectLater(
      dio.post<dynamic>('/auth/login'),
      throwsA(
        isA<DioException>().having((e) => e.response?.statusCode, 'status', 401),
      ),
    );
    expect(refreshCalls, 0);
    expect(await tokenManager.refreshToken, 'old-refresh');

    await expectLater(
      dio.get<dynamic>(
        refreshEndpoint,
        options: Options(headers: {'Authorization': 'Bearer old-refresh'}),
      ),
      throwsA(
        isA<DioException>().having((e) => e.response?.statusCode, 'status', 401),
      ),
    );
    expect(refreshCalls, 1); // Only the direct call itself, no recursive refresh.
    expect(await tokenManager.refreshToken, 'old-refresh');
  });

  test('stale refresh does not overwrite or clear a newer session', () async {
    final refreshStarted = Completer<void>();
    final finishRefresh = Completer<void>();

    handleRequest = (request) async {
      if (request.uri.path == refreshEndpoint) {
        refreshStarted.complete();
        await finishRefresh.future;
        await sendJson(request, 200, {'accessToken': 'stale-user1-access'});
        return;
      }
      await sendJson(request, 401, {'message': 'expired'});
    };

    final failedRequest = dio.get<dynamic>('/protected');
    await refreshStarted.future;

    await tokenManager.clearSession();
    await tokenManager.saveTokens(
      access: 'user2-access',
      refresh: 'user2-refresh',
    );
    finishRefresh.complete();

    await expectLater(
      failedRequest,
      throwsA(
        isA<DioException>().having((e) => e.response?.statusCode, 'status', 401),
      ),
    );

    expect(await tokenManager.accessToken, 'user2-access');
    expect(await tokenManager.refreshToken, 'user2-refresh');
  });

  test('retry returning 401 does not loop or clear session', () async {
    var refreshCalls = 0;

    handleRequest = (request) async {
      if (request.uri.path == refreshEndpoint) {
        refreshCalls++;
        await sendJson(request, 200, {'accessToken': 'new-access'});
        return;
      }
      await sendJson(request, 401, {'message': 'still forbidden'});
    };

    await expectLater(
      dio.get<dynamic>('/protected'),
      throwsA(
        isA<DioException>().having((e) => e.response?.statusCode, 'status', 401),
      ),
    );

    expect(refreshCalls, 1);
    expect(await tokenManager.accessToken, 'new-access');
    expect(await tokenManager.refreshToken, 'old-refresh');
  });
}
