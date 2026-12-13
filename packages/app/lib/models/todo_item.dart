/// DSH 的 `todo/write` 任务清单投影。
///
/// 宿主把整个列表整表替换（last-write-wins）后落在
/// `projections.values.todos` 里，事件是 `todo/write`。它被从
/// `session/list` 摘要里排除，只能通过 `session/projections` 读，
/// 或者从 `session/follow` 快照帧里直接拿。
library;

/// 一条任务的生命周期。
enum TodoStatus {
  pending('待处理'),
  inProgress('进行中'),
  completed('已完成');

  const TodoStatus(this.label);

  /// UI 上的状态文案，与 PC 端一致。
  final String label;

  /// 容错解析状态；不认识的取值返回 null。
  static TodoStatus? tryParse(Object? value) => switch (value) {
        'pending' => TodoStatus.pending,
        'in_progress' => TodoStatus.inProgress,
        'completed' => TodoStatus.completed,
        _ => null,
      };
}

/// 任务清单里的一条。
class TodoItem {
  const TodoItem({required this.content, required this.status});

  /// 一句话任务描述。
  final String content;

  /// 生命周期状态。
  final TodoStatus status;

  bool get isDone => status == TodoStatus.completed;

  /// 容错解析单条；形状不认识返回 null。
  static TodoItem? tryParse(Object? value) {
    if (value is! Map) return null;
    final content = value['content'];
    final status = TodoStatus.tryParse(value['status']);
    if (content is! String || content.trim().isEmpty || status == null) {
      return null;
    }
    return TodoItem(content: content.trim(), status: status);
  }

  /// 解析整个列表；非法条目跳过。
  static List<TodoItem> parseList(Object? value) {
    if (value is! List) return const <TodoItem>[];
    final result = <TodoItem>[];
    for (final item in value) {
      final parsed = tryParse(item);
      if (parsed != null) result.add(parsed);
    }
    return List<TodoItem>.unmodifiable(result);
  }

  /// 头部摘要：「1 进行中 · 4 待处理」，0 段省略，与 PC 端一致。
  static String progressLabel(List<TodoItem> todos) {
    final done = todos.where((item) => item.status == TodoStatus.completed).length;
    final active =
        todos.where((item) => item.status == TodoStatus.inProgress).length;
    final pending = todos.length - done - active;
    return <String>[
      if (done > 0) '$done 已完成',
      if (active > 0) '$active 进行中',
      if (pending > 0) '$pending 待处理',
    ].join(' · ');
  }
}
