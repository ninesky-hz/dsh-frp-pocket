import 'dart:convert';

import 'package:dsh_frp_app/models/cot_translation.dart';
import 'package:dsh_frp_app/models/host.dart';
import 'package:dsh_frp_app/services/dsh_api.dart';
import 'package:dsh_frp_app/services/dsh_remote.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const Host _host = Host(
  id: 'host-cot',
  name: '测试网关',
  url: 'https://gw.example.com',
  pin: '1234',
);

class _FakeApi extends DshApi {
  _FakeApi()
    : super(client: MockClient((_) async => http.Response('unused', 500)));

  @override
  Future<void> ensureAuth(Host host) async {}

  @override
  String? cookieHeaderFor(Host host) => 'frp_auth=abc; dsh-auth-x=1';
}

http.Response _ok(Object? value) => http.Response(
  jsonEncode(<String, Object?>{
    'type': 'server-response',
    'rpcId': 'echo',
    'result': <String, Object?>{'ok': true, 'value': value},
  }),
  200,
  headers: const <String, String>{'content-type': 'application/json'},
);

void main() {
  group('CotTranslation 模型', () {
    test('解析 limits 回包', () {
      final snapshot = CotTranslationSnapshot.tryParse(<String, Object?>{
        'maxTextChars': 4000,
        'preferences': <String, Object?>{'provider': 'bing', 'targetLanguage': 'auto'},
        'availableProviders': <Object?>['google', 'bing'],
      });
      expect(snapshot, isNotNull);
      expect(snapshot!.maxTextChars, 4000);
      expect(snapshot.preferences.provider, 'bing');
      expect(snapshot.preferences.targetLanguage, 'auto');
      expect(snapshot.availableProviders, <String>['google', 'bing']);
    });

    test('缺字段或上限非法时返回 null', () {
      expect(CotTranslationSnapshot.tryParse(null), isNull);
      expect(
        CotTranslationSnapshot.tryParse(<String, Object?>{
          'maxTextChars': 0,
          'preferences': <String, Object?>{'provider': 'bing', 'targetLanguage': 'zh'},
        }),
        isNull,
      );
    });

    test('isMostlyChinese 区分中英日与纯符号', () {
      expect(isMostlyChinese('这是一段中文思考'), isTrue);
      expect(isMostlyChinese('The assistant is checking the output.'), isFalse);
      expect(isMostlyChinese('こんにちは、考えています'), isFalse);
      expect(isMostlyChinese('日本語の思考です'), isFalse);
      expect(isMostlyChinese('123 + 456 = 789'), isTrue);
    });

    test('长文本按上限分片并原样拼回空白', () {
      final source = '第一段有若干字\n\n${'word ' * 30}\n\n最后一段';
      final fragments = reasoningTranslationFragments(source, 40);
      expect(fragments.length, greaterThan(1));
      for (final fragment in fragments) {
        expect(fragment.text.length, lessThanOrEqualTo(40));
      }
      final rebuilt = fragments
          .map((fragment) => '${fragment.text}${fragment.suffix}')
          .join();
      expect(rebuilt, source);
    });
  });

  group('DshRemote 思考翻译 RPC', () {
    test('limits 与 translate 的参数和返回值', () async {
      final calls = <Map<String, Object?>>[];
      final remote = DshRemote(
        host: _host,
        api: _FakeApi(),
        client: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, Object?>;
          calls.add(body);
          final method = body['method'];
          if (method == 'cotTranslation/limits') {
            return _ok(<String, Object?>{
              'maxTextChars': 4000,
              'preferences': <String, Object?>{
                'provider': 'bing',
                'targetLanguage': 'auto',
              },
              'availableProviders': <Object?>['bing'],
            });
          }
          if (method == 'cotTranslation/translate') return _ok('译文');
          return http.Response('unexpected method', 500);
        }),
      );

      final snapshot = await remote.cotTranslationLimits();
      expect(snapshot?.preferences.provider, 'bing');
      final translated = await remote.cotTranslate(
        text: 'Hello',
        provider: 'bing',
        targetLanguage: 'zh',
        sessionId: 'session-1',
      );
      expect(translated, '译文');

      expect(calls[0]['method'], 'cotTranslation/limits');
      expect((calls[0]['payload'] as Map)['args'], const <String, Object?>{});
      expect(calls[1]['method'], 'cotTranslation/translate');
      expect((calls[1]['payload'] as Map)['args'], <String, Object?>{
        'request': <String, Object?>{
          'text': 'Hello',
          'targetLanguage': 'zh',
          'provider': 'bing',
          'sessionId': 'session-1',
        },
      });
      remote.dispose();
    });

    test('宿主没开翻译时 limits 返回 null', () async {
      final remote = DshRemote(
        host: _host,
        api: _FakeApi(),
        client: MockClient(
          (_) async => http.Response(
            jsonEncode(<String, Object?>{
              'type': 'server-response',
              'rpcId': 'echo',
              'result': <String, Object?>{
                'ok': false,
                'error': <String, Object?>{
                  'code': 'method_not_found',
                  'message': 'unknown method',
                },
              },
            }),
            200,
            headers: const <String, String>{
              'content-type': 'application/json',
            },
          ),
        ),
      );
      expect(await remote.cotTranslationLimits(), isNull);
      remote.dispose();
    });
  });
}
