import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show VoidCallback, debugPrint, kIsWeb;
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/agent_preset_option.dart';
import '../models/cot_translation.dart';
import '../models/dsh_queue.dart';
import '../models/dsh_skill.dart';
import '../models/host.dart';
import '../models/model_catalog.dart';
import '../models/host_event.dart';
import '../models/permission_option.dart';
import '../models/prompt_image.dart';
import '../models/session_event.dart';
import '../models/session_summary.dart';
import '../models/todo_item.dart';
import '../models/workspace_view_state.dart';
import '../utils/ids.dart';
import 'dsh_api.dart';
import 'image_cache.dart';

/// 流式通道端点：所有 follow 都走这一条 WebSocket 多路复用连接。
const String kRemoteMuxPath = '/api/remote.mux';

/// 断线重连退避的上限。
const Duration kMaxReconnectDelay = Duration(seconds: 30);

/// 连续失败多少次之后把链路判成「已断开」（仍会继续在后台重试）。
const int kLinkFailureLimit = 3;

/// `$events` 常驻连接对外可见的链路状态。
///
/// 只描述「App 到宿主的这条 WebSocket 还能不能收到帧」：`online` 表示这一代
/// 连接已经收到 ready，其余三态都意味着界面上的数据可能已经停止更新。
enum DshLinkState {
  /// 正在建立第一条连接（或用户刚点了「重试」）。
  connecting,

  /// 已收到 ready，链路可用。
  online,

  /// 连接掉了，还在退避重连，尚未到失败上限。
  reconnecting,

  /// 连续失败达到 [kLinkFailureLimit]：判定为断开，等用户手动重试或后台成功。
  offline,
}

/// 一条流式帧的归类。
enum DshFrameKind {
  /// `session/follow` 首帧：header + 快照；`cursor`/`asOfSeq` 是历史分页的起点。
  snapshot,

  /// 一条 durable 事件（与 `session/events` / 旧版 `session/page` 里的记录同形）。
  event,

  /// 流式增量，只用于「正在输入」指示，不做渲染。
  delta,

  /// `assistant-stream`：逐字流式输出，带 `frame`（start/chunk/end）。
  assistantStream,

  /// `workspace/follow` 首帧：工作区列表。
  workspaceBaseline,

  /// `workspace/follow` 增量帧，[DshStreamFrame.workspaceFrame] 给出具体动作。
  workspacePatch,

  /// 服务端错误帧。
  error,

  /// 服务端关流帧。
  closed,

  /// 没见过的形状：打 debugPrint，不抛异常。
  unknown,
}

/// 流式通道上的一帧。
class DshStreamFrame {
  const DshStreamFrame({
    required this.kind,
    this.asOfSeq,
    this.event,
    this.deltaText,
    this.errorCode,
    this.errorMessage,
    this.workspaceItems = const <Map<String, Object?>>[],
    this.workspaceFrame,
    this.assistantFrame,
    this.raw = const <String, Object?>{},
  });

  final DshFrameKind kind;

  /// snapshot 的 `cursor`（DSH 0.4.0-rc.1+），旧宿主退回 `projections.asOfSeq`：
  /// 历史分页的 `throughSeq` 起点。
  final int? asOfSeq;
  final SessionLogEvent? event;

  /// 增量文本（可能为空，只当「有输出」的信号用）。
  final String? deltaText;
  final String? errorCode;
  final String? errorMessage;

  /// `workspace/follow` baseline 里的 sessions/workspaces 条目（原样保留）。
  final List<Map<String, Object?>> workspaceItems;

  /// `workspace/follow` 增量帧的动作（baseline/upsert/remove/order/archived/pinned）。
  final WorkspaceFrame? workspaceFrame;

  /// `assistant-stream` 的 `frame`（start/chunk/end），原样保留字段。
  final Map<String, Object?>? assistantFrame;

  /// 原始 value，形状没认出来时打日志用。
  final Map<String, Object?> raw;

  @override
  String toString() => 'DshStreamFrame(${kind.name})';
}

/// 把一帧 WebSocket JSON 归类。所有形状未知的情况都收敛成 [DshFrameKind.unknown]。
///
/// 规则（真机抓包 + 防御式兜底）：
/// - `type: error` / `type: closed` 是通道级控制帧；
/// - `value.type == snapshot` 是会话快照，`value.type == baseline` 是工作区首帧；
/// - `value.type == assistant-stream` 是逐字流式帧（`value.frame` 带 start/chunk/end）；
/// - `value.type` 命中 upsert/remove/order/archived/pinned 的是工作区增量；
/// - `value.event` 或平铺的 `type/seq/data` 当 durable 事件；
/// - 带 `chunk` / `delta` / `index` 的当流式增量；
/// - 其余忽略。
DshStreamFrame decodeDshStreamFrame(Object? raw) {
  final frame = asObjectMap(raw);
  if (frame.isEmpty) {
    return const DshStreamFrame(kind: DshFrameKind.unknown);
  }

  final envelope = asText(frame['type']);
  if (envelope == 'error') {
    final error = asObjectMap(frame['error']);
    return DshStreamFrame(
      kind: DshFrameKind.error,
      errorCode: asText(error['code']) ?? 'stream_error',
      errorMessage: asText(error['message']) ?? '流式通道返回错误',
      raw: frame,
    );
  }
  if (envelope == 'closed' || envelope == 'close') {
    return DshStreamFrame(
      kind: DshFrameKind.closed,
      errorMessage: asText(frame['reason']),
      raw: frame,
    );
  }
  if (envelope != 'item') {
    return DshStreamFrame(kind: DshFrameKind.unknown, raw: frame);
  }

  final value = asObjectMap(frame['value']);
  final valueType = asText(value['type']);

  if (valueType == 'snapshot') {
    final projections = asObjectMap(value['projections']);
    return DshStreamFrame(
      kind: DshFrameKind.snapshot,
      // rc.1 把快照游标提到顶层 `cursor`；旧宿主只有 projections.asOfSeq。
      asOfSeq: asInt(value['cursor']) ?? asInt(projections['asOfSeq']),
      raw: value,
    );
  }
  // assistant 逐字流式：`{type:'assistant-stream', frame:{type:'start'|'chunk'|'end'}}`。
  if (valueType == 'assistant-stream') {
    final assistantFrame = asObjectMap(value['frame']);
    if (assistantFrame.isEmpty) {
      return DshStreamFrame(kind: DshFrameKind.unknown, raw: value);
    }
    return DshStreamFrame(
      kind: DshFrameKind.assistantStream,
      assistantFrame: assistantFrame,
      raw: value,
    );
  }

  if (valueType == 'baseline') {
    final inner = asObjectMap(value['value']);
    final items = inner['items'];
    return DshStreamFrame(
      kind: DshFrameKind.workspaceBaseline,
      workspaceItems: items is List
          ? List<Map<String, Object?>>.unmodifiable(items.map(asObjectMap))
          : const <Map<String, Object?>>[],
      workspaceFrame: WorkspaceFrame.tryParse(value),
      raw: value,
    );
  }

  // workspace 增量：六种帧各有强类型动作，调用方按帧增量应用，绝不整表重拉。
  final workspaceFrame = WorkspaceFrame.tryParse(value);
  if (workspaceFrame != null) {
    return DshStreamFrame(
      kind: DshFrameKind.workspacePatch,
      workspaceFrame: workspaceFrame,
      raw: value,
    );
  }

  final nested = asObjectMap(value['event']);
  if (nested.isNotEmpty) {
    final logEvent = SessionLogEvent.tryParse(nested);
    if (logEvent != null) {
      return DshStreamFrame(
        kind: DshFrameKind.event,
        event: logEvent,
        raw: value,
      );
    }
  }

  final flatEvent = SessionLogEvent.tryParse(value);
  if (flatEvent != null &&
      (value.containsKey('seq') || value.containsKey('data'))) {
    return DshStreamFrame(
      kind: DshFrameKind.event,
      event: flatEvent,
      raw: value,
    );
  }

  if (value.containsKey('chunk') ||
      value.containsKey('delta') ||
      value.containsKey('index')) {
    return DshStreamFrame(
      kind: DshFrameKind.delta,
      deltaText: _deltaText(value),
      raw: value,
    );
  }

  if (valueType == 'patch' || value.containsKey('patch')) {
    // 认不出具体动作的老式 patch：只标记「有变化」，不当成要整表重拉的理由。
    return DshStreamFrame(kind: DshFrameKind.workspacePatch, raw: value);
  }

  debugPrint('DshRemote: 未识别的流式帧 ${_preview(value)}');
  return DshStreamFrame(kind: DshFrameKind.unknown, raw: value);
}

