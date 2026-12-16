import 'package:dio/dio.dart';

import '../../core/ai_provider_adapter.dart';
import '../../core/retry_interceptor.dart';
import '../../models/ai_embedding.dart';
import '../../models/ai_model.dart';
import '../../models/ai_provider_config.dart';
import '../../models/ai_request.dart';
import '../../models/ai_response.dart';
import '../../models/ai_stream_chunk.dart';
import '../openai_compatible_mixin.dart';
import 'copilot_auth_manager.dart';

/// GitHub Copilot API adapter.
///
/// GitHub Copilot exposes an OpenAI-compatible Completions API internally.
/// This adapter uses [OpenAICompatibleMixin] for wire-protocol compatibility,
/// combined with [CopilotAuthManager] to handle token fetches and device flow.
class CopilotAdapter
    with OpenAICompatibleMixin
    implements AIProviderAdapter {
  @override
  final AIProviderConfig config;

  final CopilotAuthManager authManager;
  final Dio _dio;

  /// Optional retry configuration for automatic retry with backoff.
  final RetryConfig? retryConfig;

  CopilotAdapter({
    required this.config,
    required this.authManager,
    Dio? dio,
    this.retryConfig,
  }) : _dio = dio ?? Dio() {
    _configureDio();
  }

  void _configureDio() {
    // We don't set a static baseUrl or Authorization header because
    // Copilot tokens can expire and the base URL can change.
    // We'll set these dynamically per request.
    _dio.options.headers = {
      'Content-Type': 'application/json',
      'Copilot-Integration-Id': 'vscode-chat',
      'Editor-Plugin-Version': 'copilot-chat/0.17.1',
      'Editor-Version': 'vscode/1.92.2',
      ...?config.extraHeaders,
    };
    _dio.options.connectTimeout = const Duration(seconds: 30);
    _dio.options.receiveTimeout = const Duration(seconds: 60);

    if (retryConfig != null) {
      _dio.interceptors.add(RetryInterceptor(dio: _dio, config: retryConfig!));
    }
  }

  @override
  String get providerId => config.id;

  /// Lazily fetches a fresh copy of the Copilot token and returns request options.
  Future<Options> _resolveRequestOptions({
    ResponseType? responseType,
    OnDeviceCodeCallback? onDeviceCode,
  }) async {
    final tokenData = await authManager.getCopilotToken(
      onDeviceCode: onDeviceCode,
    );
    
    return Options(
      headers: {
        'Authorization': 'Bearer ${tokenData.token}',
        'Copilot-Integration-Id': 'vscode-chat',
        'Editor-Plugin-Version': 'copilot-chat/0.17.1',
        'Editor-Version': 'vscode/1.92.2',
        'User-Agent': 'GithubCopilot/1.222.0',
      },
      responseType: responseType,
    );
  }

  /// Helper to get the base URL dynamically.
  Future<String> _getBaseUrl({OnDeviceCodeCallback? onDeviceCode}) async {
    final tokenData = await authManager.getCopilotToken(
      onDeviceCode: onDeviceCode,
    );
    return tokenData.baseUrl;
  }

  @override
  Future<AIResponse> generate(AIRequest request) async {
    try {
      final onDeviceCode = request.extra?['onDeviceCode'] as OnDeviceCodeCallback?;
      final baseUrl = await _getBaseUrl(onDeviceCode: onDeviceCode);
      final options = await _resolveRequestOptions(onDeviceCode: onDeviceCode);
      
      final body = buildOpenAIRequestBody(request, streamOverride: false);
      body.remove('onDeviceCode');
      final response = await _dio.post<Map<String, dynamic>>(
        '$baseUrl/chat/completions',
        data: body,
        options: options,
      );
      return parseOpenAIResponse(response.data!);
    } on DioException catch (e) {
      throw handleDioError(e);
    }
  }

  @override
  Stream<AIStreamChunk> stream(AIRequest request) async* {
    try {
      final onDeviceCode = request.extra?['onDeviceCode'] as OnDeviceCodeCallback?;
      final baseUrl = await _getBaseUrl(onDeviceCode: onDeviceCode);
      final options = await _resolveRequestOptions(
        responseType: ResponseType.stream,
        onDeviceCode: onDeviceCode,
      );

      final body = buildOpenAIRequestBody(request, streamOverride: true);
      body.remove('onDeviceCode');
      final response = await _dio.post<ResponseBody>(
        '$baseUrl/chat/completions',
        data: body,
        options: options,
      );

      yield* parseOpenAIStream(response.data!.stream);
    } on DioException catch (e) {
      throw handleDioError(e);
    }
  }

  @override
  Future<AIEmbeddingResponse> embed(AIEmbeddingRequest request) {
    throw UnimplementedError('Copilot does not support the embeddings API directly');
  }

  @override
  Future<List<AIModel>> fetchModels() async {
    try {
      final baseUrl = await _getBaseUrl();
      final options = await _resolveRequestOptions();

      final response = await _dio.get<Map<String, dynamic>>(
        '$baseUrl/models',
        options: options,
      );

      final data = response.data?['data'] as List?;
      if (data == null) return [];

      return data.map((modelData) {
        final id = modelData['id'] as String;
        return AIModel(
          id: id,
          providerId: providerId,
          displayName: modelData['name'] as String? ?? id,
          capabilities: const AIModelCapabilities(
            supportsText: true,
            supportsToolCalling: true, // Assuming Copilot models generally support basic tools
            supportsJsonMode: false,
          ),
        );
      }).toList()
        ..sort((a, b) => a.id.compareTo(b.id));
    } on DioException catch (e) {
      throw handleDioError(e);
    }
  }

  @override
  void dispose() {
    _dio.close();
  }
}
