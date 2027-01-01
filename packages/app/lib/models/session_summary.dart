import 'model_catalog.dart';

/// 会话标题缺失时的兜底文案。
const String kUntitledSession = '未命名会话';

/// 一台主机上的 DSH 会话概要（`session/list` 的列表项）。
///
/// 字段全部做容错：DSH 升级后可能少字段、改类型，列表页不能因此崩掉。
class SessionSummary {
  const SessionSummary({
    required this.sessionId,
    required this.title,
    required this.cwd,
    this.running = false,
    this.agentAvailable = false,
    this.updatedAt,
    this.tokens = 0,
    this.goalPhase,
    this.goalId,
    this.goalRevision = 0,
    this.goalObjective,
    this.goalRoundsStarted = 0,
    this.goalMaxRounds = 0,
    this.goalBlockedReason,
    this.goalBlockedCode,
    this.parentSessionId,
    this.origin,
    this.blank = false,
    this.subagentLabel,
    this.permission,
    this.agentPreset,
    this.modelSelection,
  });

  /// 容错解析：任何字段缺失或类型不符都退回默认值，不抛异常。
  factory SessionSummary.fromJson(Map<String, Object?> json) {
    final cwd = _asText(json['cwd']) ?? '';
    final values = _projectionValues(json);
    final usage = _asMap(values['tokenUsage']);
    final goalProjection = _asMap(values['goal']);
    final goal = _asMap(goalProjection['goal']);
    final modelProjection = _asMap(values['modelSelection']);
    final modelSelection =
        ModelSelection.tryParse(modelProjection['next']) ??
        ModelSelection.tryParse(modelProjection['lastUsed']);

    return SessionSummary(
      sessionId: _asText(json['sessionId']) ?? '',
      title: _asText(values['title']) ?? _titleFromCwd(cwd),
      cwd: cwd,
      running: _asBool(json['running']),
      agentAvailable: _asBool(json['agentAvailable']),
      updatedAt: _asDate(json['updatedAt']),
      tokens: _asInt(usage['uncachedInputTokens']) + _asInt(usage['outputTokens']),
      goalPhase: _asText(goal['phase']),
      goalId: _asText(goal['id']),
      goalRevision: _asInt(goal['revision']),
      goalObjective: _asText(goal['objective']),
      goalRoundsStarted: _asInt(goalProjection['roundsStarted']),
      goalMaxRounds: _asInt(goal['maxGoalRounds']),
      goalBlockedReason: _asText(_asMap(goal['blockedReason'])['message']),
      goalBlockedCode: _asText(_asMap(goal['blockedReason'])['code']),
      parentSessionId: _asText(json['parentSessionId']),
      origin: _asText(json['origin']),
      blank: _asBool(json['blank']),
      subagentLabel: _asText(_asMap(values['subagent'])['label']),
      permission: _asText(_asMap(values['permissions'])['currentValue']),
      agentPreset: _asText(values['agentPreset']),
      modelSelection: modelSelection,
    );
  }

  final String sessionId;
  final String title;

  /// 会话工作目录；Windows 路径会带反斜杠。
  final String cwd;
  final bool running;
  final bool agentAvailable;

  /// 最后更新时间；DSH 给的是毫秒时间戳，缺失时为 null。
  final DateTime? updatedAt;

  /// 计费口径的 token 数：`uncachedInputTokens + outputTokens`。
  final int tokens;

  /// goal 阶段（`active | paused | blocked | complete` 等），没有 goal 时为 null。
  final String? goalPhase;

  /// goal 的稳定 id（`projections.values.goal.goal.id`）。
  ///
  /// 恢复 / 暂停这类写操作要把 `{id, revision}` 作为 `ref` 传给宿主，宿主只认
  /// 当前这一版（乐观并发）；缺失时为 null。
  final String? goalId;

  /// goal 的当前修订号（`projections.values.goal.goal.revision`），每次持久化
  /// 变更 +1。缺失或非法时为 0。
  final int goalRevision;

  /// goal 的目标描述（`projections.values.goal.goal.objective`）。
  ///
  /// 这是「这条会话正在做什么任务」的人话版本；没有 goal 或字段缺失时为 null。
  final String? goalObjective;

  /// goal 已开始的回合数（`projections.values.goal.roundsStarted`）。
  ///
  /// 没有 goal 时为 0；仅当 [goalMaxRounds] > 0 时才有「进度」的显示意义。
  final int goalRoundsStarted;

  /// goal 允许的最大回合数（`projections.values.goal.goal.maxGoalRounds`）。
  ///
  /// 建 goal 时没设上限则为 0，此时不展示「第 X/Y 轮」。
  final int goalMaxRounds;

  /// goal 受阻原因的人话（`goal.goal.blockedReason.message`），非 blocked 时为 null。
  final String? goalBlockedReason;

  /// goal 受阻原因的机器码（`goal.goal.blockedReason.code`），例如 `idle`。
  ///
  /// 只用于程序判断；界面上展示的仍是 [goalBlockedReason]。
  final String? goalBlockedCode;

  /// 派生子会话（worker）指回父会话的 id；顶层会话为 null。
  final String? parentSessionId;

  /// 会话来源：`subagent` 表示这是某个会话派出去的 worker。
  final String? origin;

  /// 建好但一句话都没说过：列表里不该占位置。
  final bool blank;

  /// 派生时起的那句话（`projections.values.subagent.label`）。
  ///
  /// 子会话没有用户起的标题，`title` 落的是它收到的第一条指令，长到没法看；
  /// 这个 label 才是「这个 worker 是干什么的」。顶层会话为 null。
  final String? subagentLabel;