/// WebSocket 的最小测试缝：测试只关心「收发字节 + 关闭」，不需要完整的
/// `WebSocketChannel`（那会逼测试去依赖它的传递包 `stream_channel`）。
abstract interface class DshSocket {
  Stream<dynamic> get stream;
  void add(String data);
  Future<void> close();
}

/// 建 WebSocket 的注入点：测试里换掉它就不会真的连网络。
typedef DshWebSocketConnector =
    DshSocket Function(Uri uri, Map<String, String> headers);

/// DSH 原生接口的传输层：HTTP 一元调用 + WebSocket 流。
///
/// 和 [DshApi] 分工：cookie 握手仍归 [DshApi]，这里只借它的 jar
/// （[DshApi.cookieHeaderFor]），自己负责 POST `/api/<method>` 与 `remote.mux`。
class DshRemote {
  DshRemote({
    required this.host,
    DshApi? api,
    http.Client? client,
    DshWebSocketConnector? connector,
    ImageCacheStore? imageCache,
    this.timeout = const Duration(seconds: 20),
    this.staleRetryDelay = const Duration(milliseconds: 300),
  }) : imageCache = imageCache ?? DiskImageCache.instance,
       _api = api ?? DshApi(),
       _ownsApi = api == null,
       _client = client ?? http.Client(),
       _ownsClient = client == null,
       _connector = connector ?? _connectWebSocket;

  final Host host;

  /// 图片磁盘缓存。默认 [DiskImageCache.instance]；测试注入 [NoopImageCache]。
  ///
  /// 内存里那 40 张是「同一帧里反复要图」的挡板，磁盘这份才是跨进程/跨次
  /// 进入会话的。先查磁盘再打 RPC：命中一次就省一次网络往返。
  final ImageCacheStore imageCache;

  /// 请求超时（连接 + 读完响应体各一次）。
  final Duration timeout;

  /// `$events/result` 遇到「那一代连接已失效」时的重试间隔。
  final Duration staleRetryDelay;

  final DshApi _api;
  final bool _ownsApi;
  final http.Client _client;
  final bool _ownsClient;
  final DshWebSocketConnector _connector;

  /// 当前这一代 `$events` 连接的 clientId；断线重连后由 ready 帧覆盖。
  String? _hostClientId;

  /// 给测试与排查用的只读视图：答复时用的就是这一代。
  String? get hostClientId => _hostClientId;

  /// 这台主机上的会话全表（含子会话）。
  ///
  /// 子会话（`origin == 'subagent'`）**不能**单独 `session/page`——宿主会回
  /// `session/agent-busy: subagent Sessions require their durable parent address`，
  /// 只留 `subagents/prompt`、`subagents/interruptByParent` 两个写口。所以
  /// 「子智能体在做什么」只能从这张表拿：每一条都带 `running`、`updatedAt`
  /// 和 `projections.tokenUsage`（已解析进 [SessionSummary.tokens]）。
  Future<List<SessionSummary>> listSessions() => _api.listSessions(host);

  /// 这个会话派出去的子会话，最近更新的排在前面。
  Future<List<SessionSummary>> childSessions(String parentSessionId) async {
    final all = await listSessions();
    final children = all
        .where((session) => session.parentSessionId == parentSessionId)
        .toList();
    children.sort((a, b) {
      final left = a.updatedAt?.millisecondsSinceEpoch ?? 0;
      final right = b.updatedAt?.millisecondsSinceEpoch ?? 0;
      return right.compareTo(left);
    });
    return children;
  }

  final Set<_MuxConnection<dynamic>> _connections =
      <_MuxConnection<dynamic>>{};

  // ------------------------------------------------------------ 图片附件

  /// 已取回的图片字节，key 是 `attachmentId`。
  ///
  /// 聊天页会随列表重建反复要同一张图（滚动、流式增量都会触发 build），
  /// 每次重发 RPC 既慢又费流量，所以在进程内留一份。条数上限 [kImageCacheLimit]
  /// 用「插入顺序删最旧」压住，避免长时间浏览会话把内存吃穿。
  final Map<String, Uint8List> _imageCache = <String, Uint8List>{};

  /// 同一张图正在取：并发的 build 共用同一个 Future，不会同时打两次 RPC。
  final Map<String, Future<Uint8List>> _imagePending =
      <String, Future<Uint8List>>{};

  /// 进程内图片缓存条数上限。
  static const int kImageCacheLimit = 40;

  /// 这份内存缓存对应的世代号，见 [imageCacheEpoch]。
  int _imageEpoch = 0;

  // ------------------------------------------------------------ 链路状态

  /// `$events` 常驻连接当前的状态；还没开始连之前就是 [DshLinkState.offline]。
  DshLinkState _linkState = DshLinkState.offline;

  /// 连续失败次数：每一次失败的连接尝试加一，收到 ready 清零。
  int _linkFailures = 0;

  /// 跟踪链路状态的那一代连接（`$events`）。新的连接会顶掉旧的，旧连接之后
  /// 的回调一律失效，避免「切页面/回前台」时两条连接互相覆盖状态。
  _MuxConnection<dynamic>? _linkConnection;
  int _linkGeneration = 0;

  final StreamController<DshLinkState> _linkStates =
      StreamController<DshLinkState>.broadcast();

  /// 当前链路状态（不订阅流也能读到）。
  DshLinkState get linkState => _linkState;

  /// 链路状态变化流：broadcast，只在值真的变化时推送一条。
  Stream<DshLinkState> get linkStates => _linkStates.stream;

  /// 用户点「重试」：取消当前退避、把退避与失败计数清零，立刻再连一次。
  ///
  /// 失败计数也清零，是因为这是用户明确开启的新一轮：否则点完重试仍然停在
  /// 「已断开」，按钮就等于没用了。
  void reconnectNow() {
    if (_linkStates.isClosed) return;
    _linkFailures = 0;
    _linkConnection?.reconnectNow();
  }

  /// 只在值变化时推送；控制器关掉之后一律丢弃（dispose 后仍在飞的连接回调）。
  void _setLinkState(DshLinkState next) {
    if (_linkStates.isClosed || _linkState == next) return;
    _linkState = next;
    _linkStates.add(next);
  }

  // ------------------------------------------------------------ 一元调用

  /// 统一 HTTP unary 调用：body 固定是 `client-request` 信封，`args` 原样塞进
  /// `payload.args`。业务失败（HTTP 200 + `result.ok:false`）抛
  /// [DshApiException]，code 直接用服务端给的那个。
  Future<T> call<T>(String method, Map<String, Object?> args) async {
    await _api.ensureAuth(host);
    try {
      return await _callOnce<T>(method, args);
    } on DshApiException catch (error) {
      if (error.statusCode != 401) rethrow;
      // cookie 过期：清 jar 重新握手，再用同一个 rpcId-less 信封重试一次。
      _api.clearAuth(host);
      await _api.ensureAuth(host);
      return _callOnce<T>(method, args);
    }
  }

