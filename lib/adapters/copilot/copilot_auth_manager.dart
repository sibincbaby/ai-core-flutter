import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import '../../storage/storage_backend.dart';

/// A callback function used during the GitHub device OAuth flow.
/// It provides the [verificationUri] (e.g., https://github.com/login/device)
/// and the [userCode] (e.g., ABCD-EFGH) that the user must enter.
typedef OnDeviceCodeCallback = void Function(
  String verificationUri,
  String userCode,
);

class CachedCopilotToken {
  final String token;
  final int expiresAt; // ms since epoch
  final String baseUrl;

  CachedCopilotToken({
    required this.token,
    required this.expiresAt,
    required this.baseUrl,
  });

  Map<String, dynamic> toJson() => {
        'token': token,
        'expiresAt': expiresAt,
        'baseUrl': baseUrl,
      };

  factory CachedCopilotToken.fromJson(Map<String, dynamic> json) =>
      CachedCopilotToken(
        token: json['token'] as String,
        expiresAt: json['expiresAt'] as int,
        baseUrl: json['baseUrl'] as String,
      );
}

/// Manages GitHub Device OAuth flow and Copilot token caching.
class CopilotAuthManager {
  static const String clientId = 'Iv1.b507a08c87ecfe98'; // GitHub Copilot Plugin ID
  static const String deviceCodeUrl = 'https://github.com/login/device/code';
  static const String accessTokenUrl = 'https://github.com/login/oauth/access_token';
  static const String copilotTokenUrl = 'https://api.github.com/copilot_internal/v2/token';
  static const String defaultCopilotApiBaseUrl = 'https://api.individual.githubcopilot.com';

  static const String _githubDeviceTokenKey = 'github_device_token';
  static const String _githubCopilotTokenKey = 'github_copilot_token';

  final StorageBackend storage;
  final Dio dio;

  CopilotAuthManager({
    required this.storage,
    Dio? dioClient,
  }) : dio = dioClient ?? Dio();

  /// Retrieves a valid Copilot token.
  ///
  /// If [failFast] is true, it will not initiate the device flow if authentication is missing.
  /// The [onDeviceCode] callback is required to display the instructions to the user
  /// if they need to authenticate via the browser.
  Future<CachedCopilotToken> getCopilotToken({
    bool failFast = false,
    OnDeviceCodeCallback? onDeviceCode,
  }) async {
    final cachedStr = await storage.read(_githubCopilotTokenKey);
    if (cachedStr != null) {
      try {
        final cached = CachedCopilotToken.fromJson(jsonDecode(cachedStr));
        // If perfectly valid and leaving >5 min margin
        if (cached.expiresAt - DateTime.now().millisecondsSinceEpoch > 5 * 60 * 1000) {
          return cached;
        }
      } catch (_) {
        // Invalid cache, ignore
      }
    }

    // We need to request a new one. Do we have a device token stored?
    String? githubToken;
    final githubTokenStr = await storage.read(_githubDeviceTokenKey);
    if (githubTokenStr != null) {
      try {
        githubToken = jsonDecode(githubTokenStr)['access_token'] as String;
      } catch (_) {}
    }

    if (githubToken == null) {
      if (failFast) {
        throw StateError('Not authenticated with Copilot.');
      }
      if (onDeviceCode == null) {
        throw ArgumentError(
          'onDeviceCode callback is required to initiate the device flow.',
        );
      }
      githubToken = await runGitHubDeviceFlow(onDeviceCode);
    }

    // Exchange GitHub token for Copilot token
    return await _exchangeToken(githubToken, failFast, onDeviceCode);
  }

