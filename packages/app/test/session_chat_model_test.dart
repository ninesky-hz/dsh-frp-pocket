import 'dart:async';

import 'package:dsh_frp_app/models/host.dart';
import 'package:dsh_frp_app/models/host_event.dart';
import 'package:dsh_frp_app/models/model_catalog.dart';
import 'package:dsh_frp_app/models/prompt_image.dart';
import 'package:dsh_frp_app/models/session_event.dart';
import 'package:dsh_frp_app/models/session_summary.dart';
import 'package:dsh_frp_app/screens/session_chat_screen.dart';
import 'package:dsh_frp_app/services/dsh_api.dart';
import 'package:dsh_frp_app/services/dsh_remote.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const Host _host = Host(
  id: 'host-model',
  name: '测试网关',
  url: 'https://gw.example.com',
  pin: '1234',
);

SessionSummary _session({ModelSelection? modelSelection}) => SessionSummary(
  sessionId: 'session-model',
  title: '模型会话',
  cwd: r'D:\Ai-Project\dsh-frp-pocket',
  modelSelection: modelSelection,
);

/// 和本机宿主一致：两个 provider 路由，`deepseek-chat` 带两档推理强度。
const ModelCatalog _catalog = ModelCatalog(
  defaultSelection: ModelSelection(
    provider: 'deepseek',
    model: 'deepseek-chat',
    reasoningEffort: 'low',
  ),
  groups: <ModelGroup>[
    ModelGroup(
      id: 'deepseek',
      name: 'DeepSeek',
      models: <ModelInfo>[
        ModelInfo(
          id: 'deepseek-chat',
          name: 'DeepSeek Chat',
          description: '通用对话',
          reasoningEfforts: <ReasoningEffort>[
            ReasoningEffort(id: 'low', name: '省流'),
            ReasoningEffort(id: 'high', name: '深度', description: '更慢但更稳'),
          ],
          defaultEffort: 'low',
        ),
        ModelInfo(id: 'deepseek-reasoner', name: 'Reasoner'),
      ],
    ),
    ModelGroup(
      id: 'anthropic',
      name: 'Anthropic',
      models: <ModelInfo>[ModelInfo(id: 'claude-sonnet', name: 'Claude Sonnet')],
    ),
  ],
);

class _ModelRemote extends DshRemote {
  _ModelRemote({this.failSwitch = false, this.catalog = _catalog})
    : super(host: _host);

  final bool failSwitch;

  /// 宿主给的模型目录；默认是上面那套，「没有模型服务」的用例换成空表。
  final ModelCatalog catalog;

  final List<ModelSelection> selects = <ModelSelection>[];
  int catalogCalls = 0;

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
  Future<ModelCatalog> modelCatalog() async {
    catalogCalls++;
    return catalog;
  }

  @override
  Future<ModelSelection> selectModel(
    String sessionId,
    ModelSelection selection,
  ) async {
    selects.add(selection);
    if (failSwitch) {
      throw const DshApiException(
        'model/locked',
        'This session already started',
      );
    }
    return selection;
  }

  Future<void> close() async {
    await states.close();
    await frames.close();
    await hostEvents.close();
  }
}

