import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:mtbbs/core/app/runtime/app_capabilities.dart';
import 'package:mtbbs/core/utils/db/database_helper.dart';
import 'package:mtbbs/core/utils/logger.dart';
import 'package:mtbbs/mcp/mcp_authenticator.dart';
import 'package:mtbbs/mcp/mcp_floating_ball.dart';
import 'package:mtbbs/mcp/mcp_self_test.dart';
import 'package:mtbbs/mcp/mcp_status_notice.dart';
import 'package:mtbbs/mcp/mcp_token.dart';
import 'package:mtbbs/mcp/mcp_types.dart';
import 'package:mtbbs/mcp/tools/mcp_tool_registry.dart';
import 'package:mtbbs/mcp/tools/mcp_tools_navigation.dart';

/// MCP 服务运行状态
enum McpServerStatus { stopped, starting, running, error }

/// MCP 服务控制器 —— 唯一的状态源与生命周期管理者。
///
/// 隔离设计：
/// - 未启用时**不绑定任何端口**，不注册任何工具，对现有功能零影响；
/// - 只读工具复用 `lib/api/**/export.dart` 与 `ApiService().dio`，不新增解析层；
/// - 所有异常在工具边界被吞掉并转成 JSON-RPC error，不会向上冒泡到 UI。
///
/// 安全设计：
/// - 默认只绑 `127.0.0.1`、仅接受回环连接；开启「允许非本机连接」后才监听所有网卡
///   （此时仍需 Bearer 令牌，且 DNS-rebinding 的 Host 白名单扩为本机各 IPv4 / 主机名）；
/// - 复用 SDK 的 DNS rebinding 防护（Host / Origin 白名单）；
/// - 必须携带本机生成的 Bearer token；
/// - 出站数据统一过 `McpSanitizer`；
/// - 单次调用 30s 硬超时（见 [McpToolRegistry.callTimeout]）。
class McpServerController extends ChangeNotifier {
  McpServerController._();
  static final McpServerController instance = McpServerController._();

  static const int defaultPort = 8765;
  static const int minPort = 1024;
  static const int maxPort = 65535;
  static const String endpointPath = '/mcp';

  /// 回环地址：`允许非本机连接` 关闭时**只**监听它（默认）
  static const String loopbackHost = '127.0.0.1';

  /// 监听所有网卡：开启「允许非本机连接」时使用
  static const String anyHost = '0.0.0.0';

  /// DNS-rebinding 防护的 Host 白名单基础项（回环写法）；
  /// 局域网访问开启时再补上本机各 IPv4 与主机名。
  static const Set<String> _baseAllowedHosts = {'127.0.0.1', 'localhost'};

  static const String _kEnabled = 'mcpEnabled';
  static const String _kPort = 'mcpPort';
  static const String _kTokens = 'mcpTokens';
  static const String _kDisabledGroups = 'mcpDisabledGroups';
  static const String _kAllowRemote = 'mcpAllowRemote';

  /// 允许 AI 跨站点访问（默认关闭，需用户手动开启）
  static const String _kAllowCrossSite = 'mcpAllowCrossSite';

  /// 允许 AI 切换用户视角（默认关闭，需用户手动开启）
  static const String _kAllowAccountSwitch = 'mcpAllowAccountSwitch';

  /// 旧版单令牌键（首次运行迁移为"默认令牌"，保住已配置的客户端）
  static const String _kLegacyToken = 'mcpToken';

  // ── 悬浮球（实现来自 Bin 的 FloatingWindowButton，见 McpFloatingBall）──
  /// 悬浮球开关。**独立于服务开关**：服务常在后台跑一整天，若一开服务就
  /// 强行在屏幕上顶个球，等于替用户决定「我要一直看到它」。
  static const String _kBallEnabled = 'mcpFloatingBallEnabled';
  static const String _kBallColor = 'mcpFloatingBallColor';

  /// 闲置多少秒后自动贴边收起；0 = 不自动收起
  static const String _kBallIdleSeconds = 'mcpFloatingBallIdleSeconds';

  bool _loaded = false;
  bool _enabled = false;
  bool _allowRemote = false;

