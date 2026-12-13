/// 会话「下一轮用哪个模型」的机器值（`provider` + `model` + 可选 `reasoningEffort`）。
///
/// `session/selectModel` 的入参、`session/list` 里
/// `projections.values.modelSelection.next/lastUsed` 都用这一形。
class ModelSelection {
  const ModelSelection({
    required this.provider,
    required this.model,
    this.reasoningEffort,
  });

  /// 容错解析：`provider` 与 `model` 都是非空字符串才算一条有效选择。
  static ModelSelection? tryParse(Object? json) {
    if (json is! Map) return null;
    final provider = _text(json['provider']);
    final model = _text(json['model']);
    if (provider == null || model == null) return null;
    return ModelSelection(
      provider: provider,
      model: model,
      reasoningEffort: _text(json['reasoningEffort']),
    );
  }

  /// 模型路由：provider 这个「线路」下的 model id。
  final String provider;

  /// provider 自己的模型 id。
  final String model;

  /// 推理强度（adapter 给的 id）；省略时跟随 provider / 部署默认。
  final String? reasoningEffort;

  /// `session/selectModel` 的 args（不含 sessionId）。
  Map<String, Object?> get args => <String, Object?>{
    'provider': provider,
    'model': model,
    if (reasoningEffort != null) 'reasoningEffort': reasoningEffort,
  };

  /// 和另一个选择是不是完全同一条（provider + model + effort 全等）。
  bool sameAs(ModelSelection? other) =>
      other != null &&
      other.provider == provider &&
      other.model == model &&
      other.reasoningEffort == reasoningEffort;

  /// 和另一个选择是不是同一条路由（provider + model）；effort 不参与。
  bool sameRouteAs(ModelSelection? other) =>
      other != null && other.provider == provider && other.model == model;
}

/// 从 JSON 里取非空字符串；取不到（不是字符串 / 空串 / 纯空白）返回 null。
String? _text(Object? value) {
  if (value is String) return value.trim().isEmpty ? null : value.trim();
  return null;
}

/// 一个模型支持的一档推理强度（`reasoning.efforts` 里的一项）。
class ReasoningEffort {
  const ReasoningEffort({required this.id, this.name, this.description});

  static ReasoningEffort? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = _text(json['id']);
    if (id == null) return null;
    return ReasoningEffort(
      id: id,
      name: _text(json['name']),
      description: _text(json['description']),
    );
  }

  static List<ReasoningEffort> parseList(Object? json) {
    if (json is! List) return const <ReasoningEffort>[];
    final out = <ReasoningEffort>[];
    for (final item in json) {
      final effort = tryParse(item);
      if (effort != null) out.add(effort);
    }
    return out;
  }

  /// 机器值：`reasoningEffort` 传的就是它。
  final String id;

  final String? name;
  final String? description;

  /// 界面标题：没配 name 就退回 id。
  String get label => name ?? id;
}

/// 目录里的一个模型。
class ModelInfo {
  const ModelInfo({
    required this.id,
    this.name,
    this.description,
    this.reasoningEfforts = const <ReasoningEffort>[],
    this.defaultEffort,
    this.badge,
  });

  static ModelInfo? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = _text(json['id']);
    if (id == null) return null;
    final reasoning = json['reasoning'] is Map
        ? (json['reasoning'] as Map)
        : const <String, Object?>{};
    final badge = json['badge'] is Map ? (json['badge'] as Map) : null;
    return ModelInfo(
      id: id,
      name: _text(json['name']),
      description: _text(json['description']),
      reasoningEfforts: ReasoningEffort.parseList(reasoning['efforts']),
      defaultEffort: _text(reasoning['defaultEffort']),
      badge: badge == null ? null : _text(badge['text']),
    );
  }

  final String id;
  final String? name;
  final String? description;
  final List<ReasoningEffort> reasoningEfforts;

  /// 这个模型「跟随默认」时实际用的那档；没配就是 null。
  final String? defaultEffort;

  /// 徽标文案（`badge.text`）；没有就是 null。
  final String? badge;

  String get label => name ?? id;

  /// 有没有可以再挑的推理强度。
  bool get hasReasoning => reasoningEfforts.isNotEmpty;
}

/// 一个 provider 路由下的模型列表（`groups` 里的一项，`id` 就是 provider id）。
class ModelGroup {
  const ModelGroup({
    required this.id,
    required this.name,
    required this.models,
  });

  static ModelGroup? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = _text(json['id']);
    final name = _text(json['name']);
    if (id == null || name == null) return null;
    final models = <ModelInfo>[];
    final rawModels = json['models'];
    if (rawModels is List) {
      for (final item in rawModels) {
        final model = ModelInfo.tryParse(item);
        if (model != null) models.add(model);
      }
    }
    return ModelGroup(id: id, name: name, models: models);
  }

  static List<ModelGroup> parseList(Object? json) {
    if (json is! List) return const <ModelGroup>[];
    final out = <ModelGroup>[];
    for (final item in json) {
      final group = tryParse(item);
      if (group != null) out.add(group);
    }
    return out;
  }

  /// provider 路由 id，`session/selectModel` 的 `provider` 传的就是它。
  final String id;

  final String name;
  final List<ModelInfo> models;

  ModelInfo? byId(String? modelId) {
    if (modelId == null) return null;
    for (final model in models) {
      if (model.id == modelId) return model;
    }
    return null;
  }
}

/// 一个拉取失败的 provider（`failures` 里的一项）。
class ModelFailure {
  const ModelFailure({required this.id, this.name, this.message});

  static ModelFailure? tryParse(Object? json) {
    if (json is! Map) return null;
    final id = _text(json['id']);
    if (id == null) return null;
    return ModelFailure(
      id: id,
      name: _text(json['name']),
      message: _text(json['message']),
    );
  }

  static List<ModelFailure> parseList(Object? json) {
    if (json is! List) return const <ModelFailure>[];
    final out = <ModelFailure>[];
    for (final item in json) {
      final failure = tryParse(item);
      if (failure != null) out.add(failure);
    }
    return out;
  }

  final String id;
  final String? name;
  final String? message;

  String get label => name ?? id;
}

/// `session/modelCatalog` 的整份回包。
class ModelCatalog {
  const ModelCatalog({
    this.defaultSelection,
    this.groups = const <ModelGroup>[],
    this.failures = const <ModelFailure>[],
  });

  const ModelCatalog.empty()
    : defaultSelection = null,
      groups = const <ModelGroup>[],
      failures = const <ModelFailure>[];

  factory ModelCatalog.fromJson(Map<String, Object?> json) => ModelCatalog(
    defaultSelection: ModelSelection.tryParse(json['default']),
    groups: ModelGroup.parseList(json['groups']),
    failures: ModelFailure.parseList(json['failures']),
  );

  /// 部署默认选择；用户没显式选过时就用它。
  final ModelSelection? defaultSelection;

  final List<ModelGroup> groups;

  /// 拉取失败的 provider；界面上列出来让用户知道为什么少了一块。
  final List<ModelFailure> failures;

  /// 空 = 这台主机没有模型选择服务，界面把入口藏起来。
  bool get isEmpty => groups.isEmpty;

  bool get isNotEmpty => groups.isNotEmpty;

  ModelGroup? groupById(String? providerId) {
    if (providerId == null) return null;
    for (final group in groups) {
      if (group.id == providerId) return group;
    }
    return null;
  }

  ModelInfo? findModel(String? providerId, String? modelId) {
    if (providerId == null || modelId == null) return null;
    return groupById(providerId)?.byId(modelId);
  }
}