  /// 拉一页历史。`throughSeq` 是手上最新的 seq；`beforeSeq` 用于往上翻更早的页。
  ///
  /// DSH 0.4.0-rc.1 起历史读口改名为 `session/events`；旧宿主仍只有
  /// `session/page`，所以新口返回「接口不存在」时回退旧口。
  Future<SessionHistory> page(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int maxMessages = 20,
  }) async {
    final request = <String, Object?>{
      'address': <String, Object?>{'kind': 'session', 'sessionId': sessionId},
      'throughSeq': throughSeq,
      'maxMessages': maxMessages,
      'beforeSeq': ?beforeSeq,
    };
    final args = <String, Object?>{'request': request};
    Map<String, Object?> value;
    try {
      value = await call<Map<String, Object?>>('session/events', args);
    } on DshApiException catch (error) {
      if (!_looksLikeMissingEndpoint(error)) rethrow;
      value = await call<Map<String, Object?>>('session/page', args);
    }
    return SessionHistory.fromJson(value);
  }

  /// 这个会话可见的、允许人手动触发的技能表。
  ///
  /// 只有元数据（名字 + 说明），技能正文由宿主在收到 `/名字` 时注入——这里
  /// 拉它纯粹是为了输入框补全。失败时返回空表：补全挂掉不该拦住发消息。
  Future<List<DshSkill>> listSkills(String sessionId) async {
    try {
      final Map<String, Object?> value = await call<Map<String, Object?>>(
        'skills/list',
        <String, Object?>{
          'request': <String, Object?>{'sessionId': sessionId},
        },
      );
      return DshSkill.parseList(value['skills']);
    } on Object {
      return const <DshSkill>[];
    }
  }

  /// 这台主机上可选的权限预设（`permissionPresets/catalog`，无参数）。
  ///
  /// 宿主没装权限服务时这个 RPC 会失败，或者 `options` 为空——两种情况都返回
  /// 空表，让界面把入口藏起来。[defaultPreset] 是新会话的默认值。
  Future<PermissionCatalog> permissionCatalog() async {
    try {
      final Map<String, Object?> value = await call<Map<String, Object?>>(
        'permissionPresets/catalog',
        const <String, Object?>{},
      );
      return PermissionCatalog.fromJson(value);
    } on Object {
      return const PermissionCatalog.empty();
    }
  }

  /// 这个会话当前的权限预设；拿不到就是 null。
  ///
  /// 权限是三个旋钮（`permission/preset`、`sandbox/mode`、`approval/policy`）
  /// 折出来的投影值，只在 `session/list` 里以
  /// `projections.values.permissions.currentValue` 出现，没有单独读口。
  Future<String?> permissionOf(String sessionId) async {
    try {
      for (final session in await listSessions()) {
        if (session.sessionId == sessionId) return session.permission;
      }
    } on Object {
      // 读不到就当没有：界面留着上一次的值，不弹错。
    }
    return null;
  }

  /// 切换权限预设：走 `/permission <value>` 这条宿主命令。
  ///
  /// 没有专门的 RPC——宿主对外的写路径就是命令面板那条斜杠命令
  /// （`commands/execute` 的 `line`），`agentId` 用的是会话 id。
  /// 返回宿主自己的回执文案（`preset workspace-write` 这种）。
  Future<String> setPermission(String sessionId, String value) async {
    final Map<String, Object?> value2 = await call<Map<String, Object?>>(
      'commands/execute',
      <String, Object?>{
        'agentId': sessionId,
        'line': '/permission $value',
        'submittedAttachments': const <Object?>[],
      },
    );
    final result = value2['result'];
    final map = result is Map ? result : const <String, Object?>{};
    if (map['kind'] != 'success') {
      final text = map['text'];
      throw DshApiException(
        'permission_failed',
        text is String && text.isNotEmpty ? text : '宿主拒绝了这次权限切换',
      );
    }
    final text = map['text'];
    return text is String ? text : 'preset $value';
  }

  /// 这台主机上注册的人格预设（`agentPresets/list`，无参数、不需要 scope）。
  ///
  /// 宿主没装预设服务时 RPC 会直接失败，或者 `presets` 为空——两种情况都返回
  /// 空表，让界面把入口藏起来。
  Future<AgentPresetCatalog> agentPresetCatalog() async {
    try {
      final Map<String, Object?> value = await call<Map<String, Object?>>(
        'agentPresets/list',
        const <String, Object?>{},
      );
      return AgentPresetCatalog.fromJson(value);
    } on Object {
      return const AgentPresetCatalog.empty();
    }
  }

  /// 这个会话当前的人格预设；拿不到就是 null。
  ///
  /// 和权限一样没有单独读口，只在 `session/list` 的
  /// `projections.values.agentPreset` 里出现。
  Future<String?> agentPresetOf(String sessionId) async {
    try {
      for (final session in await listSessions()) {
        if (session.sessionId == sessionId) return session.agentPreset;
      }
    } on Object {
      // 读不到就当没有：界面留着上一次的值，不弹错。
    }
    return null;
  }

  /// 切换人格预设：`agentPresets/select`。
  ///
  /// scope 走会话（`agentId`），返回宿主提交后的 preset id。
  ///
  /// 只有一句话都还没说过的空白会话能换；已经开过 turn 的会话会被宿主以
  /// `agent-preset/locked` 拒掉，文案原样抛给界面。
  Future<String> selectAgentPreset(String sessionId, String preset) async {
    final value = await call<String>('agentPresets/select', <String, Object?>{
      'agentId': sessionId,
      'agentPreset': preset,
    });
    return value.trim().isEmpty ? preset : value;
  }

  /// 这台主机上可选的模型目录（rc.1 起是 `models/catalog`，无参数、不需要 scope）。
  ///
  /// 宿主没装模型选择服务时 RPC 会直接失败，或者 `groups` 为空——两种情况都
  /// 返回空表，让界面把入口藏起来。[defaultSelection] 是部署默认。
  Future<ModelCatalog> modelCatalog() async {
    for (final method in const <String>['models/catalog', 'session/modelCatalog']) {
      try {
        final Map<String, Object?> value = await call<Map<String, Object?>>(
          method,
          const <String, Object?>{},
        );
        return ModelCatalog.fromJson(value);
      } on DshApiException catch (error) {
        if (method == 'session/modelCatalog' ||
            !_looksLikeMissingEndpoint(error)) {
          return const ModelCatalog.empty();
        }
      } on Object {
        return const ModelCatalog.empty();
      }
    }
    return const ModelCatalog.empty();
  }

  /// 继续/恢复一个被阻塞或暂停的 goal：`goals/resume`。
  ///
  /// scope 走会话（`agentId` 就是会话 id），`ref` 带 goal 的 id 与当前修订号
  /// （宿主按修订号做乐观并发校验，过期会回 `GOAL_STALE_REVISION`）。
  /// 成功返回宿主给的最新 GoalView；回合预算用尽时宿主回 `GOAL_INVALID_TRANSITION`。
  Future<Map<String, Object?>> resumeGoal(
    String sessionId, {
    required String goalId,
    required int revision,
  }) {
    return call<Map<String, Object?>>('goals/resume', <String, Object?>{
      'agentId': sessionId,
      'ref': <String, Object?>{'id': goalId, 'revision': revision},
    });
  }

  /// 切换会话的模型：`session/selectModel`。
  ///
  /// 返回宿主归一化后的实际选择（provider/model/effort 可能被换成别名或默认值），
  /// 解析不出来时退回入参，别让一次成功的写回因为回包形状变了而报错。
  Future<ModelSelection> selectModel(
    String sessionId,
    ModelSelection selection,
  ) async {
    final value = await call<Map<String, Object?>>(
      'session/selectModel',
      <String, Object?>{
        'request': <String, Object?>{'sessionId': sessionId, ...selection.args},
      },
    );
    return ModelSelection.tryParse(value['selected']) ?? selection;
  }

  /// 这个会话当前的任务清单（`session/projections` 的 `todos` 投影）。
  ///
  /// `todos` 被宿主从 `session/list` 摘要里排除，只有这条独立读口能拿到；
  /// 拿不到就是空表，界面把整块藏起来。
  Future<List<TodoItem>> todosOf(String sessionId) async {
    try {
      final Map<String, Object?> value = await call<Map<String, Object?>>(
        'session/projections',
        <String, Object?>{
          'request': <String, Object?>{'sessionId': sessionId},
        },
      );
      final values = asObjectMap(value['values']);
      return TodoItem.parseList(values['todos']);
    } on Object {
      return const <TodoItem>[];
    }
  }

  /// 宿主思考翻译的当前偏好与单次文本上限（`cotTranslation/limits`）。
  ///
  /// 宿主没装/没启用翻译实验包时这个 RPC 会失败，返回 null，界面不显示
  /// 翻译入口——和模型目录不支持时隐藏入口一个思路。
  Future<CotTranslationSnapshot?> cotTranslationLimits() async {
    try {
      final Map<String, Object?> value = await call<Map<String, Object?>>(
        'cotTranslation/limits',
        const <String, Object?>{},
      );
      return CotTranslationSnapshot.tryParse(value);
    } on Object {
      return null;
    }
  }

  /// 翻译一段思考文本（`cotTranslation/translate`）。
  ///
  /// 传 [sessionId] 后宿主会把这次请求与结果记进该会话日志，重新展开时
  /// 可以直接复用已保存译文。返回译文纯文本。
  Future<String> cotTranslate({
    required String text,
    required String provider,
    required String targetLanguage,
    String? sessionId,
    String? sourceLanguage,
  }) async {
    return call<String>(
      'cotTranslation/translate',
      <String, Object?>{
        'request': <String, Object?>{
          'text': text,
          'targetLanguage': targetLanguage,
          'provider': provider,
          'sourceLanguage': ?sourceLanguage,
          'sessionId': ?sessionId,
        },
      },
    );
  }

  /// 发一条消息。返回本次的 requestId（同 id 重试是幂等的）。
  ///
  /// [requestId] 用于离线队列重发：同一条消息必须复用入队时固定的那个 id，
  /// 否则服务端会把重发当成一条新消息。不传时每次生成新的，行为不变。
  ///
  /// [images] 是随消息一起发的图片；只有图片没有文字也合法（服务端接受纯图
  /// 消息，助手一样能读到）。文本为空时整个 text part 都不出现——线上契约里
  /// 空 text part 没有意义，留着反而可能被当成「有内容」。
  Future<String> prompt(
    String sessionId,
    String text, {
    String? requestId,
    List<PromptImage> images = const <PromptImage>[],
  }) =>
      _prompt(
        sessionId,
        text,
        requestId: requestId,
        images: images,
        mode: 'queue',
      );

  /// 插队发送：不排到队尾，直接打断当前这一轮、立刻把这条交给模型。
  ///
  /// 契约里 `mode` 只有 `queue` / `steer` 两个值；`steer` 的语义是「现在就说」，
  /// 服务端会把本条插到正在跑的那一轮前面。排队中的消息给了这个入口，用户才
  /// 能在「已经排了三条」的情况下把一句急话送进去。
  Future<String> promptSteer(
    String sessionId,
    String text, {
    String? requestId,
    List<PromptImage> images = const <PromptImage>[],
  }) =>
      _prompt(
        sessionId,
        text,
        requestId: requestId,
        images: images,
        mode: 'steer',
      );

  Future<String> _prompt(
    String sessionId,
    String text, {
    required String mode,
    String? requestId,
    List<PromptImage> images = const <PromptImage>[],
  }) async {
    final body = text.trim();
    if (body.isEmpty && images.isEmpty) {
      throw const DshApiException('bad_request', '消息内容不能为空');
    }
    final id = requestId ?? newDshRequestId();
    await call<Map<String, Object?>>('session/prompt', <String, Object?>{
      'request': <String, Object?>{
        'requestId': id,
        'sessionId': sessionId,
        'mode': mode,
        'content': <Object?>[
          if (body.isNotEmpty) <String, Object?>{'type': 'text', 'text': body},
          ...images.map((image) => image.toJson()),
        ],
      },
    });
    return id;
  }

  /// 读会话侧当前的排队项（`session/observeState` 的 `queue`）。
  ///
  /// 这个接口是 **stream-mode** Remote：走 HTTP `POST /api/session/observeState`
  /// 会被网关拒（`gateway/signature-invalid: stream Remote methods must be
  /// opened through the stream carrier`），必须开在 mux 上。它只喂一帧状态，
  /// 拿到就主动关流，不长期订阅。
  ///
  /// 取不到就当队列为空：调用方是「撤回一条排队消息」，读不到只能退回本地
  /// 行为，不能把界面卡住。
  Future<List<DshQueuedItem>> queuedItems(String sessionId) async {
    final completer = Completer<List<DshQueuedItem>>();
    StreamSubscription<Map<String, Object?>>? sub;
    void finish(List<DshQueuedItem> items) {
      if (!completer.isCompleted) completer.complete(items);
      unawaited(sub?.cancel());
    }

    sub = _openMuxStream<Map<String, Object?>>(
      openFrame: (streamId) => <String, Object?>{
        'type': 'open',
        'streamId': streamId,
        'endpoint': 'session/observeState',
        'payload': <String, Object?>{
          'args': <String, Object?>{
            'request': <String, Object?>{'sessionId': sessionId},
          },
        },
      },
      // 只认 `{type:'item', value:{cursor, active, running, queue, …}}`。
      decode: (raw) {
        final frame = asObjectMap(raw);
        if (asText(frame['type']) != 'item') return null;
        return asObjectMap(frame['value']);
      },
    ).listen(
      (value) => finish(DshQueuedItem.parseList(value['queue'])),
      onError: (Object _) => finish(const <DshQueuedItem>[]),
      onDone: () => finish(const <DshQueuedItem>[]),
    );
    return completer.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        finish(const <DshQueuedItem>[]);
        return const <DshQueuedItem>[];
      },
    );
  }

  /// 把一条还在排队的输入从宿主队列里撤掉。
  ///
  /// 只有 `session/observeState` 报过、且还在 `queued` 的项撤得掉；已经开始跑
  /// 的那条宿主会拒（`accepted` 不是 true 或直接报错），此时调用方只能把它从
  /// 界面移除——消息已经在处理了。
  /// 把排队里的这条插到当前轮前面（`session/updateQueue` 的 `steer`）。
  ///
  /// 和发送键长按的 `session/prompt(mode: steer)` 不是一回事：那个是「我现在
  /// 再说一句新的」，这个是「已经排在那的那条，别等了」。宿主把 `steering` 的
  /// 项交给正在跑的这一轮，排队顺序不再等它自己轮到。
  Future<bool> steerQueued(String sessionId, String itemId) async {
    final value = await call<Map<String, Object?>>(
      'session/updateQueue',
      <String, Object?>{
        'request': <String, Object?>{
          'sessionId': sessionId,
          'itemId': itemId,
          'action': <String, Object?>{'kind': 'steer'},
        },
      },
    );
    return value['accepted'] == true;
  }

  Future<bool> removeQueued(String sessionId, String itemId) async {
    final value = await call<Map<String, Object?>>(
      'session/updateQueue',
      <String, Object?>{
        'request': <String, Object?>{
          'sessionId': sessionId,
          'itemId': itemId,
          'action': <String, Object?>{'kind': 'remove'},
        },
      },
    );
    return value['accepted'] == true;
  }

  /// 取一张历史图片的原始字节。
  /// 历史里用户图片 part 只有 `attachment` 描述（没有 `data`），必须再打一次
  /// `session/attachment`。服务端对描述字段的要求有两代：优先发完整描述，
  /// 被判定成参数不合法时退化成只给 id 再试一次——两种实现都覆盖住。
  Future<Uint8List> attachment(
    String sessionId, {
    required String attachmentId,
    String? mediaType,
    int? bytes,
    int? width,
    int? height,
    String? name,
  }) async {
    final descriptor = <String, Object?>{
      'attachmentId': attachmentId,
      'mediaType': ?mediaType,
      'bytes': ?bytes,
      'width': ?width,
      'height': ?height,
      'name': ?name,
    };

    Map<String, Object?> value;
    try {
      value = await call<Map<String, Object?>>('session/attachment', <
        String,
        Object?
      >{
        'request': <String, Object?>{
          'sessionId': sessionId,
          'attachment': descriptor,
        },
      });
    } on DshApiException catch (error) {
      if (!_looksLikeAttachmentShapeMismatch(error)) rethrow;
      debugPrint('DshRemote: 附件描述被拒（${error.code}），退化只发 id');
      value = await call<Map<String, Object?>>('session/attachment', <
        String,
        Object?
      >{
        'request': <String, Object?>{
          'sessionId': sessionId,
          'attachmentId': attachmentId,
        },
      });
    }

    final data = asText(value['data']);
    if (data == null) {
      throw const DshApiException('bad_response', '附件响应里没有 data');
    }
    return base64Decode(_stripBase64Prefix(data));
  }

  /// 带缓存的 [attachment]：同一 [attachmentId] 一个进程内只取一次。
  Future<Uint8List> cachedAttachment(
    String sessionId, {
    required String attachmentId,
    String? mediaType,
    int? bytes,
    int? width,
    int? height,
    String? name,
  }) {
    if (_imageEpoch != imageCacheEpoch) {
      // 用户刚在设置里清了缓存：内存这几张也一起作废，否则屏幕上还在。
      _imageCache.clear();
      _imageEpoch = imageCacheEpoch;
    }
    final cached = _imageCache[attachmentId];
    if (cached != null) return Future<Uint8List>.value(cached);
    final pending = _imagePending[attachmentId];
    if (pending != null) return pending;

    final future = _loadImage(
      sessionId,
      attachmentId: attachmentId,
      mediaType: mediaType,
      bytes: bytes,
      width: width,
      height: height,
      name: name,
    );
    _imagePending[attachmentId] = future;
    // 侧枝只负责收尾，不再把错误往外抛：错误已经通过返回给调用方的同一个
    // Future 传播，这里再抛一次会变成没人接的 unhandled error。
    unawaited(future.then((data) {
      _imagePending.remove(attachmentId);
      _rememberImage(attachmentId, data);
    }, onError: (Object error, StackTrace stack) {
      // 失败不缓存：下次重建还有机会重试（用户切回页面时链路多半已经好了）。
      _imagePending.remove(attachmentId);
    }));
    return future;
  }

  /// 先问磁盘、再打 RPC；拿到的字节顺手落到磁盘里。
  ///
  /// 磁盘读写都不外抛：缓存坏掉最多是「每次都要重新拉」，不该让图片报错。
  Future<Uint8List> _loadImage(
    String sessionId, {
    required String attachmentId,
    String? mediaType,
    int? bytes,
    int? width,
    int? height,
    String? name,
  }) async {
    final hit = await imageCache.read(attachmentId);
    if (hit != null && hit.isNotEmpty) return hit;
    final data = await attachment(
      sessionId,
      attachmentId: attachmentId,
      mediaType: mediaType,
      bytes: bytes,
      width: width,
      height: height,
      name: name,
    );
    unawaited(imageCache.write(attachmentId, data));
    return data;
  }

  /// 按插入顺序淘汰：`Map` 的 `keys.first` 就是最久没被写入的那张。
  void _rememberImage(String attachmentId, Uint8List data) {
    _imageCache[attachmentId] = data;
    while (_imageCache.length > kImageCacheLimit) {
      _imageCache.remove(_imageCache.keys.first);
    }
  }

  /// 附件调用失败是不是「参数形状不对」这类可退化的错误。
  ///
  /// 只认这一类：真正的问题（找不到附件、没有权限）退化重试也是白搭，
  /// 应该原样抛给界面。
  static bool _looksLikeAttachmentShapeMismatch(DshApiException error) {
    final code = error.code.toLowerCase();
    return code.contains('arguments') ||
        code.contains('input-invalid') ||
        code.contains('bad_request');
  }

  /// `data` 理论上就是裸 base64；有的实现会带 `data:image/png;base64,` 前缀，
  /// 直接解会抛 FormatException，所以先剥掉。
  static String _stripBase64Prefix(String data) {
    if (!data.startsWith('data:')) return data;
    final comma = data.indexOf(',');
    return comma < 0 ? data : data.substring(comma + 1);
  }


  /// 中断当前 turn（空闲时服务端也回 `accepted:true`）。
  Future<void> cancel(String sessionId) async {
    await call<Map<String, Object?>>('session/cancel', <String, Object?>{
      'request': <String, Object?>{'sessionId': sessionId},
    });
  }

  // ------------------------------------------------------- 会话行操作

  /// 归档一个会话；`stopActivity` 让服务端顺手停掉它正在跑的 turn。
  ///
  /// 归档一个还在跑的会话却不许停活，会留下一个用户再也看不到、却继续烧
  /// token 的后台 turn；所以运行中的行由界面显式要求 `stopActivity`，
  /// 空闲的行则不带这个字段（保持请求最小，也避免误停）。
  ///
  /// 返回服务端权威的归档集合（`archivedSessionIds`，全量替换语义）。
  Future<List<String>> archiveSession(
    String sessionId, {
    bool stopActivity = false,
  }) async {
    final value = await call<Map<String, Object?>>(
      'workspace/archiveSession',
      <String, Object?>{
        'request': <String, Object?>{
          'sessionId': sessionId,
          if (stopActivity) 'stopActivity': true,
        },
      },
    );
    return asIdList(value['archivedSessionIds']);
  }

  /// 撤销归档：归档是「隐藏」而不是删除，所以 4 秒撤销窗口只是再调一次它。
  Future<List<String>> unarchiveSession(String sessionId) async {
    final value = await call<Map<String, Object?>>(
      'workspace/unarchiveSession',
      <String, Object?>{
        'request': <String, Object?>{'sessionId': sessionId},
      },
    );
    return asIdList(value['archivedSessionIds']);
  }

  /// 置顶会话。返回权威置顶集合（最近 pin 的在前），调用方拿它直接对齐。
  Future<List<String>> pinSession(String sessionId) async {
    final value = await call<Map<String, Object?>>(
      'workspace/pinSession',
      <String, Object?>{
        'request': <String, Object?>{'sessionId': sessionId},
      },
    );
    return asIdList(value['pinnedSessionIds']);
  }

  /// 取消置顶会话；返回权威置顶集合。
  Future<List<String>> unpinSession(String sessionId) async {
    final value = await call<Map<String, Object?>>(
      'workspace/unpinSession',
      <String, Object?>{
        'request': <String, Object?>{'sessionId': sessionId},
      },
    );
    return asIdList(value['pinnedSessionIds']);
  }

  /// 改会话标题，返回服务端实际采用的标题（可能是服务端裁过的）。
  ///
  /// 被子代理占用的会话会回 `session/agent-busy`。这里不吞掉：调用方按 code
  /// 转成中文提示，用户才知道「为什么改名没生效」，而不是以为点漏了。
  Future<String> renameSession(String sessionId, String title) async {
    final body = title.trim();
    if (body.isEmpty) {
      throw const DshApiException('bad_request', '会话标题不能为空');
    }
    final value = await call<Map<String, Object?>>(
      'session/rename',
      <String, Object?>{
        'request': <String, Object?>{'sessionId': sessionId, 'title': body},
      },
    );
    return asText(value['title']) ?? body;
  }

  /// 把宿主上的目录登记成工作区，返回它的 `workspaceId`。
  ///
  /// `workspace/create` 本身幂等：同一个路径再调一次只是把已有记录原样返回
  /// （`created: false`），所以调用方不必自己去重。返回 null 表示这次没拿到
  /// 可用的工作区（目录不可用、宿主没开工作区服务……）——调用方应当退回
  /// 「只带 cwd 建会话」，别让登记失败挡住新建。
  Future<String?> ensureWorkspace(String cwd) async {
    final value = await call<Map<String, Object?>>(
      'workspace/create',
      <String, Object?>{
        'request': <String, Object?>{'path': cwd},
      },
    );
    final workspace = value['workspace'];
    if (workspace is! Map) return null;
    final id = asText(workspace['workspaceId']);
    return (id == null || id.isEmpty) ? null : id;
  }

  /// 新建会话：给 `workspaceId` 就挂到那个工作区（它的路径成为 cwd），
  /// 只给 `cwd` 就是一个裸目录；两个都不给则由宿主用 `dsh web` 进程的工作目录。
  ///
  /// 返回服务端分配的 `sessionId`——会话列表是独立的帧流，新建后不会立刻
  /// 出现在手上，所以要拿这个 id 直接进会话页，别等列表刷新。
  Future<String> createSession({
    String? cwd,
    String? workspaceId,
    String? agentPreset,
  }) async {
    if ((cwd == null || cwd.trim().isEmpty) &&
        (workspaceId == null || workspaceId.trim().isEmpty)) {
      throw const DshApiException('bad_request', '要指定工作区或目录');
    }
    final value = await call<Map<String, Object?>>(
      'session/create',
      <String, Object?>{
        'request': <String, Object?>{
          'cwd': ?cwd,
          'workspaceId': ?workspaceId,
          'agentPreset': ?agentPreset,
        },
      },
    );
    final id = asText(value['sessionId']);
    if (id == null || id.isEmpty) {
      throw const DshApiException('bad_response', '服务端没有返回 sessionId');
    }
    return id;
  }

  // ------------------------------------------------------------ 流式通道

  /// 订阅一个会话：先来 snapshot（带 `asOfSeq`），之后是 durable 事件与增量。
  ///
  /// 断线自动重连（500ms 起指数退避，封顶 30s）；重连成功后服务端会再推一遍
  /// snapshot，调用方据此补拉历史即可。
  Stream<DshStreamFrame> followSession(String sessionId, {int? maxMessages}) {
    return _openMuxStream<DshStreamFrame>(
      openFrame: (streamId) {
        return <String, Object?>{
          'type': 'open',
          'streamId': streamId,
          'endpoint': 'session/follow',
          'payload': <String, Object?>{
            'args': <String, Object?>{
              'request': <String, Object?>{
                'address': <String, Object?>{
                  'kind': 'session',
                  'sessionId': sessionId,
                },
                'assistantStream': true,
                // 官方字段：控制首屏补多少条历史；不传就由服务端取默认值。
                'maxMessages': ?maxMessages,
              },
            },
          },
        };
      },
      decode: decodeDshStreamFrame,
      errorFrame: (frame) => frame,
    );
  }

  /// 订阅工作区变化（会话增删、title/运行状态变化）。
  Stream<DshStreamFrame> followWorkspaces() {
    return _openMuxStream<DshStreamFrame>(
      openFrame: (streamId) {
        return <String, Object?>{
          'type': 'open',
          'streamId': streamId,
          'endpoint': 'workspace/follow',
          'payload': <String, Object?>{'args': <String, Object?>{}},
        };
      },
      decode: decodeDshStreamFrame,
      errorFrame: (frame) => frame,
    );
  }

  /// 订阅宿主级 `$events`：审批、提问、运行状态与撤回都在这一条流上。
  ///
  /// 它和会话 follow 是两条独立连接——审批可能来自用户没打开的会话，不能
  /// 挂在某个聊天页的生命周期上。`clientId` 在这里随 ready 帧落库，答复
  /// 时只认这一代，避免拿旧连接的身份去提交。
  ///
  /// 链路状态也以这条连接为准（[linkStates]）：它是界面里唯一关心的常驻
  /// 通道，会话 follow 会随页面开关反复重建，拿它当信号会一路闪烁。
  Stream<DshHostEvent> followEvents() {
    return _openMuxStream<DshHostEvent>(
      openFrame: (streamId) => <String, Object?>{
        'type': 'open',
        'streamId': streamId,
        'endpoint': r'$events',
        'payload': <String, Object?>{'args': <String, Object?>{}},
      },
      decode: decodeDshHostEvent,
      onEvent: (event) {
        if (event is DshHostEventReady) _hostClientId = event.clientId;
      },
      isReady: (event) => event is DshHostEventReady,
      tracksLink: true,
    );
  }

  // ------------------------------------------------------ 宿主事件答复

  /// 审批结论。
  ///
  /// `approve: true` 走 `next`（让工具继续）；带 [value] 时走 `result`，
  /// 把具体决策原样交给服务端。拒绝必须是 `rejected`，否则工具会继续执行。
  Future<void> respondApproval(
    String eventId, {
    required bool approve,
    Map<String, Object?>? value,
  }) {
    // 审批的三种答复走的是「决定字符串」，不是错误对象：
    //   通过   → {kind:'result', value:'allowed-once'}
    //   拒绝   → {kind:'result', value:'rejected'}
    //   弃权   → {kind:'next'}（让其他已连接客户端回答）
    // 把「通过」写成 {kind:'next'} 等于弃权，服务端会继续等其他客户端，
    // 用户点了通过却什么都不发生；用 rejected+error 的形状则会被判成非法答复。
    final Map<String, Object?> outcome = <String, Object?>{
      'kind': 'result',
      'value': value ?? (approve ? 'allowed-once' : 'rejected'),
    };
    return _respondHostEvent(eventId, outcome);
  }

  /// 回答提问：`answers` 每项对应 request 里的一个问题（id + selected/custom）。
  Future<void> answerQuestion(
    String eventId,
    List<Map<String, Object?>> answers,
  ) {
    return _respondHostEvent(eventId, <String, Object?>{
      'kind': 'result',
      'value': <String, Object?>{'answers': answers},
    });
  }

  /// 放弃提问（用户点「不回答」）。默认错误码与服务端约定一致。
  Future<void> rejectQuestion(
    String eventId, {
    String? code,
    String message = 'declined',
  }) {
    return _respondHostEvent(eventId, <String, Object?>{
      'kind': 'rejected',
      'error': <String, Object?>{
        'name': 'UserQuestionError',
        'code': ?code,
        'message': message,
      },
    });
  }

  /// 所有答复共用同一条 unary RPC；这里只处理「这一代连接失效」的重试。
  ///
  /// 服务端在连接换代后会把 pending 请求重投到新连接，所以旧 eventId 仍然
  /// 有效，只是要用新 clientId 再提交一次；无脑重试两次足够覆盖重连窗口，
  /// 再多就变成掩盖真实故障了。
  Future<void> _respondHostEvent(
    String eventId,
    Map<String, Object?> outcome,
  ) async {
    for (var attempt = 0; ; attempt += 1) {
      final clientId = _hostClientId;
      if (clientId == null) {
        throw const DshApiException(
          'host_event_not_ready',
          '宿主事件流尚未就绪，请稍后重试',
        );
      }
      try {
        await call<Object?>(r'$events/result', <String, Object?>{
          'clientId': clientId,
          'eventId': eventId,
          'outcome': outcome,
        });
        return;
      } on DshApiException catch (error) {
        final stale = error.message.toLowerCase().contains(
          'identifies no active event stream',
        );
        if (!stale || attempt >= 2) rethrow;
        await Future<void>.delayed(staleRetryDelay);
      }
    }
  }

  /// 关掉所有流与内部 client。
  void dispose() {
    // 先让所有还在飞的连接回调失效，再拆连接：拆的时候会触发 socket 收尾，
    // 那些回调不该再改一份已经关掉的状态。
    _linkGeneration += 1;
    _linkConnection = null;
    for (final connection in _connections.toList(growable: false)) {
      connection.dispose();
    }
    _connections.clear();
    _imageCache.clear();
    _imagePending.clear();
    unawaited(_linkStates.close());
    if (_ownsApi) _api.dispose();
    if (_ownsClient) _client.close();
  }

  // ---------------------------------------------------------------- 内部

  Stream<T> _openMuxStream<T>({
    required Map<String, Object?> Function(String streamId) openFrame,
    required T? Function(Object? raw) decode,
    T? Function(DshStreamFrame frame)? errorFrame,
    void Function(T event)? onEvent,
    bool Function(T event)? isReady,
    bool tracksLink = false,
  }) {
    final generation = tracksLink ? ++_linkGeneration : 0;
    bool live() => tracksLink && generation == _linkGeneration;

    late final _MuxConnection<T> connection;
    connection = _MuxConnection<T>(
      api: _api,
      host: host,
      openFrame: openFrame,
      connector: _connector,
      decode: decode,
      errorFrame: errorFrame,
      onEvent: onEvent,
      isReady: isReady,
      onClosed: () => _connections.remove(connection),
      onLinkAttempt: tracksLink
          ? () {
              if (!live()) return;
              _setLinkState(DshLinkState.connecting);
            }
          : null,
      onLinkReady: tracksLink
          ? () {
              if (!live()) return;
              _linkFailures = 0;
              _setLinkState(DshLinkState.online);
            }
          : null,
      onLinkFailure: tracksLink
          ? () {
              if (!live()) return;
              _linkFailures += 1;
              _setLinkState(
                _linkFailures >= kLinkFailureLimit
                    ? DshLinkState.offline
                    : DshLinkState.reconnecting,
              );
            }
          : null,
    );
    _connections.add(connection);
    if (tracksLink) _linkConnection = connection;
    return connection.stream;
  }

  Future<T> _callOnce<T>(String method, Map<String, Object?> args) async {
    final body = jsonEncode(<String, Object?>{
      'type': 'client-request',
      'rpcId': newDshRequestId(),
      'method': method,
      'payload': <String, Object?>{'args': args},
    });
    final cookie = _api.cookieHeaderFor(host);
    final uri = Uri.parse('${host.url}/api/$method');

    http.Response response;
    try {
      final request = http.Request('POST', uri)
        ..headers.addAll(<String, String>{
          'content-type': 'application/json; charset=utf-8',
          'accept': 'application/json',
          'cookie': ?cookie,
        })
        ..body = body;
      final streamed = await _client.send(request).timeout(timeout);
      response = await http.Response.fromStream(streamed).timeout(timeout);
    } on TimeoutException {
      throw DshApiException('timeout', '连接超时（${timeout.inSeconds} 秒无响应）');
    } on DshApiException {
      rethrow;
    } catch (error) {
      throw DshApiException(_classifyError(error), '请求失败：$error');
    }

    switch (response.statusCode) {
      case 200:
        break;
      case 401:
        throw const DshApiException(
          'unauthorized',
          '登录态已失效（HTTP 401）',
          statusCode: 401,
        );
      case 403:
        throw const DshApiException(
          'forbidden',
          '网关拒绝了这次调用（HTTP 403）',
          statusCode: 403,
        );
      default:
        throw DshApiException(
          'http_${response.statusCode}',
          '接口返回 HTTP ${response.statusCode}',
          statusCode: response.statusCode,
        );
    }

    final decoded = _decodeJson(response.bodyBytes);
    final json = asObjectMap(decoded);
    final result = asObjectMap(json['result']);
    if (result['ok'] != true) {
      final error = asObjectMap(result['error']);
      throw DshApiException(
        asText(error['code']) ?? 'rpc_failed',
        asText(error['message']) ?? 'DSH 返回失败',
        statusCode: 200,
      );
    }

    final value = result['value'];
    if (value is T) return value;
    final normalized = _normalize(value);
    if (normalized is T) return normalized;
    throw DshApiException('bad_response', '返回值形状与期望不符：$T');
  }

  static Object? _decodeJson(List<int> bytes) {
    if (bytes.isEmpty) return null;
    try {
      return jsonDecode(utf8.decode(bytes));
    } catch (_) {
      return null;
    }
  }

  static Object? _normalize(Object? value) {
    if (value is Map) {
      final map = <String, Object?>{};
      value.forEach((key, item) {
        if (key is String) map[key] = _normalize(item);
      });
      return map;
    }
    if (value is List) {
      return value.map(_normalize).toList(growable: false);
    }
    return value;
  }

  static String _classifyError(Object error) {
    final text = error.toString().toLowerCase();
    if (text.contains('failed host lookup') || text.contains('nodename')) {
      return 'dns_failure';
    }
    if (text.contains('connection refused')) return 'connection_refused';
    if (text.contains('handshake') || text.contains('certificate')) {
      return 'tls_error';
    }
    return 'network_error';
  }
}