  Future<CachedCopilotToken> _exchangeToken(
    String githubToken,
    bool failFast,
    OnDeviceCodeCallback? onDeviceCode,
  ) async {
    try {
      final res = await dio.get<Map<String, dynamic>>(
        copilotTokenUrl,
        options: Options(
          headers: {
            'Accept': 'application/json',
            'Authorization': 'Bearer $githubToken',
          },
        ),
      );

      final tokenData = res.data!;
      final token = tokenData['token'] as String;

      // Convert expires_at to ms
      dynamic expiresAtRaw = tokenData['expires_at'];
      int expiresAtMs = expiresAtRaw is int
          ? expiresAtRaw
          : int.tryParse(expiresAtRaw.toString()) ?? 0;
      if (expiresAtMs <= 10000000000) {
        expiresAtMs *= 1000;
      }

      final payload = CachedCopilotToken(
        token: token,
        expiresAt: expiresAtMs,
        baseUrl: _deriveCopilotApiBaseUrlFromToken(token) ??
            defaultCopilotApiBaseUrl,
      );

      await storage.write(
        _githubCopilotTokenKey,
        jsonEncode(payload.toJson()),
      );
      return payload;
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        // GitHub token expired or invalid. Restart device flow
        await storage.delete(_githubDeviceTokenKey);
        if (failFast) {
          throw StateError('GitHub token expired. Re-authentication required.');
        }
        if (onDeviceCode == null) {
          throw ArgumentError(
            'onDeviceCode callback is required to initiate the device flow.',
          );
        }
        final newToken = await runGitHubDeviceFlow(onDeviceCode);
        return await _exchangeToken(newToken, failFast, onDeviceCode);
      }
      throw Exception('Copilot token exchange failed: ${e.message}');
    }
  }

  /// Runs the GitHub Device Authorization Flow.
  Future<String> runGitHubDeviceFlow(OnDeviceCodeCallback onDeviceCode) async {
    final body = {
      'client_id': clientId,
      'scope': 'read:user',
    };

    final res = await dio.post<Map<String, dynamic>>(
      deviceCodeUrl,
      data: body,
      options: Options(
        headers: {
          'Accept': 'application/json',
          'Content-Type': 'application/x-www-form-urlencoded',
        },
      ),
    );

    final data = res.data!;
    final deviceCode = data['device_code'] as String;
    final userCode = data['user_code'] as String;
    final verificationUri = data['verification_uri'] as String;
    final intervalMs = (data['interval'] as int? ?? 5) * 1000;
    
    // The API normally requests a 15 min timeout, but cap it at 2 minutes 
    // to avoid excessive background polling if the user forgets.
    final apiExpiresIn = data['expires_in'] as int? ?? 900;
    final expiresIn = apiExpiresIn > 120 ? 120 : apiExpiresIn;
    final expiresAt = DateTime.now().add(Duration(seconds: expiresIn));

    // Notify the user to open the browser
    onDeviceCode(verificationUri, userCode);

    final tokenBody = {
      'client_id': clientId,
      'device_code': deviceCode,
      'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
    };

    while (DateTime.now().isBefore(expiresAt)) {
      try {
        final tokenRes = await dio.post<Map<String, dynamic>>(
          accessTokenUrl,
          data: tokenBody,
          options: Options(
            headers: {
              'Accept': 'application/json',
              'Content-Type': 'application/x-www-form-urlencoded',
            },
          ),
        );

        final tokenJson = tokenRes.data!;

        if (tokenJson.containsKey('access_token')) {
          final accessToken = tokenJson['access_token'] as String;
          await storage.write(
            _githubDeviceTokenKey,
            jsonEncode({'access_token': accessToken}),
          );
          return accessToken;
        }

        if (tokenJson['error'] == 'authorization_pending') {
          await Future.delayed(Duration(milliseconds: intervalMs));
          continue;
        }

        if (tokenJson['error'] == 'slow_down') {
          await Future.delayed(Duration(milliseconds: intervalMs + 2000));
          continue;
        }

        throw Exception('GitHub device flow error: ${tokenJson['error']}');
      } on DioException catch (_) {
        // If the app is backgrounded, Android may drop the network 
        // connection causing a "Failed host lookup" SocketException. 
        // Instead of killing the flow, just wait and retry.
        await Future.delayed(Duration(milliseconds: intervalMs));
        continue;
      }
    }

    throw TimeoutException('GitHub device code expired. Please try again.');
  }

  String? _deriveCopilotApiBaseUrlFromToken(String token) {
    final match = RegExp(r'(?:^|;)\s*proxy-ep=([^;\s]+)', caseSensitive: false)
        .firstMatch(token);
    final proxyEp = match?.group(1)?.trim();
    if (proxyEp == null || proxyEp.isEmpty) return null;

    final host = proxyEp
        .replaceAll(RegExp(r'^https?:\/\/'), '')
        .replaceFirst(RegExp(r'^proxy\.', caseSensitive: false), 'api.');
    if (host.isEmpty) return null;

    return 'https://$host';
  }

  /// Clears stored Copilot tokens and GitHub tokens, effectively logging the user out.
  Future<void> logout() async {
    await storage.delete(_githubDeviceTokenKey);
    await storage.delete(_githubCopilotTokenKey);
  }
}