  /// 跨站点是公开信息，默认开启（用户可在设置中关闭）
  bool _allowCrossSite = true;

  /// 用户身份是敏感信息，默认关闭（需用户手动开启）
  bool _allowAccountSwitch = false;
  int _port = defaultPort;
  final List<McpToken> _tokens = [];

  /// 悬浮球是否开启（与 [_enabled] 无关）
  bool _ballEnabled = false;

  /// 悬浮球颜色（0xAARRGGBB）
  int _ballColor = McpFloatingBall.defaultColor.toARGB32();

  /// 闲置收起秒数，0 = 不自动收起
  int _ballIdleSeconds = McpFloatingBall.defaultIdleSeconds;

  /// 对外展示/连接的地址（开启局域网访问后为本机局域网 IP；否则回环）
  String _advertisedHost = loopbackHost;

  /// 分组 → 工具数（静态：工具清单不随运行时变化）
  static final Map<McpToolGroup, int> _toolCounts =
      McpToolRegistry.toolCountByGroup();
  final Set<McpToolGroup> _disabledGroups = {
    for (final g in McpToolGroup.values)
      if (!g.defaultEnabled) g,
  };

  McpServerStatus _status = McpServerStatus.stopped;
  String? _lastError;
  int? _boundPort;
  StreamableMcpServer? _server;

  McpAccountInfoProvider _accountInfo = () => const McpAccountInfo.guest();
  McpPageOpener? _openPage;

  // ==================== 只读状态 ====================

  DatabaseHelper get _db => DatabaseHelper.instance;

  bool get enabled => _enabled;
  int get port => _port;

  /// 是否允许非本机（局域网）连接。默认 false = 只监听回环 127.0.0.1。
  bool get allowRemote => _allowRemote;

  /// 是否允许 AI 传入 `site` 读取其它已配置站点。默认 true（公开信息）。
  bool get allowCrossSite => _allowCrossSite;

  /// 是否允许 AI 传入 `account` 以该站点其它已登录账号读取。默认 false。
  bool get allowAccountSwitch => _allowAccountSwitch;

  /// 用户创建的访问令牌（可多个，像 API Key 一样管理）
  List<McpToken> get tokens => List.unmodifiable(_tokens);

  // ── 悬浮球（实现来自 Bin 的 FloatingWindowButton，见 McpFloatingBall）──
  /// 悬浮球开关。默认关闭：没主动开启时不应该有东西盖在别人应用上面。
  bool get floatingBallEnabled => _ballEnabled;

  /// 悬浮球颜色
  Color get floatingBallColor => Color(_ballColor);

  /// 闲置收起秒数，0 = 不自动收起
  int get floatingBallIdleSeconds => _ballIdleSeconds;

  /// 是否已有可用令牌：没有令牌时所有连接都会被拒绝
  bool get hasToken => _tokens.isNotEmpty;

  McpServerStatus get status => _status;
  String? get lastError => _lastError;
  bool get isRunning => _status == McpServerStatus.running;

  /// 实际监听端口（未运行时为配置端口）
  int get activePort => _boundPort ?? _port;

  String get endpointUrl => 'http://$_advertisedHost:$activePort$endpointPath';

  /// 本机自检恒用回环地址（不受局域网开关影响，避免防火墙 / 网卡干扰）
  String get loopbackEndpointUrl =>
      'http://$loopbackHost:$activePort$endpointPath';

  /// 实际监听地址：默认仅回环；开启「允许非本机连接」后监听所有网卡
  String get bindHost => _allowRemote ? anyHost : loopbackHost;

  bool isGroupEnabled(McpToolGroup group) => !_disabledGroups.contains(group);

  Set<McpToolGroup> get disabledGroups => Set.unmodifiable(_disabledGroups);

  /// 已开启分组的工具数 / 全部工具数（工具常驻注册，关闭的只是调用被拒）
  int get enabledToolCount => _toolCounts.entries
      .where((e) => isGroupEnabled(e.key))
      .fold(0, (sum, e) => sum + e.value);

  int get totalToolCount => _toolCounts.values.fold(0, (sum, v) => sum + v);

  // ==================== 启动 / 生命周期 ====================