/// 新版本宿主把旧 Remote 端点移除后，网关通常直接回 HTTP 404；个别代理会
/// 用 405/501，或把「没有这个方法」包成 RPC 的 method-unavailable。
/// 只有这类错误才值得回退到旧端点，业务错误（401/403、参数不合法等）原样保留。
bool _looksLikeMissingEndpoint(DshApiException error) {
  if (error.statusCode == 404 ||
      error.statusCode == 405 ||
      error.statusCode == 501) {
    return true;
  }
  return error.code == 'gateway/method-unavailable';
}

/// 一条多路复用流：负责建连、解帧、退避重连与收尾。
///
/// 泛型化是为了让 `session/follow` 与 `$events` 共用同一套重连与背压逻辑；
/// 两类帧的解析不同，但连接生命周期完全一样。
class _MuxConnection<T> {
  _MuxConnection({
    required this.api,
    required this.host,
    required this.openFrame,
    required this.connector,
    required this.decode,
    required this.onClosed,
    this.errorFrame,
    this.onEvent,
    this.isReady,
    this.onLinkAttempt,
    this.onLinkReady,
    this.onLinkFailure,
  });

  final DshApi api;
  final Host host;
  final Map<String, Object?> Function(String streamId) openFrame;
  final DshWebSocketConnector connector;
  final T? Function(Object? raw) decode;
  final T? Function(DshStreamFrame frame)? errorFrame;
  final void Function(T event)? onEvent;