  /// 会话当前的权限预设机器值（`projections.values.permissions.currentValue`）。
  ///
  /// `read-only` / `workspace-write` / `danger-full-access` / `auto` / `custom`。
  /// 为 null 表示这台主机没装权限服务，客户端应当把权限入口藏起来，而不是
  /// 画一个点了没用的按钮。
  final String? permission;

  /// 会话当前的人格预设机器值（`projections.values.agentPreset`）。
  ///
  /// 为 null 表示这台主机没装预设服务、或部署本身不组任何预设；客户端此时
  /// 应当把人格入口藏起来。
  final String? agentPreset;

  /// 会话下一轮要用的模型选择（`projections.values.modelSelection.next` 优先，
  /// 退回 `lastUsed`；两者都没有时为 null = 跟随部署默认）。
  ///
  /// 为 null 不代表主机没装模型选择服务——一条从没显式选过模型的会话也是
  /// null。是否显示入口应以「模型目录能不能拉到」为准，而不是这个字段。
  final ModelSelection? modelSelection;

  /// 列表/状态条上该显示的名字：优先派工时起的 label。
  String get displayTitle => subagentLabel ?? title;

  /// 这条会话挂着一个 goal（任务）时才是 true，列表页据此决定要不要画任务区。
  bool get hasGoal => goalPhase != null;

  /// 任务正卡在「已受阻」：列表卡片据此给出「继续」入口。
  bool get isGoalBlocked => goalPhase == 'blocked';

  /// 有没有足够的信息去调 `goals/resume`（需要 id 与正整数修订号）。
  bool get hasGoalRef => goalId != null && goalRevision > 0;

  /// 回合预算是否已经用尽（`roundsStarted >= maxGoalRounds`）。
  ///
  /// 宿主此时会拒绝 resume，界面提前拦住，给一句人话而不是等一次失败往返。
  bool get isGoalRoundsExhausted =>
      goalMaxRounds > 0 && goalRoundsStarted >= goalMaxRounds;

  /// goal 阶段的中文标签；没有 goal 时为 null。
  ///
  /// DSH 给的是机器值（`active | paused | blocked | complete`），不认识的值原样
  /// 透传，避免 DSH 升级加了新阶段时列表里出现空标签。
  String? get goalPhaseLabel => switch (goalPhase) {
    'active' => '进行中',
    'paused' => '已暂停',
    'blocked' => '已受阻',
    'complete' => '已完成',
    final String phase => phase,
    null => null,
  };

  /// 这是被派出去的子会话（而不是用户自己开的一个）。
  bool get isSubagent => origin == 'subagent' || parentSessionId != null;

  /// 列表页是否该隐藏：子会话与空会话都不算「我的会话」。
  bool get isHidden => isSubagent || blank;

  /// 只换标题的浅拷贝：重命名成功后**就地**替换这一行，不整表重拉。
  SessionSummary withTitle(String title) => SessionSummary(
    sessionId: sessionId,
    title: title,
    cwd: cwd,
    running: running,
    agentAvailable: agentAvailable,
    updatedAt: updatedAt,
    tokens: tokens,
    goalPhase: goalPhase,
    goalId: goalId,
    goalRevision: goalRevision,
    goalObjective: goalObjective,
    goalRoundsStarted: goalRoundsStarted,
    goalMaxRounds: goalMaxRounds,
    goalBlockedReason: goalBlockedReason,
    goalBlockedCode: goalBlockedCode,
    parentSessionId: parentSessionId,
    origin: origin,
    blank: blank,
    subagentLabel: subagentLabel,
    permission: permission,
    agentPreset: agentPreset,
    modelSelection: modelSelection,
  );

  /// `projections.values` 这一层在不同 DSH 版本里可能被省略，两种都认。
  static Map<String, Object?> _projectionValues(Map<String, Object?> json) {
    final projections = _asMap(json['projections']);
    final values = projections['values'];
    if (values is Map) return _asMap(values);
    return projections;
  }

  /// cwd 的最后一段：`D:\a\b` → `b`，`/srv/app` → `app`。
  static String _titleFromCwd(String cwd) {
    final segments = cwd
        .trim()
        .split(RegExp(r'[\\/]+'))
        .where((segment) => segment.isNotEmpty)
        .toList();
    return segments.isEmpty ? kUntitledSession : segments.last;
  }

  static Map<String, Object?> _asMap(Object? value) {
    if (value is! Map) return const <String, Object?>{};
    final result = <String, Object?>{};
    value.forEach((key, item) {
      if (key is String) result[key] = item;
    });
    return result;
  }

  static String? _asText(Object? value) {
    if (value == null) return null;
    if (value is String) {
      final text = value.trim();
      return text.isEmpty ? null : text;
    }
    return value.toString();
  }

  static bool _asBool(Object? value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final lower = value.toLowerCase();
      if (lower == 'true' || lower == '1') return true;
    }
    return false;
  }

  static int _asInt(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim()) ?? 0;
    return 0;
  }

  static DateTime? _asDate(Object? value) {
    if (value is DateTime) return value;
    if (value is num) return DateTime.fromMillisecondsSinceEpoch(value.toInt());
    if (value is String) {
      final text = value.trim();
      if (text.isEmpty) return null;
      final millis = int.tryParse(text);
      if (millis != null) return DateTime.fromMillisecondsSinceEpoch(millis);
      return DateTime.tryParse(text);
    }
    return null;
  }

  @override
  String toString() => 'SessionSummary($sessionId, $title, running=$running)';
}
