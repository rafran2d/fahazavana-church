import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import 'config.dart';
import 'token_store.dart';

/// Client HTTP : ajoute le jeton d'accès et le renouvelle automatiquement sur 401.
class ApiClient {
  ApiClient(this._tokens, {void Function()? onSessionExpired})
      : _onSessionExpired = onSessionExpired,
        dio = Dio(BaseOptions(
          baseUrl: AppConfig.apiUrl,
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
        )) {
    dio.interceptors.add(QueuedInterceptorsWrapper(
      onRequest: (options, handler) {
        final token = _tokens.accessToken;
        if (token != null) options.headers['Authorization'] = 'Bearer $token';
        if (kDebugMode) {
          debugPrint(
              '→ ${options.method} ${options.uri} auth=${options.headers['Authorization'] != null}');
        }
        handler.next(options);
      },
      onError: (error, handler) async {
        if (kDebugMode) {
          debugPrint(
              '← ${error.response?.statusCode} ${error.requestOptions.path} '
              'body=${error.response?.data}');
        }
        final isAuthCall = error.requestOptions.path.startsWith('/auth/');
        if (error.response?.statusCode != 401 || isAuthCall) {
          return handler.next(error);
        }

        // Un autre appel a déjà renouvelé le token : on rejoue simplement
        final sent = error.requestOptions.headers['Authorization'];
        final current = _tokens.accessToken;
        if (current != null && sent != 'Bearer $current') {
          try {
            error.requestOptions.headers['Authorization'] = 'Bearer $current';
            return handler.resolve(await dio.fetch(error.requestOptions));
          } on DioException catch (e) {
            return handler.next(e);
          }
        }

        if (await _refresh()) {
          try {
            error.requestOptions.headers['Authorization'] =
                'Bearer ${_tokens.accessToken}';
            return handler.resolve(await dio.fetch(error.requestOptions));
          } on DioException catch (e) {
            return handler.next(e);
          }
        }
         if (_tokens.accessToken == null) _onSessionExpired?.call();
        handler.next(error);
      },
    ));
  }

  final Dio dio;
  final TokenStore _tokens;
  final void Function()? _onSessionExpired;
  Future<bool>? _refreshing;

  /// Un seul refresh à la fois : les appelants simultanés attendent le même résultat.
  Future<bool> _refresh() {
    return _refreshing ??= _doRefresh().whenComplete(() => _refreshing = null);
  }

  Future<bool> _doRefresh() async {
    final refreshToken = await _tokens.readRefreshToken();
    if (refreshToken == null) return false;
    try {
      // Dio séparé : évite de repasser par l'intercepteur pendant le renouvellement
      final res = await Dio(BaseOptions(baseUrl: AppConfig.apiUrl))
          .post('/auth/refresh', data: {'refreshToken': refreshToken});
      await _tokens.save(
        accessToken: res.data['accessToken'] as String,
        refreshToken: res.data['refreshToken'] as String,
      );
      if (kDebugMode) debugPrint('REFRESH OK');
      return true;
    } on DioException catch (e) {
      if (kDebugMode) {
        debugPrint(
            'REFRESH FAILED: ${e.response?.statusCode} ${e.response?.data} type=${e.type}');
      }
      // Pas de réponse = hors connexion ou timeout : on garde les tokens
      if (e.response != null) await _tokens.clear();
      return false;
    }
  }
}

/// Message lisible à partir d'une erreur RFC 7807 renvoyée par l'API.
String apiErrorMessage(Object error) {
  if (error is DioException) {
    final detail =
        error.response?.data is Map ? error.response?.data['detail'] : null;
    if (detail is String) return detail;
    if (detail is List && detail.isNotEmpty) return detail.join('\n');
    if (error.type == DioExceptionType.connectionError) {
      return 'Serveur injoignable';
    }
  }
  return 'Une erreur est survenue';
}