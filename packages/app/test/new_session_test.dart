import 'dart:async';

import 'package:dsh_frp_app/models/host.dart';
import 'package:dsh_frp_app/models/host_dir.dart';
import 'package:dsh_frp_app/models/host_event.dart';
import 'package:dsh_frp_app/models/session_event.dart';
import 'package:dsh_frp_app/models/session_summary.dart';
import 'package:dsh_frp_app/models/workspace_view_state.dart';
import 'package:dsh_frp_app/screens/host_sessions_screen.dart';
import 'package:dsh_frp_app/screens/session_chat_screen.dart';
import 'package:dsh_frp_app/services/dsh_api.dart';
import 'package:dsh_frp_app/services/dsh_remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const Host _host = Host(
  id: 'host-1',
  name: '测试网关',
  url: 'https://gw.example.com',
  pin: '1234',
);

class _FakeApi extends DshApi {
  _FakeApi(this.sessions)
    : super(client: MockClient((_) async => http.Response('unused', 500)));

  final List<SessionSummary> sessions;

  @override
  Future<void> ensureAuth(Host host) async {}

  @override
  Future<List<SessionSummary>> listSessions(Host host) async => sessions;

  /// 「浏览」用的假目录树：家目录 `D:\Ai-Project` 里只有一个 `demo`。
  @override
  Future<HostDirListing> listHostDir(
    Host host,
    String path, {
    bool showHidden = false,
  }) async {
    const home = r'D:\Ai-Project';
    final target = path.trim().isEmpty ? home : path;
    final atHome = target == home;
    return HostDirListing.fromJson(<String, Object?>{
      'ok': true,
      'path': target,
      'parent': atHome ? r'D:\' : home,
      'home': home,
      'roots': <Object?>[
        <String, Object?>{'name': 'D:', 'path': r'D:\'},
      ],
      'entries': atHome
          ? <Object?>[
              <String, Object?>{
                'name': 'demo',
                'path': r'D:\Ai-Project\demo',
                'dir': true,
                'hidden': false,
              },
            ]
          : const <Object?>[],
      'truncated': false,
    });
  }
}

/// 记录 `session/create` 与 `workspace/create` 的入参；工作区流由测试手动推帧，
/// 其余流保持空。
class _FakeRemote extends DshRemote {
  _FakeRemote({this.createError, this.ensureError}) : super(host: _host);

  final Object? createError;

  /// 非空时 `ensureWorkspace` 抛它，用来验证「登记失败不挡住新建」。
  final Object? ensureError;

  final List<Map<String, Object?>> creates = <Map<String, Object?>>[];
  final List<String> ensures = <String>[];
  final StreamController<DshStreamFrame> workspaces =
      StreamController<DshStreamFrame>.broadcast();

  @override
  Future<String?> ensureWorkspace(String cwd) async {
    ensures.add(cwd);
    final error = ensureError;
    if (error != null) throw error;
    return 'ws-ensured';
  }

  @override
  Stream<DshStreamFrame> followWorkspaces() => workspaces.stream;

  @override
  Stream<DshStreamFrame> followSession(String sessionId, {int? maxMessages}) =>
      const Stream<DshStreamFrame>.empty();

  @override
  Stream<DshHostEvent> followEvents() => const Stream<DshHostEvent>.empty();

  @override
  Future<SessionHistory> page(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int maxMessages = 20,
  }) async => const SessionHistory(
    cursor: 0,
    records: <SessionLogEvent>[],
    hasMore: false,
  );

  @override
  Future<String> createSession({
    String? cwd,
    String? workspaceId,
    String? agentPreset,
  }) async {
    creates.add(<String, Object?>{
      'cwd': cwd,
      'workspaceId': workspaceId,
      'agentPreset': agentPreset,
    });
    final error = createError;
    if (error != null) throw error;
    return 'session-new';
  }
}

SessionSummary _existing() => SessionSummary(
  sessionId: 'session-1',
  title: '已有会话',
  cwd: r'D:\Ai-Project\dsh-frp-pocket',
  updatedAt: DateTime.now().subtract(const Duration(minutes: 2)),
);

/// 一个只有一个工作区的 baseline 帧，让弹窗里有得选。
DshStreamFrame _workspaceBaseline() {
  final frame = WorkspaceFrame.tryParse(<String, Object?>{
    'type': 'baseline',
    'items': <Object?>[
      <String, Object?>{
        'workspaceId': 'ws-1',
        'title': 'dsh-frp-pocket',
        'path': r'D:\Ai-Project\dsh-frp-pocket',
        'sessionIds': <Object?>['session-1'],
      },
    ],
  });
  return DshStreamFrame(
    kind: DshFrameKind.workspaceBaseline,
    workspaceFrame: frame,
  );
}