Future<_ModelRemote> _pumpChat(
  WidgetTester tester, {
  ModelSelection? modelSelection,
  bool failSwitch = false,
  ModelCatalog catalog = _catalog,
}) async {
  final remote = _ModelRemote(failSwitch: failSwitch, catalog: catalog);
  await tester.pumpWidget(
    MaterialApp(
      home: SessionChatScreen(
        host: _host,
        session: _session(modelSelection: modelSelection),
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

/// 模型入口在「更多」菜单里：先点开菜单，再点那一行。
Future<void> _openMenu(WidgetTester tester) async {
  await tester.tap(find.byTooltip('更多'));
  await tester.pumpAndSettle();
}

Future<void> _openModelSheet(WidgetTester tester) async {
  await _openMenu(tester);
  await tester.tap(find.byKey(const ValueKey<String>('model-entry')));
  await tester.pumpAndSettle();
}

Future<void> _disposeChat(WidgetTester tester, _ModelRemote remote) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
  await remote.close();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  testWidgets('会话没有模型投影、目录也拉不到：入口不出现，且不发选择', (tester) async {
    final remote = await _pumpChat(
      tester,
      catalog: const ModelCatalog.empty(),
    );
    await _openMenu(tester);
    expect(find.byKey(const ValueKey<String>('model-entry')), findsNothing);
    expect(find.text('模型'), findsNothing);
    // 进页仍拉一次目录；拉不到就保持隐藏（宿主没有模型服务）。
    expect(remote.catalogCalls, 1);
    expect(remote.selects, isEmpty);
    await _disposeChat(tester, remote);
  });

  testWidgets('目录拉到后入口自己出现，但没发过选择', (tester) async {
    final remote = await _pumpChat(tester);
    await tester.pumpAndSettle();
    await _openMenu(tester);

    expect(find.byKey(const ValueKey<String>('model-entry')), findsOneWidget);
    expect(find.textContaining('点开选择这个会话下一轮用哪个模型'), findsOneWidget);
    expect(remote.catalogCalls, 1);
    expect(remote.selects, isEmpty);
    await _disposeChat(tester, remote);
  });

  testWidgets('点开弹窗：列全部模型与 provider 分组，当前那档打勾', (tester) async {
    final remote = await _pumpChat(
      tester,
      modelSelection: const ModelSelection(
        provider: 'deepseek',
        model: 'deepseek-chat',
        reasoningEffort: 'low',
      ),
    );
    await _openModelSheet(tester);

    expect(remote.catalogCalls, 1);
    expect(
      find.byKey(const ValueKey<String>('model.deepseek.deepseek-chat')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('model.deepseek.deepseek-reasoner')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey<String>('model.anthropic.claude-sonnet')),
      findsOneWidget,
    );
    // 组头：provider 的名字。
    expect(find.text('DeepSeek'), findsOneWidget);
    expect(find.text('Anthropic'), findsOneWidget);
    await _disposeChat(tester, remote);
  });

  testWidgets('选一个没有推理强度的模型：写回一次，副标题换新', (tester) async {
    final remote = await _pumpChat(
      tester,
      modelSelection: const ModelSelection(
        provider: 'deepseek',
        model: 'deepseek-chat',
      ),
    );
    await _openModelSheet(tester);

    await tester.tap(
      find.byKey(const ValueKey<String>('model.anthropic.claude-sonnet')),
    );
    await tester.pumpAndSettle();

    expect(remote.selects, hasLength(1));
    expect(remote.selects.single.provider, 'anthropic');
    expect(remote.selects.single.model, 'claude-sonnet');
    expect(remote.selects.single.reasoningEffort, isNull);

    await _openMenu(tester);
    expect(find.text('Anthropic · Claude Sonnet'), findsOneWidget);
    await _disposeChat(tester, remote);
  });

  testWidgets('选带推理强度的模型：先挑强度，再带着 effort 写回', (tester) async {
    final remote = await _pumpChat(
      tester,
      modelSelection: const ModelSelection(
        provider: 'anthropic',
        model: 'claude-sonnet',
      ),
    );
    await _openModelSheet(tester);

    // deepseek-chat 带推理强度：点它应该先弹强度子面板，而不是直接选模型。
    await tester.tap(
      find.byKey(const ValueKey<String>('model.deepseek.deepseek-chat')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey<String>('model-effort.high')),
      findsOneWidget,
    );

    await tester.tap(find.byKey(const ValueKey<String>('model-effort.high')));
    await tester.pumpAndSettle();

    expect(remote.selects, hasLength(1));
    expect(remote.selects.single.provider, 'deepseek');
    expect(remote.selects.single.model, 'deepseek-chat');
    expect(remote.selects.single.reasoningEffort, 'high');
    await _disposeChat(tester, remote);
  });

  testWidgets('强度面板选「跟随默认」：reasoningEffort 写回为 null', (tester) async {
    final remote = await _pumpChat(
      tester,
      modelSelection: const ModelSelection(
        provider: 'anthropic',
        model: 'claude-sonnet',
      ),
    );
    await _openModelSheet(tester);

    await tester.tap(
      find.byKey(const ValueKey<String>('model.deepseek.deepseek-chat')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey<String>('model-effort.default')),
    );
    await tester.pumpAndSettle();

    expect(remote.selects, hasLength(1));
    expect(remote.selects.single.provider, 'deepseek');
    expect(remote.selects.single.model, 'deepseek-chat');
    expect(remote.selects.single.reasoningEffort, isNull);
    await _disposeChat(tester, remote);
  });

  testWidgets('写回失败：退回原值并提示宿主给的原因', (tester) async {
    final remote = await _pumpChat(
      tester,
      modelSelection: const ModelSelection(
        provider: 'deepseek',
        model: 'deepseek-chat',
      ),
      failSwitch: true,
    );
    await _openModelSheet(tester);

    await tester.tap(
      find.byKey(const ValueKey<String>('model.anthropic.claude-sonnet')),
    );
    await tester.pumpAndSettle();

    expect(remote.selects, hasLength(1));
    expect(
      find.textContaining('This session already started'),
      findsOneWidget,
    );
    await _openMenu(tester);
    expect(find.textContaining('DeepSeek · DeepSeek Chat'), findsOneWidget);
    await _disposeChat(tester, remote);
  });
}