  /// 绑定登录态快照（由 `main.dart` 注入，避免依赖 UI Provider 生命周期）
  void bindAccountInfo(McpAccountInfoProvider provider) {
    _accountInfo = provider;
  }

  /// 绑定 App 页面导航（由 `main.dart` 在路由创建后注入；MCP 层不直接依赖 UI）
  void bindNavigator(McpPageOpener opener) {
    _openPage = opener;
  }

  /// 读取持久化配置；仅在启用时才启动服务。
  Future<void> bootstrap() async {
    await load();
    if (!_enabled || isRunning) return;
    await start();
    // 刚重启时上一个实例可能尚未释放端口，稍后重试一次
    if (!isRunning) {
      await Future.delayed(const Duration(milliseconds: 1200));
      await start();
    }
  }

  Future<void> load() async {
    if (_loaded) return;
    _enabled = (await _db.getSettingBool(_kEnabled)) ?? false;
    _port = ((await _db.getSettingInt(_kPort)) ?? defaultPort).clamp(
      minPort,
      maxPort,
    );
    _allowRemote = (await _db.getSettingBool(_kAllowRemote)) ?? false;
    _allowCrossSite = (await _db.getSettingBool(_kAllowCrossSite)) ?? true;
    _allowAccountSwitch =
        (await _db.getSettingBool(_kAllowAccountSwitch)) ?? false;
    _ballEnabled = (await _db.getSettingBool(_kBallEnabled)) ?? false;
    _ballColor =
        (await _db.getSettingInt(_kBallColor)) ??
        McpFloatingBall.defaultColor.toARGB32();
    _ballIdleSeconds =
        ((await _db.getSettingInt(_kBallIdleSeconds)) ??
                McpFloatingBall.defaultIdleSeconds)
            .clamp(0, McpFloatingBall.maxIdleSeconds);

    await _loadTokens();

    final raw = await _db.getSetting(_kDisabledGroups);
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List<dynamic>;
        final parsed = <McpToolGroup>{};
        for (final id in list) {
          final group = McpToolGroup.fromId(id.toString());
          if (group != null) parsed.add(group);
        }
        _disabledGroups
          ..clear()
          ..addAll(parsed);
      } catch (_) {}
    }

    _loaded = true;
    notifyListeners();
  }

  /// 备份导入后重新装载持久化配置（`load()` 带 `_loaded` 幂等锁，
  /// 导入完直接调 `load()` 不会重读）。
  ///
  /// 端口/局域网开关变更需要重建 socket，故运行中会重启；令牌与分组
  /// 由 `serverFactory` 按请求读取，下一次请求即生效。
  Future<void> reloadFromStorage() async {
    final wasEnabled = _enabled;
    final oldPort = _port;
    final oldRemote = _allowRemote;
    _loaded = false;
    await load();
    if (!wasEnabled) {
      // 之前未启用：导入的配置里若要求启用，这里不自动开启，
      // 由用户在设置页手动打开（避免备份包静默开启监听端口）。
      _enabled = false;
      await _db.setSettingBool(_kEnabled, false);
      notifyListeners();
      return;
    }
    if (_server != null && (_port != oldPort || _allowRemote != oldRemote)) {
      await stop();
      await start();
    }
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    if (_enabled == value) return;
    _enabled = value;
    await _db.setSettingBool(_kEnabled, value);
    notifyListeners();
    if (value) {
      await start();
      // 开启 MCP → 若用户上次开着悬浮球，把它恢复出来。
      // 弹窗里的开关与「我的」页一键开关都走这里，因此两处行为一致。
      if (_ballEnabled) await _showBallIfPossible();
    } else {
      // 停止 MCP → 悬浮球自动收起（不改用户的开关开关），
      // 下次开启 MCP 时自动回来。球代表「MCP 正在运行」，
      // 服务停了还挂着一个点不通的球只会让人以为还在跑。
      await stop();
      await McpFloatingBall.hide();
    }
  }

  /// 尽力把球挂上去（无权限 / 没开就什么都不做）。
  ///
  /// 与 [restoreFloatingBall] 区别：不回写开关、不报错，用于「服务刚开启」这种
  /// 已有其他反馈渠道的场景。
  Future<void> _showBallIfPossible() async {
    if (!await McpFloatingBall.hasPermission()) return;
    if (await McpFloatingBall.isShowing()) return;
    await McpFloatingBall.show(
      color: floatingBallColor,
      idleSeconds: _ballIdleSeconds,
    );
  }

  Future<void> start() async {
    if (_server != null) return;

    _status = McpServerStatus.starting;
    _lastError = null;
    notifyListeners();

    try {
      // 局域网访问：解析本机 IPv4 作为对外地址，并补进 DNS-rebinding 的 Host 白名单
      final lanIps = _allowRemote ? await _localIPv4s() : const <String>[];
      _advertisedHost = _allowRemote && lanIps.isNotEmpty
          ? lanIps.first
          : loopbackHost;
      final allowedHosts = {
        ..._baseAllowedHosts,
        if (_allowRemote) ...lanIps,
        if (_allowRemote) ..._localHostnames(),
      };

      final server = StreamableMcpServer(
        serverFactory: (sessionId) => McpToolRegistry.createServer(
          isGroupEnabled: isGroupEnabled,
          accountInfo: () => _accountInfo(),
          openPage: _openPage,
          allowCrossSite: _allowCrossSite,
          allowAccountSwitch: _allowAccountSwitch,
        ),
        host: bindHost,
        port: _port,
        path: endpointPath,
        enableDnsRebindingProtection: true,
        allowedHosts: allowedHosts,
        // 刻意**不传** allowedOrigins：显式传集合时 SDK 要求 Origin 字符串
        // 精确相等（含端口），于是 Trae 这类 Chromium 系客户端发来的
        // `http://127.0.0.1:8765` 会被 DNS rebinding 防护判为非法并返回 403，
        // 客户端只表现为一句 "list tools failed"，极难排查（见 docs/07 #63）。
        // 不传时 SDK 退化为「Origin 的 host 必须属于 allowedHosts」，
        // 即任意端口的回环 Origin 均放行，安全性等价：
        // 非回环 Origin 照样被拒，且 Host 校验与 Bearer 令牌两层防护仍在。
        enableJsonResponse: true,
        authenticator: (request) => McpAuthenticator.authorize(
          request,
          _tokens.map((t) => t.value),
          allowRemote: _allowRemote,
        ),
      );
      await server.start();
      _server = server;
      _boundPort = server.boundPort;
      _status = McpServerStatus.running;
      AppLogger.i(
        'MCP',
        '服务已启动 $endpointUrl${_allowRemote ? '（已允许非本机连接）' : ''}',
      );
      // Android / 鸿蒙：通知栏常驻状态，让用户明确 MCP 正在运行
      unawaited(McpStatusNotice.show(endpointUrl));
    } catch (e) {
      _server = null;
      _boundPort = null;
      _advertisedHost = loopbackHost;
      _status = McpServerStatus.error;
      _lastError = _describeStartError(e);
      // 平台根本没有 dart:io 网络能力时，后续重试也不会成功；直接关闭入口。
      if (e is UnsupportedError || e is UnimplementedError) {
        AppCapabilities.disable(AppCapability.mcpServer);
      }
      AppLogger.e('MCP', '服务启动失败: $e');
    }
    notifyListeners();
  }

  /// 本机主机名（供 Host 白名单，允许客户端用 `http://<主机名>:port` 连接）；
  /// 取不到时返回空列表，不影响启动。
  List<String> _localHostnames() {
    try {
      final name = Platform.localHostname;
      return name.isEmpty ? const [] : [name];
    } catch (_) {
      return const [];
    }
  }

  /// 列出本机非回环 IPv4 地址（局域网访问时用于对外展示与 Host 白名单）
  Future<List<String>> _localIPv4s() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      return [
        for (final i in interfaces)
          for (final a in i.addresses) a.address,
      ];
    } catch (e) {
      AppLogger.w('MCP', '枚举本机网卡失败: $e');
      return const [];
    }
  }

  /// 把启动失败翻译成可操作提示（最常见的是端口被占用）
  String _describeStartError(Object e) {
    if (e is SocketException) {
      return '端口 $_port 无法监听：可能有另一个实例仍在占用，'
          '请关闭其他实例或改用其它端口'
          '（${e.osError?.message ?? e.message}）';
    }
    return e.toString();
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _boundPort = null;
    _advertisedHost = loopbackHost;
    _status = McpServerStatus.stopped;
    _lastError = null;
    notifyListeners();
    unawaited(McpStatusNotice.hide());
    if (server == null) return;
    try {
      await server.stop();
      AppLogger.i('MCP', '服务已停止');
    } catch (e) {
      AppLogger.w('MCP', '停止服务失败: $e');
    }
  }

  // ==================== 配置写入 ====================

  /// 端口变更：运行中则重启服务
  Future<void> setPort(int value) async {
    final next = value.clamp(minPort, maxPort);
    if (next == _port) return;
    _port = next;
    await _db.setSettingInt(_kPort, next);
    notifyListeners();
    if (_server != null) {
      await stop();
      await start();
    }
  }

  /// 是否允许非本机（局域网）连接。
  ///
  /// 变更监听地址需重建 socket，故运行中会**重启服务**；令牌 / 能力开关不受影响。
  Future<void> setAllowRemote(bool value) async {
    if (_allowRemote == value) return;
    _allowRemote = value;
    await _db.setSettingBool(_kAllowRemote, value);
    notifyListeners();
    if (_server != null) {
      await stop();
      await start();
    }
  }

  /// 允许 AI 跨站点访问。
  ///
  /// 不涉及监听地址，无需重启服务：`serverFactory` 每请求重建，
  /// 下次 `tools/call` 就会带上新的权限与 schema。
  Future<void> setAllowCrossSite(bool value) async {
    if (_allowCrossSite == value) return;
    _allowCrossSite = value;
    await _db.setSettingBool(_kAllowCrossSite, value);
    notifyListeners();
  }

  /// 允许 AI 以其它已登录账号的视角读取（只读，不写数据）。
  Future<void> setAllowAccountSwitch(bool value) async {
    if (_allowAccountSwitch == value) return;
    _allowAccountSwitch = value;
    await _db.setSettingBool(_kAllowAccountSwitch, value);
    notifyListeners();
  }

  // ==================== 悬浮球 ====================
  // 实现来自 Bin 的 FloatingWindowButton（见 McpFloatingBall）。

  /// 开 / 关悬浮球。
  ///
  /// 与 MCP 服务开关**完全独立**：关服务不会收走球，开服务也不会凭空冒出球。
  /// 开启时若没有悬浮窗权限，这里**不静默失败**：把结果告诉调用方（设置页会
  /// 弹窗引导去授权）。
  Future<bool> setFloatingBallEnabled(bool value) async {
    // 先等配置装载完（同 restoreFloatingBall 的理由）：
    // 否则初始 _ballEnabled=false 且用户点的也是 false 时会提前 return。
    await load();
    if (_ballEnabled == value) {
      // 值没变，但可能是「上次开着、球却因为没权限没出现」的状态：
      // 用户此时点开关是希望它出来，因此 true 仍要尝试一次显示，
      // 而不是直接返回 true 让 UI 显示"已开启"却没球。
      if (!value) return true;
    } else {
      _ballEnabled = value;
      await _db.setSettingBool(_kBallEnabled, value);
      notifyListeners();
    }
    if (!value) {
      await McpFloatingBall.hide();
      return true;
    }
    if (!await McpFloatingBall.hasPermission()) {
      // 记下「用户想要球」这个意图，但不强行跳授权页，
      // 由设置页在用户点亮开关后立即引导，避免在后台自己弹系统页面。
      return false;
    }
    final shown = await McpFloatingBall.show(
      color: floatingBallColor,
      idleSeconds: _ballIdleSeconds,
    );
    if (!shown) {
      // 权限有、却 addView 失败（ROM 限制 / 服务被禁用等）：把开关回退为关，
      // 避免设置页显示"已开启"而屏幕上什么都没有 —— 这类"假开启"最难排查。
      _ballEnabled = false;
      await _db.setSettingBool(_kBallEnabled, false);
      notifyListeners();
    }
    return shown;
  }

  /// 悬浮球颜色（立即生效，无需重启）
  Future<void> setFloatingBallColor(Color value) async {
    final argb = value.toARGB32();
    if (_ballColor == argb) return;
    _ballColor = argb;
    await _db.setSettingInt(_kBallColor, argb);
    notifyListeners();
    await McpFloatingBall.setColor(value);
  }

  /// 闲置收起秒数（0 = 不自动收起）
  Future<void> setFloatingBallIdleSeconds(int value) async {
    final next = value.clamp(0, McpFloatingBall.maxIdleSeconds);
    if (_ballIdleSeconds == next) return;
    _ballIdleSeconds = next;
    await _db.setSettingInt(_kBallIdleSeconds, next);
    notifyListeners();
    await McpFloatingBall.setIdleSeconds(next);
  }

  /// 启动时恢复悬浮球（由 `main.dart` 在首帧后调用）。
  ///
  /// 仅在「用户上次开着 + 权限仍在」时才会真的显示；权限被系统撤销时
  /// 自动把开关回写为关，避免设置页显示「已开启」但屏幕上什么都没有。
  Future<void> restoreFloatingBall() async {
    // 等配置装载完成：`main.dart` 里 bootstrap() 是 unawaited 起的，
    // 首帧回调可能比 load() 先跑到这里 —— 那时 _ballEnabled 还是默认
    // false，会直接 return，表现就是「上次开着悬浮球，这次启动什么也没有」。
    await load();
    if (!_ballEnabled) return;
    // 球代表「MCP 正在运行」，所以必须同时要求服务处于开启状态。
    //
    // setEnabled(false) 只是 hide() 球、**不回写 _ballEnabled**（那是用户的
    // 开关意图，留着下次开启时自动恢复）。于是若只看 _ballEnabled，关掉 MCP
    // 后重启 App / 从后台回前台，球就会凭空冒出来 —— 而此时 MCP 根本没跑，
    // 点它只会得到一个连不上的服务。这里补一道 _enabled 判断即可。
    if (!_enabled) return;
    if (!await McpFloatingBall.hasPermission()) {
      _ballEnabled = false;
      await _db.setSettingBool(_kBallEnabled, false);
      notifyListeners();
      return;
    }
    await McpFloatingBall.show(
      color: floatingBallColor,
      idleSeconds: _ballIdleSeconds,
    );
  }

  /// 确保悬浮球在屏幕上（幂等）。
  Future<bool> ensureFloatingBall({bool silent = false}) async {
    await load();
    if (!await McpFloatingBall.hasPermission()) {
      if (!silent) {
        _ballEnabled = false;
        await _db.setSettingBool(_kBallEnabled, false);
        notifyListeners();
      }
      return false;
    }
    final shown = await McpFloatingBall.show(
      color: floatingBallColor,
      idleSeconds: _ballIdleSeconds,
    );
    if (!shown && !silent) {
      _ballEnabled = false;
      await _db.setSettingBool(_kBallEnabled, false);
      notifyListeners();
    }
    return shown;
  }

  /// 从系统授权页返回后调用（幂等 + 静默）。
  Future<void> recheckFloatingBall() async {
    await load();
    if (!_ballEnabled) return;
    // 同 restoreFloatingBall：球代表「MCP 正在运行」，服务没开就不该挂球。
    // 从后台回前台也会走这里，不加这道判断的话，关掉 MCP 后再切回 App，
    // 球同样会凭空冒出来。
    if (!_enabled) return;
    if (await McpFloatingBall.isShowing()) return;
    await ensureFloatingBall(silent: true);
  }

  // ==================== 访问令牌管理 ====================

  Future<void> _loadTokens() async {
    final raw = await _db.getSetting(_kTokens);
    if (raw != null && raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw) as List<dynamic>;
        _tokens
          ..clear()
          ..addAll(
            list.map((e) => McpToken.fromJson(e as Map<String, dynamic>)),
          );
      } catch (_) {}
    }
    if (_tokens.isNotEmpty) return;

    // 旧版单令牌迁移：保住用户已经配置好的客户端
    final legacy = await _db.getSetting(_kLegacyToken);
    if (legacy == null || legacy.isEmpty) return;
    _tokens.add(
      McpToken(
        id: _newTokenId(),
        value: legacy,
        note: '默认令牌',
        createdAt: DateTime.now(),
      ),
    );
    await _persistTokens();
    await _db.deleteSetting(_kLegacyToken);
    AppLogger.i('MCP', '旧版令牌已迁移为「默认令牌」');
  }

  /// 新建令牌（值由 App 生成，用户只填备注）
  Future<McpToken> createToken({String note = ''}) async {
    final token = McpToken(
      id: _newTokenId(),
      value: McpAuthenticator.generateToken(),
      note: note.trim().isEmpty ? McpToken.fallbackNote : note.trim(),
      createdAt: DateTime.now(),
    );
    _tokens.add(token);
    await _persistTokens();
    AppLogger.i('MCP', '已创建访问令牌「${token.note}」');
    return token;
  }

  /// 刷新令牌值（id 与备注保持不变），返回刷新后的令牌
  Future<McpToken> refreshToken(String id) async {
    final index = _tokens.indexWhere((t) => t.id == id);
    if (index < 0) throw ArgumentError('令牌不存在');
    final next = _tokens[index].copyWith(
      value: McpAuthenticator.generateToken(),
    );
    _tokens[index] = next;
    await _persistTokens();
    AppLogger.i('MCP', '已刷新访问令牌「${next.note}」');
    return next;
  }

  Future<void> renameToken(String id, String note) async {
    final index = _tokens.indexWhere((t) => t.id == id);
    if (index < 0) return;
    final text = note.trim();
    _tokens[index] = _tokens[index].copyWith(
      note: text.isEmpty ? McpToken.fallbackNote : text,
    );
    await _persistTokens();
  }

  Future<void> deleteToken(String id) async {
    final before = _tokens.length;
    _tokens.removeWhere((t) => t.id == id);
    if (_tokens.length == before) return;
    await _persistTokens();
    AppLogger.i('MCP', '已删除访问令牌');
  }

  Future<void> _persistTokens() async {
    await _db.setSetting(
      _kTokens,
      jsonEncode(_tokens.map((t) => t.toJson()).toList()),
    );
    notifyListeners();
  }

  static String _newTokenId() =>
      'tk_${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';

  /// 开关某个能力分组。
  ///
  /// `serverFactory` 按请求创建 Server 实例，因此下一个请求即生效，
  /// 不需要重启服务（也不会断开已连接的客户端）。
  Future<void> setGroupEnabled(McpToolGroup group, bool enabled) async {
    final changed = enabled
        ? _disabledGroups.remove(group)
        : _disabledGroups.add(group);
    if (!changed) return;
    await _db.setSetting(
      _kDisabledGroups,
      jsonEncode(_disabledGroups.map((g) => g.id).toList()),
    );
    notifyListeners();
  }

  // ==================== 鉴权 ====================
  // 实现见 McpAuthenticator：回环来源校验 + Bearer 令牌 + 常量时间比较

  // ==================== 连通性自检 ====================

  bool _testing = false;
  McpSelfTestResult? _lastSelfTest;

  /// 是否正在自检（设置页用它显示进度）
  bool get testing => _testing;

  /// 最近一次自检结果（设置页用它显示结论）
  McpSelfTestResult? get lastSelfTest => _lastSelfTest;

  /// 真实走一遍 MCP 协议（listTools + 调一个工具），验证
  /// 端口 / Host-Origin 校验 / 令牌鉴权 / 工具执行四条链路。
  Future<McpSelfTestResult> selfTest() async {
    if (!isRunning) {
      return const McpSelfTestResult(ok: false, message: '服务未运行，请先开启 MCP 服务');
    }
    if (!hasToken) {
      return const McpSelfTestResult(
        ok: false,
        message: '尚未创建访问令牌：先在「访问令牌」里新建一个再测试',
      );
    }
    if (_testing) {
      return _lastSelfTest ??
          const McpSelfTestResult(ok: false, message: '正在测试中，请稍候…');
    }

    _testing = true;
    _lastSelfTest = null;
    notifyListeners();

    final result = await McpSelfTest.run(
      endpointUrl: loopbackEndpointUrl,
      token: _tokens.first.value,
    );
    _testing = false;
    _lastSelfTest = result;
    notifyListeners();
    return result;
  }
}
