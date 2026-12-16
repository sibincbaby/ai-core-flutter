import 'dart:io';
import 'package:ai_core/ai_core_base.dart';

// A simple file-based storage backend for testing without Flutter
class FileStorageBackend implements StorageBackend {
  final Map<String, String> _data = {};

  @override
  Future<String?> read(String key) async => _data[key];

  @override
  Future<void> write(String key, String value) async => _data[key] = value;

  @override
  Future<void> delete(String key) async => _data.remove(key);

  @override
  Future<bool> containsKey(String key) async => _data.containsKey(key);

  @override
  Future<Map<String, String>> readAll() async => Map.from(_data);

  @override
  Future<void> deleteAll() async => _data.clear();
}

Future<void> main() async {
  final registry = AIProviderRegistry();
  final storage = FileStorageBackend();
  final authManager = CopilotAuthManager(storage: storage);

  registry.register(
    CopilotAdapter(
      config: const AIProviderConfig(
        id: 'copilot',
        providerType: AIProviderType.copilot,
        apiKey: 'token-handled-by-auth-manager',
      ),
      authManager: authManager,
    ),
  );

  final client = AIClient(registry: registry);

  print('=== Copilot Generation ===');
  try {
    final response = await client.generate(
      AIRequest(
        model: 'copilot-chat',
        messages: [AIMessage.user('Hello from AI Core Flutter via Copilot!')],
        extra: {
          'onDeviceCode': (String uri, String code) {
            print('\n=== GitHub Device Flow ===');
            print('1. Open: $uri');
            print('2. Enter code: $code');
            print('Waiting for authorization...\n');
          }
        }
      ),
      providerId: 'copilot'
    );
    print('Response: ${response.text}');
  } catch (e, stack) {
    print('Failed: $e');
    if (e is AIException) {
      print('Raw error: ${e.rawError}');
      print('Cause: ${e.cause}');
    }
    print(stack);
  }
}