  /// 「这一帧说明链路已经可用」的判定（`$events` 里是 ready 帧）。
  final bool Function(T event)? isReady;

  /// 一次新的连接尝试开始（首次 listen 或用户点了重试）。
  final VoidCallback? onLinkAttempt;

  /// 判定为已就绪。
  final VoidCallback? onLinkReady;

  /// 连接出错/结束、进入退避重连（每次失败只报一次）。
  final VoidCallback? onLinkFailure;

  final VoidCallback onClosed;

  late final StreamController<T> _controller =
      StreamController<T>(onListen: _start, onCancel: _shutdown);

  Stream<T> get stream => _controller.stream;

  DshSocket? _socket;
  StreamSubscription<dynamic>? _socketSub;
  Timer? _retryTimer;
  int _attempt = 0;
  int _streamSeq = 0;
  bool _closed = false;
  bool _connecting = false;

  /// 已经在退避窗口里：同一个失败不能被 onError/onDone 各算一次。
  bool _reconnecting = false;

  /// 下一次连接前先扔掉旧 cookie 重新握手。
  ///
  /// 必需要这个开关：`ensureAuth` 只要看到 `frp_auth` 与 `dsh-auth-*` 两枚
  /// cookie 都在就直接返回，可 DSH（或插件）一重启，`dsh-auth-*` 那一枚就
  /// 失效了。于是重连会一直带着过期凭据去握手 WS，被拒——再退避——再带同一
  /// 枚过期凭据，永久卡死，只有新开一个页面（新的 DshApi，空 jar）才能恢复。
  bool _forceAuth = false;

