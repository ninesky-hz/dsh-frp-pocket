import 'dart:convert';

import 'package:dsh_frp_app/models/host.dart';
import 'package:dsh_frp_app/models/session_summary.dart';
import 'package:dsh_frp_app/screens/host_sessions_screen.dart';
import 'package:dsh_frp_app/services/dsh_api.dart';
import 'package:dsh_frp_app/services/dsh_remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const Host _host = Host(
  id: 'host-test',
  name: '家里',
  url: 'https://gw.example.com',
  pin: 'TESTPIN0001',
);

class _FakeApi extends DshApi {
  _FakeApi(this.sessions)
    : super(client: MockClient((_) async => http.Response('unused', 500)));

  final List<SessionSummary> sessions;
  int calls = 0;

  @override
  Future<void> ensureAuth(Host host) async {}

  @override
  Future<List<SessionSummary>> listSessions(Host host) async {
    calls += 1;
    return sessions;
  }
}

/// 记录 `goals/resume` 调用的假 remote；可指定抛什么错。
class _FakeRemote extends DshRemote {
  _FakeRemote({this.error}) : super(host: _host);

  final Object? error;
  final List<Map<String, Object?>> requests = <Map<String, Object?>>[];

  @override
  Stream<DshStreamFrame> followWorkspaces() =>
      const Stream<DshStreamFrame>.empty();

  @override
  Stream<DshStreamFrame> followSession(String sessionId, {int? maxMessages}) {
    return const Stream<DshStreamFrame>.empty();
  }

  @override
  Future<Map<String, Object?>> resumeGoal(
    String sessionId, {
    required String goalId,
    required int revision,
  }) async {
    requests.add(<String, Object?>{
      'sessionId': sessionId,
      'goalId': goalId,
      'revision': revision,
    });
    final err = error;
    if (err != null) throw err;
    return <String, Object?>{
      'id': goalId,
      'revision': revision + 1,
      'phase': 'active',
      'objective': '把会话列表改成原生接口',
      'roundsStarted': 4,
      'createdAt': 0,
      'updatedAt': 0,
      'activation': 'armed',
      'maxGoalRounds': 10,
    };
  }
}

SessionSummary _goalSession({
  String phase = 'blocked',
  String? blockedCode = 'awaiting_input',
  int roundsStarted = 4,
  int maxRounds = 10,
  String? goalId = 'goal-1',
  int revision = 3,
}) {
  return SessionSummary(
    sessionId: 'session-1',
    title: 'FRP随机域名与设置页修复',
    cwd: r'D:\Ai-Project\dsh-frp-pocket',
    running: true,
    agentAvailable: true,
    updatedAt: DateTime.now().subtract(const Duration(minutes: 1)),
    tokens: 961333,
    goalPhase: phase,
    goalObjective: '把会话列表改成原生接口',
    goalRoundsStarted: roundsStarted,
    goalMaxRounds: maxRounds,
    goalBlockedReason: phase == 'blocked' ? '等待用户回答 questions.jsonl' : null,
    goalId: goalId,
    goalRevision: revision,
    goalBlockedCode: blockedCode,
  );
}

