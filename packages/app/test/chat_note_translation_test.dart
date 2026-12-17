import 'package:dsh_frp_app/models/chat_note.dart';
import 'package:dsh_frp_app/widgets/chat/chat_bubbles.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(Widget child) => MaterialApp(
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('非中文思考展开后可以翻译并切回原文', (tester) async {
    final note = ChatNote.reasoning('The assistant is checking the build output.');
    var calls = 0;
    await tester.pumpWidget(
      _host(
        NotesLine(
          notes: <ChatNote>[note],
          style: const TextStyle(fontSize: 12),
          onTranslateReasoning: (text) async {
            calls++;
            expect(text, note.expandBody);
            return '助手正在检查构建输出。';
          },
        ),
      ),
    );

    await tester.tap(find.textContaining('思考 · The assistant'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('note-translate')), findsOneWidget);
    expect(find.text('翻译'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey<String>('note-translate')));
    await tester.pumpAndSettle();
    expect(find.text('助手正在检查构建输出。'), findsOneWidget);
    expect(find.text('查看原文'), findsOneWidget);
    expect(find.text('The assistant is checking the build output.'), findsNothing);

    await tester.tap(find.text('查看原文'));
    await tester.pumpAndSettle();
    expect(find.text('The assistant is checking the build output.'), findsOneWidget);
    expect(find.text('查看译文'), findsOneWidget);
    expect(calls, 1, reason: '切回原文再切译文不应重复请求');
  });

  testWidgets('中文思考不显示翻译入口', (tester) async {
    await tester.pumpWidget(
      _host(
        NotesLine(
          notes: <ChatNote>[ChatNote.reasoning('这是一段中文思考过程。')],
          style: const TextStyle(fontSize: 12),
          onTranslateReasoning: (text) async => '不该被调用',
        ),
      ),
    );

    await tester.tap(find.textContaining('思考 · 这是一段中文思考过程'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('note-translate')), findsNothing);
    expect(find.text('翻译'), findsNothing);
  });

  testWidgets('翻译失败保留原文并可重试', (tester) async {
    var attempts = 0;
    await tester.pumpWidget(
      _host(
        NotesLine(
          notes: <ChatNote>[ChatNote.reasoning('Let me inspect the repository files.')],
          style: const TextStyle(fontSize: 12),
          onTranslateReasoning: (text) async {
            attempts++;
            if (attempts == 1) throw StateError('network down');
            return '让我检查一下仓库文件。';
          },
        ),
      ),
    );

    await tester.tap(find.textContaining('思考 · Let me inspect'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey<String>('note-translate')));
    await tester.pumpAndSettle();

    expect(find.text('翻译暂不可用，已显示原文'), findsOneWidget);
    expect(find.text('重试翻译'), findsOneWidget);
    expect(find.text('Let me inspect the repository files.'), findsOneWidget);

    await tester.tap(find.text('重试翻译'));
    await tester.pumpAndSettle();
    expect(find.text('让我检查一下仓库文件。'), findsOneWidget);
    expect(attempts, 2);
  });

  testWidgets('宿主没提供翻译回调时，非中文思考也不显示按钮', (tester) async {
    await tester.pumpWidget(
      _host(
        NotesLine(
          notes: <ChatNote>[ChatNote.reasoning('English reasoning without translator.')],
          style: const TextStyle(fontSize: 12),
        ),
      ),
    );

    await tester.tap(find.textContaining('思考 · English reasoning'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('note-translate')), findsNothing);
  });

  testWidgets('工具调用参数不显示翻译入口', (tester) async {
    final note = ChatNote.tool('bash', '{"command":"ls -la"}');
    await tester.pumpWidget(
      _host(
        NotesLine(
          notes: <ChatNote>[note],
          style: const TextStyle(fontSize: 12),
          onTranslateReasoning: (text) async => '不该出现',
        ),
      ),
    );

    await tester.tap(find.textContaining('工具调用 · bash'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey<String>('note-translate')), findsNothing);
  });
}
