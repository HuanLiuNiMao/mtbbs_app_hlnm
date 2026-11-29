import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:mtbbs/mcp/mcp.dart';
import 'package:mtbbs/widgets/common/toast_utils.dart'; // rootNavigatorKey（全局根 Overlay）

/// MCP 快捷开关弹窗 —— **任意页面可用**。
///
/// 两个入口共用这一份实现：
/// 1. Windows 自绘标题栏的「MCP 已开启」徽章（点击）
/// 2. Android 常驻通知（点通知 → 平台通道 → 这里）
///
/// （「我的」页顶部还有一个 MCP 快捷开关按钮，但它是**一键直接开/关**、
/// 不弹窗，见 `my_profile_page.dart`。）
///
/// 前两处都不属于某个具体页面——通知点击甚至可能发生在**冷启动首帧之前**，
/// 那时任何页面的 context 都不存在。因此统一通过 [rootNavigatorKey] 取根
/// Overlay，不依赖调用方 context（与 `showToast` 同一套全局 Overlay 思路）。
///
/// 根未就绪时先等一帧再取一次；仍取不到就静默放弃（启动极早期，无 UI 可依附）。
///
/// 弹窗内只保留**一个**开关控件（开关行），不另设同语义的主按钮（见 actions 注释）；
/// 右上角提供直达 `/settings/mcp` 的入口（与设置页「MCP 服务」分组同一份声明）。
Future<void> showMcpQuickDialog() async {
  // 防重入：冷启动可能存在「getPendingTap 补取」与「onNotificationTap 回调」
  // 双触发；热启动连点通知也会重复调用。这里保证同一时刻只弹一个，
  // 且 400ms 内的二次调用直接忽略（覆盖上述双触发窗口）。
  if (_isShowing) return;
  final now = DateTime.now();
  if (_lastShownAt != null &&
      now.difference(_lastShownAt!) < const Duration(milliseconds: 400)) {
    return;
  }

  _isShowing = true;
  try {
    final context = await _waitForRootContext();
    if (context == null) return;
    _lastShownAt = DateTime.now();
    await showDialog<void>(
      context: context,
      builder: (_) => const _McpQuickDialog(),
    );
  } finally {
    _isShowing = false;
  }
}

/// 是否正在显示（防重入）
bool _isShowing = false;

/// 上次弹出时间（防抖）
DateTime? _lastShownAt;

/// 等待全局根 Navigator 的 context 就绪。
///
/// 历史问题：点常驻通知后弹窗偶尔「打不开」。原因是原实现只等**一帧**
/// （`endOfFrame`），如果当时根 Navigator 尚未挂载（冷启动首帧、或热启动
/// 时 Activity 重建），一次取不到就直接 `return` 静默放弃 —— 用户看到的就是
/// 「点了没反应」。
///
/// 现在改为：先立即取一次，取不到则最多等待 [_maxWait]（约 2s），每帧重试，
/// 超时仍未就绪才真正放弃（极小概率，通常发生在引擎/首帧异常时）。
const int _maxWaitMs = 2000;
const int _retryIntervalMs = 16;

Future<BuildContext?> _waitForRootContext() async {
  final immediate = rootNavigatorKey.currentContext;
  if (immediate != null) return immediate;

  final deadline = DateTime.now().add(const Duration(milliseconds: _maxWaitMs));
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: _retryIntervalMs));
    final ctx = rootNavigatorKey.currentContext;
    if (ctx != null) return ctx;
  }
  return null;
}

/// 弹窗内容：状态一瞥 + 一键开/关
class _McpQuickDialog extends StatelessWidget {
  const _McpQuickDialog();