  /// 用户点「重试」时正有一次连接在飞：等它结束立刻再连一次，别把这次点击吞掉。
  bool _retryNow = false;

  void _start() {
    onLinkAttempt?.call();
    unawaited(_connect());
  }

  Future<void> _connect() async {
    if (_closed || _connecting) return;
    _connecting = true;
    try {
      // 上一次握手用的凭据可能已经失效（DSH 重启）：先清掉再握手，
      // 否则 ensureAuth 会短路返回同一枚过期 cookie。
      if (_forceAuth) {
        api.clearAuth(host);
        _forceAuth = false;
      }
      // 先把 cookie 备齐：WS 握手带不上 http 包的 jar，只能自己塞头。
      await api.ensureAuth(host);
      if (_closed) return;
      final headers = <String, String>{
        'origin': host.url,
        'accept': '*/*',
      };
      final cookie = api.cookieHeaderFor(host);
      if (cookie != null) headers['cookie'] = cookie;

      final socket = connector(_webSocketUri(host.url), headers);
      _socket = socket;
      _socketSub = socket.stream.listen(
        _onMessage,
        onError: (Object error, StackTrace stackTrace) {
          _report('stream_error', '$error');
          _scheduleReconnect();
        },
        onDone: _scheduleReconnect,
        cancelOnError: true,
      );
      socket.add(jsonEncode(openFrame('s${++_streamSeq}')));
    } catch (error) {
      _report('stream_connect_failed', '$error');
      // 连不上多半是凭据过期（DSH 重启后 dsh-auth-* 必然失效），
      // 下一次尝试强制重新握手。
      _forceAuth = true;
      _scheduleReconnect();
    } finally {
      _connecting = false;
      // 注意：这里不能消费 `_retryNow`。用户点「重试」时那次尝试可能刚好连上
      // 也刚好随后失败，点击的意图要留到下一次失败才兑现（见 `_scheduleReconnect`），
      // 连成功则由 ready 帧把它清掉。
    }
  }