Future<void> _pump(
  WidgetTester tester,
  _FakeRemote remote, {
  List<SessionSummary>? sessions,
}) async {
  final api = _FakeApi(sessions ?? <SessionSummary>[_existing()]);
  addTearDown(api.dispose);
  addTearDown(remote.workspaces.close);
  await tester.pumpWidget(
    MaterialApp(home: HostSessionsScreen(host: _host, api: api, remote: remote)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('右上角是「新建会话」，不再有「完整面板」', (tester) async {
    final remote = _FakeRemote();
    await _pump(tester, remote);

    expect(find.byKey(const ValueKey<String>('new-session')), findsOneWidget);
    expect(find.text('完整面板'), findsNothing);
  });

  testWidgets('选工作区新建：只发 workspaceId，建完直接进会话页', (tester) async {
    final remote = _FakeRemote();
    await _pump(tester, remote);
    remote.workspaces.add(_workspaceBaseline());
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey<String>('new-session')));
    await tester.pumpAndSettle();
    expect(find.text('在哪开新会话？'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('new-session.ws-1')));
    await tester.pumpAndSettle();

    expect(remote.creates, hasLength(1));
    expect(remote.creates.single['workspaceId'], 'ws-1');
    expect(
      remote.creates.single['cwd'],
      isNull,
      reason: '挂了工作区就不要再传 cwd，否则「用哪个目录」有两个来源',
    );
    expect(find.byType(SessionChatScreen), findsOneWidget);
  });

  testWidgets('其他目录新建：先把路径登记成工作区，再用 workspaceId 建会话', (tester) async {
    final remote = _FakeRemote();
    await _pump(tester, remote);

    await tester.tap(find.byKey(const ValueKey<String>('new-session')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('new-session.other')));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byKey(const ValueKey<String>('new-session.path')),
      r'D:\Ai-Project\demo',
    );
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    expect(
      remote.ensures,
      <String>[r'D:\Ai-Project\demo'],
      reason: '手选目录要先登记成工作区，否则这条会话不属于任何组',
    );
    expect(remote.creates, hasLength(1));
    expect(remote.creates.single['workspaceId'], 'ws-ensured');
    expect(
      remote.creates.single['cwd'],
      isNull,
      reason: '已经有工作区了就别再传 cwd，两个来源会打架',
    );
    expect(find.byType(SessionChatScreen), findsOneWidget);
  });

  testWidgets('登记工作区失败：退回只带 cwd 建会话，不挡住新建', (tester) async {
    final remote = _FakeRemote(
      ensureError: const DshApiException('workspace/invalid-path', '目录不存在'),
    );
    await _pump(tester, remote);

    await tester.tap(find.byKey(const ValueKey<String>('new-session')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('new-session.other')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('new-session.path')),
      r'D:\Ai-Project\demo',
    );
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    expect(remote.ensures, hasLength(1));
    expect(remote.creates.single['workspaceId'], isNull);
    expect(remote.creates.single['cwd'], r'D:\Ai-Project\demo');
    expect(find.byType(SessionChatScreen), findsOneWidget);
  });

  testWidgets('「其他目录」可以浏览宿主目录，选完回填路径再建会话', (tester) async {
    final remote = _FakeRemote();
    await _pump(tester, remote);

    await tester.tap(find.byKey(const ValueKey<String>('new-session')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('new-session.other')));
    await tester.pumpAndSettle();

    // 弹窗里的「浏览」推开宿主目录页。
    await tester.tap(find.byKey(const ValueKey<String>('new-session.browse')));
    await tester.pumpAndSettle();
    expect(find.text('选择目录'), findsOneWidget);
    expect(find.text(r'D:\Ai-Project'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey<String>('dir-picker.entry.demo')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('dir-picker.confirm')));
    await tester.pumpAndSettle();

    // 回到输入框：路径已经填上，点「创建」用这条 cwd。
    final field = tester.widget<TextField>(
      find.byKey(const ValueKey<String>('new-session.path')),
    );
    expect(field.controller?.text, r'D:\Ai-Project\demo');

    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    expect(remote.ensures, <String>[r'D:\Ai-Project\demo']);
    expect(remote.creates, hasLength(1));
    expect(remote.creates.single['workspaceId'], 'ws-ensured');
    expect(remote.creates.single['cwd'], isNull);
  });

  testWidgets('失败时留在列表页并提示，不推进会话页', (tester) async {    final remote = _FakeRemote(
      createError: const DshApiException('session/denied', '不允许在这里开会话'),
    );
    await _pump(tester, remote);

    await tester.tap(find.byKey(const ValueKey<String>('new-session')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('new-session.other')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey<String>('new-session.path')),
      r'D:\nope',
    );
    await tester.tap(find.text('创建'));
    await tester.pumpAndSettle();

    expect(find.byType(SessionChatScreen), findsNothing);
    expect(find.textContaining('session/denied'), findsOneWidget);
  });

  testWidgets('取消选择不发请求', (tester) async {
    final remote = _FakeRemote();
    await _pump(tester, remote);

    await tester.tap(find.byKey(const ValueKey<String>('new-session')));
    await tester.pumpAndSettle();
    // 点上方遮罩关掉弹窗。
    await tester.tapAt(const Offset(200, 60));
    await tester.pumpAndSettle();

    expect(remote.creates, isEmpty);
    expect(find.byType(SessionChatScreen), findsNothing);
  });

  testWidgets('会话页 ⋯ 菜单不再有「完整面板」，但保留复制会话 ID', (tester) async {
    final remote = _FakeRemote();
    addTearDown(remote.workspaces.close);
    await tester.pumpWidget(
      MaterialApp(
        home: SessionChatScreen(
          host: _host,
          session: _existing(),
          remote: remote,
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();

    expect(find.text('复制会话 ID'), findsOneWidget);
    expect(find.text('完整面板'), findsNothing);
  });
}