Future<void> _pump(
  WidgetTester tester, {
  required List<SessionSummary> sessions,
  required _FakeRemote remote,
  required _FakeApi api,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: HostSessionsScreen(
        host: _host,
        api: api,
        remote: remote,
        pollInterval: Duration.zero,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
}

void main() {
  testWidgets('受阻的 goal 卡片上有「继续」按钮，点了带 id+revision 调 goals/resume', (
    tester,
  ) async {
    final api = _FakeApi(<SessionSummary>[_goalSession()]);
    final remote = _FakeRemote();
    addTearDown(api.dispose);

    await _pump(tester, sessions: <SessionSummary>[_goalSession()], remote: remote, api: api);

    final button = find.byKey(const ValueKey<String>('goal-resume.session-1'));
    expect(button, findsOneWidget);
    expect(find.text('继续'), findsOneWidget);

    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(remote.requests, <Map<String, Object?>>[
      <String, Object?>{
        'sessionId': 'session-1',
        'goalId': 'goal-1',
        'revision': 3,
      },
    ]);
    expect(find.text('已继续任务'), findsOneWidget);
  });

  testWidgets('非受阻（active）的 goal 与没有 goal 的会话不显示「继续」', (tester) async {
    final api = _FakeApi(<SessionSummary>[_goalSession(phase: 'active', blockedCode: null)]);
    final remote = _FakeRemote();
    addTearDown(api.dispose);

    await _pump(
      tester,
      sessions: <SessionSummary>[
        _goalSession(phase: 'active', blockedCode: null),
        SessionSummary(
          sessionId: 'session-2',
          title: '另一个会话',
          cwd: '/srv/app',
          running: false,
          agentAvailable: true,
          updatedAt: DateTime.now(),
          tokens: 0,
        ),
      ],
      remote: remote,
      api: api,
    );

    expect(find.byKey(const ValueKey<String>('goal-resume.session-1')), findsNothing);
    expect(find.text('继续'), findsNothing);
  });

  testWidgets('回合用尽时点「继续」只提示，不打 goals/resume', (tester) async {
    final api = _FakeApi(<SessionSummary>[_goalSession(roundsStarted: 10, maxRounds: 10)]);
    final remote = _FakeRemote();
    addTearDown(api.dispose);

    await _pump(
      tester,
      sessions: <SessionSummary>[_goalSession(roundsStarted: 10, maxRounds: 10)],
      remote: remote,
      api: api,
    );

    await tester.tap(find.byKey(const ValueKey<String>('goal-resume.session-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(remote.requests, isEmpty);
    expect(find.textContaining('回合已用完'), findsOneWidget);
  });

  testWidgets('GOAL_STALE_REVISION 时提示刷新并重拉一次列表', (tester) async {
    final api = _FakeApi(<SessionSummary>[_goalSession()]);
    final remote = _FakeRemote(
      error: const DshApiException('GOAL_STALE_REVISION', 'stale'),
    );
    addTearDown(api.dispose);

    await _pump(tester, sessions: <SessionSummary>[_goalSession()], remote: remote, api: api);
    expect(api.calls, 1);

    await tester.tap(find.byKey(const ValueKey<String>('goal-resume.session-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(remote.requests, hasLength(1));
    expect(find.textContaining('请再点一次「继续」'), findsOneWidget);
    expect(api.calls, 2);
  });

  testWidgets('GOAL_AGENT_NOT_LIVE 时提示先在电脑端打开该会话', (tester) async {
    final api = _FakeApi(<SessionSummary>[_goalSession()]);
    final remote = _FakeRemote(
      error: const DshApiException('GOAL_AGENT_NOT_LIVE', 'no live agent'),
    );
    addTearDown(api.dispose);

    await _pump(tester, sessions: <SessionSummary>[_goalSession()], remote: remote, api: api);

    await tester.tap(find.byKey(const ValueKey<String>('goal-resume.session-1')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    expect(find.textContaining('先在电脑端打开'), findsOneWidget);
  });

  test('resumeGoal 发 goals/resume：args 是 {agentId, ref:{id, revision}}', () async {
    http.Request? sent;
    final api = _AuthApi();
    final remote = DshRemote(
      host: _host,
      api: api,
      client: MockClient((request) async {
        sent = request;
        return http.Response(
          jsonEncode(<String, Object?>{
            'type': 'server-response',
            'rpcId': 'echo',
            'result': <String, Object?>{
              'ok': true,
              'value': <String, Object?>{
                'id': 'goal-1',
                'revision': 4,
                'phase': 'active',
                'objective': '把会话列表改成原生接口',
                'roundsStarted': 4,
                'createdAt': 0,
                'updatedAt': 0,
                'activation': 'armed',
                'maxGoalRounds': 10,
              },
            },
          }),
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(() {
      remote.dispose();
      api.dispose();
    });

    final view = await remote.resumeGoal(
      'session-1',
      goalId: 'goal-1',
      revision: 3,
    );

    expect(view['phase'], 'active');
    expect(view['revision'], 4);
    final body = jsonDecode(sent!.body) as Map<String, Object?>;
    expect(body['method'], 'goals/resume');
    expect(
      (body['payload'] as Map<String, Object?>)['args'],
      <String, Object?>{
        'agentId': 'session-1',
        'ref': <String, Object?>{'id': 'goal-1', 'revision': 3},
      },
    );
  });
}

/// 只做「握手成功 + cookie 固定」的假 api：RPC 单测不打真网络。
class _AuthApi extends DshApi {
  _AuthApi()
    : super(client: MockClient((_) async => http.Response('unused', 500)));

  @override
  Future<void> ensureAuth(Host host) async {}

  @override
  String? cookieHeaderFor(Host host) => 'frp_auth=abc';
}