  /// 扔掉当前 socket（半死连接也要扔）。
  void _dropSocket() {
    final sub = _socketSub;
    _socketSub = null;
    unawaited(sub?.cancel());
    final socket = _socket;
    _socket = null;
    unawaited(socket?.close());
  }

  void _onMessage(Object? data) {
    _attempt = 0;
    Object? decoded = data;
    if (data is String) {
      decoded = _tryDecode(data);
    } else if (data is List<int>) {
      decoded = _tryDecode(utf8.decode(data, allowMalformed: true));
    }
    if (decoded == null) {
      debugPrint('DshRemote: 收到无法解析的流式帧');
      return;
    }
    final event = decode(decoded);
    if (event == null) return;
    onEvent?.call(event);
    if (isReady?.call(event) ?? false) {
      // 连上了：之前点「重试」的意图已经兑现，别再留到下一次故障兑现。
      _retryNow = false;
      onLinkReady?.call();
    }
    _emit(event);
  }

  static Object? _tryDecode(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  void _emit(T event) {
    if (_closed || _controller.isClosed) return;
    _controller.add(event);
  }

  /// 连接层错误：会话流保留原来的 error 帧语义，`$events` 只记日志。
  void _report(String code, String message) {
    final frame = DshStreamFrame(
      kind: DshFrameKind.error,
      errorCode: code,
      errorMessage: message,
    );
    final event = errorFrame?.call(frame);
    if (event != null) {
      _emit(event);
    } else {
      debugPrint('DshRemote: $code $message');
    }
  }

  void _scheduleReconnect() {
    if (_closed || _reconnecting) return;
    _reconnecting = true;
    // 一次失败的连接尝试算一次失败；成功 ready 才会清零（在 DshRemote 里）。
    onLinkFailure?.call();
    _dropSocket();
    // 断开就作废旧凭据：DSH/插件重启后 dsh-auth-* 一定不认了，
    // 继续拿它重试只会一直失败。下次尝试先重新握手。
    _forceAuth = true;

    // 用户在这次尝试还在飞的时候点过「重试」：现在它失败了，立刻兑现，
    // 不进退避——否则点击就等于被吞掉（这正是「点重连没反应」的手感）。
    if (_retryNow) {
      _retryNow = false;
      _retryTimer?.cancel();
      _retryTimer = null;
      _reconnecting = false;
      _attempt = 0;
      unawaited(_connect());
      return;
    }

    final shift = _attempt < 6 ? _attempt : 6;
    final backoff = 500 * (1 << shift);
    final millis = min(kMaxReconnectDelay.inMilliseconds, backoff);
    _attempt += 1;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(milliseconds: millis), () {
      _retryTimer = null;
      _reconnecting = false;
      unawaited(_connect());
    });
  }