  @override
  Widget build(BuildContext context) {
    final controller = McpServerController.instance;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final cs = Theme.of(context).colorScheme;
        return AlertDialog(
          constraints: const BoxConstraints(maxWidth: 400),
          title: Row(
            children: [
              Icon(Icons.hub_outlined, size: 20, color: cs.primary),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('MCP 服务', style: TextStyle(fontSize: 16)),
              ),
              // 右上角：直达 MCP 设置（端口 / 令牌 / 能力开关 / 连通性测试）
              IconButton(
                icon: const Icon(Icons.settings_outlined, size: 20),
                tooltip: 'MCP 设置',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () {
                  // 先取出 router 再 pop：pop 之后本 context 即将失效
                  final router = GoRouter.of(context);
                  Navigator.of(context).pop();
                  router.push('/settings/mcp');
                },
              ),
              const SizedBox(width: 4),
              IconButton(
                icon: const Icon(Icons.close, size: 20),
                tooltip: '关闭',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
          // 状态行可能含多行错误串 / 端点地址：content 可滚动，避免溢出
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _statusRow(cs, controller),
                const SizedBox(height: 12),
                Divider(height: 1, color: cs.outlineVariant),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '启用 MCP 服务',
                        style: TextStyle(fontSize: 14, color: cs.onSurface),
                      ),
                    ),
                    Switch(
                      value: controller.enabled,
                      onChanged: (v) => controller.setEnabled(v),
                    ),
                  ],
                ),
                Text(
                  '默认仅监听本机 127.0.0.1；可在设置中允许非本机连接',
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                // 悬浮球开关：从这里就能把球收起来，不必进设置页。
                // 球本身就是这个弹窗的入口，「点进来能关」才符合直觉。
                _floatingBallRow(cs, controller),
              ],
            ),
          ),
          // 只有「关闭窗口」：开/关由上面的开关承载，不再另设一个同一语义的
          // 主按钮（两处都能开关 = 用户看到两套入口）
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭窗口'),
            ),
          ],
        );
      },
    );
  }

  /// 悬浮球开关行。
  ///
  /// - 服务未开：整行置灰不可点（球代表「MCP 运行中」，服务没开挂着也没意义）
  /// - 开启后若没授权，跳系统授权页，回来自动补显示
  Widget _floatingBallRow(ColorScheme cs, McpServerController c) {
    final canToggle = c.enabled;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 4),
        Divider(height: 1, color: cs.outlineVariant),
        Row(
          children: [
            Expanded(
              child: Text(
                '悬浮球',
                style: TextStyle(
                  fontSize: 14,
                  color: canToggle ? cs.onSurface : cs.onSurfaceVariant,
                ),
              ),
            ),
            Switch(
              value: c.floatingBallEnabled,
              onChanged: canToggle ? (v) => _toggleBall(c, v) : null,
            ),
          ],
        ),
        Text(
          canToggle
              ? '开着时可在其他应用上方点到；长按球也能关掉 MCP'
              : '开启 MCP 服务后才能使用',
          style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
        ),
      ],
    );
  }

  /// 切换悬浮球开关。
  ///
  /// 开：没授权就直接拉起系统授权页，并在这里轮询等授权生效后自动把球补上去
  /// （与设置页同一套体验：不让用户回来再点一次）。
  /// 关：直接收起，不动 MCP 服务。
  Future<void> _toggleBall(McpServerController c, bool value) async {
    if (!value) {
      await c.setFloatingBallEnabled(false);
      showToast('悬浮球已关闭');
      return;
    }
    if (!await McpFloatingBall.hasPermission()) {
      await McpFloatingBall.requestPermission();
      // 拉起系统页后本弹窗会被遮住，不能用 context（不安全）；
      // 授权回来后由 main.dart 的 生命周期观察者拿到 resumed 并自动补显示。
      final granted = await _waitOverlayPermission();
      if (!granted) {
        showToast('还没有授予悬浮窗权限，可稍后再试');
        return;
      }
    }
    final ok = await c.setFloatingBallEnabled(true);
    showToast(ok ? '悬浮球已开启' : '悬浮球没能显示，请确认悬浮窗权限');
  }

  /// 等系统授权页返回后权限生效（典型 1‒2 次，最多约 3 秒）。
  Future<bool> _waitOverlayPermission() async {
    for (var i = 0; i < 12; i++) {
      if (await McpFloatingBall.hasPermission()) return true;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return McpFloatingBall.hasPermission();
  }

  /// 状态行：状态点 + 文案（运行中附带端点，便于直接复制给 AI 客户端）
  Widget _statusRow(ColorScheme cs, McpServerController c) {
    final (color, label) = switch (c.status) {
      McpServerStatus.running => (cs.primary, '运行中'),
      McpServerStatus.starting => (cs.tertiary, '启动中…'),
      McpServerStatus.error => (cs.error, '启动失败'),
      McpServerStatus.stopped => (cs.outline, '已停止'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: color, shape: BoxShape.circle),
            ),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
            if (c.isRunning) ...[
              const SizedBox(width: 8),
              Text(
                '${c.enabledToolCount}/${c.totalToolCount} 个工具',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
        const SizedBox(height: 4),
        Text(switch (c.status) {
          McpServerStatus.error => c.lastError ?? '未知错误',
          McpServerStatus.running => c.endpointUrl,
          McpServerStatus.starting => '正在绑定 127.0.0.1:${c.port}…',
          McpServerStatus.stopped => '开启后 AI 客户端才能连接',
        }, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        if (!c.hasToken)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '尚无访问令牌，连接会被拒绝（点右上角进设置新建）',
              style: TextStyle(fontSize: 12, color: cs.error),
            ),
          ),
      ],
    );
  }
}
