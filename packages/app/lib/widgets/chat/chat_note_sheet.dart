import 'package:flutter/material.dart';

import '../../models/chat_note.dart';
import '../../models/cot_translation.dart';

/// 把展开面板里的一段文本翻译成中文；由聊天页注入（宿主没开翻译时传 null）。
typedef NoteTranslator = Future<String> Function(String text);

/// 点开「思考 / 工具调用」那行小字后弹出来的面板。
///
/// 行上只放得下一句摘要，而摘要装不下一次真实的 `ops_bash`：命令、参数、
/// 模型到底想了什么，全被 `…` 吃掉了。这里把这些原文摊开，可选中、可滚动。
///
/// 用底部面板而不是就地展开：就地展开会把整条消息顶下去，用户正在看的
/// 上下文跑掉；而且列表里每一项高度变化都要重新测一遍布局，越滚越抖。
Future<void> showChatNoteSheet(
  BuildContext context,
  ChatNote note, {
  NoteTranslator? translate,
}) {
  final theme = Theme.of(context);
  final scheme = theme.colorScheme;

  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: scheme.surface,
    builder: (sheetContext) => _ChatNoteSheet(note: note, translate: translate),
  );
}

class _ChatNoteSheet extends StatefulWidget {
  const _ChatNoteSheet({required this.note, this.translate});

  final ChatNote note;
  final NoteTranslator? translate;

  @override
  State<_ChatNoteSheet> createState() => _ChatNoteSheetState();
}

class _ChatNoteSheetState extends State<_ChatNoteSheet> {
  String? _translated;
  bool _loading = false;
  bool _failed = false;
  bool _showTranslation = false;

  bool get _canTranslate =>
      widget.note.kind == ChatNoteKind.reasoning &&
      widget.translate != null &&
      widget.note.expandBody.trim().isNotEmpty &&
      !isMostlyChinese(widget.note.expandBody);

  Future<void> _toggleTranslation() async {
    if (!_canTranslate) return;
    if (_showTranslation) {
      setState(() => _showTranslation = false);
      return;
    }
    if (_translated != null) {
      setState(() => _showTranslation = true);
      return;
    }
    if (_loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final translated = await widget.translate!(widget.note.expandBody);
      if (!mounted) return;
      setState(() {
        _translated = translated;
        _showTranslation = true;
        _loading = false;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final note = widget.note;
    final isTool = note.kind == ChatNoteKind.tool;
    final original = note.expandBody;
    final body = _showTranslation ? (_translated ?? original) : original;

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(context).size.height * 0.72,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      note.expandTitle,
                      style: theme.textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (note.count > 1)
                    Text(
                      '${note.count} 项',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  if (_canTranslate) ...<Widget>[
                    const SizedBox(width: 4),
                    if (_loading)
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 10),
                        child: SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      )
                    else
                      TextButton(
                        key: const ValueKey<String>('note-translate'),
                        onPressed: _toggleTranslation,
                        child: Text(
                          _showTranslation
                              ? '查看原文'
                              : (_translated != null
                                    ? '查看译文'
                                    : (_failed ? '重试翻译' : '翻译')),
                        ),
                      ),
                  ],
                ],
              ),
            ),
            const Divider(height: 1),
            if (_failed && !_showTranslation)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
                child: Text(
                  '翻译暂不可用，已显示原文',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.error,
                  ),
                ),
              ),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
                child: SelectableText(
                  body.isEmpty ? '（这次没有留下正文）' : body,
                  style: isTool
                      // 工具参数是 JSON，等宽字体才对得上括号。
                      ? theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                          height: 1.5,
                          color: scheme.onSurface,
                        )
                      : theme.textTheme.bodyMedium?.copyWith(height: 1.6),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
