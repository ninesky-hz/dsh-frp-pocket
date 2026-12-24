import 'package:dsh_frp_app/models/host.dart';
import 'package:dsh_frp_app/services/dsh_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const Host _host = Host(
  id: 'host-rc5',
  name: 'rc.5 主机',
  url: 'https://home.dsh.example.com',
  pin: 'abcd1234',
);

String get _bigHtml => '<html>${'x' * (kHandshakeMinBodyBytes + 10)}</html>';

void main() {
  test('网关认证确认头：无 dsh-auth cookie 也能握手成功并复用登录态', () async {
    var loginHits = 0;
    var rootHits = 0;
    var apiHits = 0;
    String? lastCookie;

    final client = MockClient((request) async {
      final path = request.url.path;
      if (path == '/' && request.url.queryParameters.containsKey('pin')) {
        loginHits += 1;
        return http.Response(
          '',
          303,
          headers: const <String, String>{
            'set-cookie': 'frp_auth=token-one; Path=/; HttpOnly',
          },
        );
      }
      if (path == '/') {
        rootHits += 1;
        return http.Response(
          _bigHtml,
          200,
          headers: const <String, String>{
            'content-type': 'text/html; charset=utf-8',
            kGatewayAuthHeader: '1',
          },
        );
      }
      apiHits += 1;
      lastCookie = request.headers['cookie'];
      return http.Response(
        '{"result":{"ok":true,"value":{"items":[]}}}',
        200,
        headers: const <String, String>{
          'content-type': 'application/json; charset=utf-8',
        },
      );
    });

    final api = DshApi(client: client);
    addTearDown(api.dispose);

    await api.ensureAuth(_host);
    expect(api.isAuthenticated(_host), isTrue);
    expect(api.cookieHeaderFor(_host), 'frp_auth=token-one');
    expect(loginHits, 1);
    expect(rootHits, 1);

    expect(await api.listSessions(_host), isEmpty);
    expect(apiHits, 1);
    expect(lastCookie, 'frp_auth=token-one');

    await api.ensureAuth(_host);
    expect(rootHits, 1, reason: '已认证后 ensureAuth 应短路，不重复握手');

    api.clearAuth(_host);
    expect(api.isAuthenticated(_host), isFalse);
    await api.ensureAuth(_host);
    expect(loginHits, 2);
    expect(rootHits, 2);
  });

  test('既没有 dsh-auth cookie 也没有网关确认头：仍然报 handshake_failed', () async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path == '/' && request.url.queryParameters.containsKey('pin')) {
        return http.Response(
          '',
          303,
          headers: const <String, String>{
            'set-cookie': 'frp_auth=token-one; Path=/; HttpOnly',
          },
        );
      }
      return http.Response(
        _bigHtml,
        200,
        headers: const <String, String>{
          'content-type': 'text/html; charset=utf-8',
        },
      );
    });
    final api = DshApi(client: client);
    addTearDown(api.dispose);

    await expectLater(
      api.ensureAuth(_host),
      throwsA(
        isA<DshApiException>()
            .having((e) => e.code, 'code', 'handshake_failed')
            .having((e) => e.message, 'message', contains('缺少 dsh-auth cookie')),
      ),
    );
    expect(api.isAuthenticated(_host), isFalse);
  });

  test('握手过渡页即使带网关确认头也不算完成', () async {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path == '/' && request.url.queryParameters.containsKey('pin')) {
        return http.Response(
          '',
          303,
          headers: const <String, String>{
            'set-cookie': 'frp_auth=token-one; Path=/; HttpOnly',
          },
        );
      }
      return http.Response(
        _bigHtml,
        200,
        headers: const <String, String>{
          'content-type': 'text/html; charset=utf-8',
          kHandshakeHeader: 'transition',
          kGatewayAuthHeader: '1',
        },
      );
    });
    final api = DshApi(client: client);
    addTearDown(api.dispose);

    await expectLater(
      api.ensureAuth(_host),
      throwsA(
        isA<DshApiException>()
            .having((e) => e.code, 'code', 'handshake_failed')
            .having((e) => e.message, 'message', contains('握手未完成')),
      ),
    );
  });
}
