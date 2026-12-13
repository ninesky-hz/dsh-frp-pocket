import 'dart:async';

import 'package:dsh_frp_app/models/host.dart';
import 'package:dsh_frp_app/models/host_event.dart';
import 'package:dsh_frp_app/models/prompt_image.dart';
import 'package:dsh_frp_app/models/session_event.dart';
import 'package:dsh_frp_app/models/session_summary.dart';
import 'package:dsh_frp_app/models/todo_item.dart';
import 'package:dsh_frp_app/screens/session_chat_screen.dart';
import 'package:dsh_frp_app/services/dsh_remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const Host _host = Host(
  id: 'host-todo',
  name: '测试网关',
  url: 'https://gw.example.com',
  pin: '1234',
);

SessionSummary _session() => const SessionSummary(
  sessionId: 'session-todo',
  title: '任务会话',
  cwd: r'D:\Ai-Project\dsh-frp-pocket',
);

const List<TodoItem> _plan = <TodoItem>[
  TodoItem(content: '读宿主的 todos 投影', status: TodoStatus.completed),
  TodoItem(content: '解析 session/projections', status: TodoStatus.inProgress),
  TodoItem(content: '接 follow 快照', status: TodoStatus.pending),
  TodoItem(content: '接 todo/write 事件', status: TodoStatus.pending),
  TodoItem(content: '写 widget 用例', status: TodoStatus.pending),
  TodoItem(content: '跑全量测试', status: TodoStatus.pending),
];

class _TodoRemote extends DshRemote {
  _TodoRemote({this.todos = const <TodoItem>[]}) : super(host: _host);

  final List<TodoItem> todos;
  int todoCalls = 0;

  final StreamController<DshStreamFrame> frames =
      StreamController<DshStreamFrame>.broadcast();
  final StreamController<DshHostEvent> hostEvents =
      StreamController<DshHostEvent>.broadcast();
  final StreamController<DshLinkState> states =
      StreamController<DshLinkState>.broadcast();

  @override
  DshLinkState get linkState => DshLinkState.online;

  @override
  Stream<DshLinkState> get linkStates => states.stream;

  @override
  void reconnectNow() {}

  @override
  Stream<DshStreamFrame> followSession(String sessionId, {int? maxMessages}) =>
      frames.stream;

  @override
  Stream<DshHostEvent> followEvents() => hostEvents.stream;

  @override
  Future<SessionHistory> page(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int maxMessages = 20,
  }) async => const SessionHistory(
    cursor: 1,
    records: <SessionLogEvent>[],
    hasMore: false,
  );

  @override
  Future<String> prompt(
    String sessionId,
    String text, {
    String? requestId,
    List<PromptImage> images = const <PromptImage>[],
  }) async => requestId ?? 'req-1';

  @override
  Future<void> cancel(String sessionId) async {}

  @override
  Future<List<SessionSummary>> childSessions(String parentSessionId) async =>
      const <SessionSummary>[];

  @override
  Future<List<TodoItem>> todosOf(String sessionId) async {
    todoCalls++;
    return todos;
  }

  Future<void> close() async {
    await states.close();
    await frames.close();
    await hostEvents.close();
  }
}

Future<_TodoRemote> _pumpChat(
  WidgetTester tester, {
  List<TodoItem> todos = const <TodoItem>[],
}) async {
  final remote = _TodoRemote(todos: todos);
  await tester.pumpWidget(
    MaterialApp(
      home: SessionChatScreen(
        host: _host,
        session: _session(),
        remote: remote,
        snapshotTimeout: Duration.zero,
      ),
    ),
  );
  remote.frames.add(
    const DshStreamFrame(kind: DshFrameKind.snapshot, asOfSeq: 1),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 16));
  return remote;
}

Future<void> _disposeChat(WidgetTester tester, _TodoRemote remote) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
  await remote.close();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('会话没有任务清单：整块不出现', (tester) async {
    final remote = await _pumpChat(tester);
    expect(find.byKey(const ValueKey<String>('todo-panel')), findsNothing);
    expect(remote.todoCalls, 1);
    await _disposeChat(tester, remote);
  });

  testWidgets('有任务清单：渲染摘要，默认收起看不到条目', (tester) async {
    final remote = await _pumpChat(tester, todos: _plan);
    expect(find.byKey(const ValueKey<String>('todo-panel')), findsOneWidget);
    expect(find.text('任务'), findsOneWidget);
    expect(find.text('1 已完成 · 1 进行中 · 4 待处理'), findsOneWidget);
    // 默认收起：具体条目还没渲染。
    expect(find.text('读宿主的 todos 投影'), findsNothing);
    await _disposeChat(tester, remote);
  });

  testWidgets('点开任务条：展开后看得到每一条', (tester) async {
    final remote = await _pumpChat(tester, todos: _plan);
    await tester.tap(find.byKey(const ValueKey<String>('todo-panel-header')));
    await tester.pumpAndSettle();
    expect(find.text('读宿主的 todos 投影'), findsOneWidget);
    expect(find.text('解析 session/projections'), findsOneWidget);
    expect(find.text('跑全量测试'), findsOneWidget);
    await _disposeChat(tester, remote);
  });

  testWidgets('todo/write 事件整表替换任务清单', (tester) async {
    final remote = await _pumpChat(tester, todos: _plan);
    expect(find.text('1 已完成 · 1 进行中 · 4 待处理'), findsOneWidget);
    remote.frames.add(
      DshStreamFrame(
        kind: DshFrameKind.event,
        event: SessionLogEvent(
          type: 'todo/write',
          seq: 8,
          data: const <String, Object?>{
            'todos': <Object?>[
              <String, Object?>{'content': '只剩一步', 'status': 'in_progress'},
            ],
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('1 进行中'), findsOneWidget);
    expect(find.text('只剩一步'), findsNothing); // 仍收起
    await _disposeChat(tester, remote);
  });
}