  /// 用户点「重试」：扔掉退避和旧凭据，立刻再连一次。
  ///
  /// 不能因为「好像还连着」就返回：DSH 重启后这条 socket 往往是半死的——
  /// 收不到 close 帧，`_socket` 仍然非空，而用户点的正是这种情况。
  void reconnectNow() {
    if (_closed) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    _reconnecting = false;
    _attempt = 0;
    // 用户主动重试＝怀疑旧凭据失效（DSH 重启最常见），强制重新握手。
    _forceAuth = true;
    onLinkAttempt?.call();
    if (_connecting) {
      // 有一次连接正在飞：等它结束立刻再来一次，别把这次点击静默吞掉。
      _retryNow = true;
      return;
    }
    _dropSocket();
    unawaited(_connect());
  }

  Future<void> _shutdown() async {
    await _teardown();
    onClosed();
  }

  void dispose() {
    unawaited(_teardown());
    onClosed();
    if (!_controller.isClosed) unawaited(_controller.close());
  }

  Future<void> _teardown() async {
    if (_closed) return;
    _closed = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    final sub = _socketSub;
    _socketSub = null;
    final socket = _socket;
    _socket = null;
    await sub?.cancel();
    await socket?.close();
  }
}

Uri _webSocketUri(String base) {
  final uri = Uri.parse(base);
  return uri.replace(
    scheme: uri.scheme == 'http' ? 'ws' : 'wss',
    path: kRemoteMuxPath,
    query: '',
    fragment: '',
  );
}

DshSocket _connectWebSocket(Uri uri, Map<String, String> headers) {
  if (kIsWeb) {
    // 浏览器 WebSocket API 不允许自定义头；本项目只发 Android，这里只是不崩。
    return _ChannelSocket(WebSocketChannel.connect(uri));
  }
  return _ChannelSocket(
    IOWebSocketChannel.connect(
      uri,
      headers: headers,
      pingInterval: const Duration(seconds: 30),
      connectTimeout: const Duration(seconds: 15),
    ),
  );
}

/// 生产实现：把 `WebSocketChannel` 收窄成流层真正用到的三个动作。
class _ChannelSocket implements DshSocket {
  _ChannelSocket(this._channel);

  final WebSocketChannel _channel;

  @override
  Stream<dynamic> get stream => _channel.stream;

  @override
  void add(String data) => _channel.sink.add(data);

  @override
  Future<void> close() async {
    await _channel.sink.close();
  }
}

String? _deltaText(Map<String, Object?> value) {
  for (final key in const <String>['delta', 'chunk', 'text']) {
    final raw = value[key];
    final text = asText(raw);
    if (text != null) return text;
    final nested = asObjectMap(raw);
    final inner = asText(nested['text']) ?? asText(nested['delta']);
    if (inner != null) return inner;
  }
  return null;
}

String _preview(Map<String, Object?> value) {
  final text = value.toString();
  return text.length <= 200 ? text : '${text.substring(0, 200)}…';
}

/// 手搓 v4 形状的 id：rpcId 与 prompt 的 requestId 都用它。
///
/// 不引 uuid 依赖（本轮只允许加 web_socket_channel），16 字节随机 + 版本位足够。
String newDshRequestId() => newRequestId();
