import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:mtbbs/config/site_config.dart';
import 'package:mtbbs/config/notice_config.dart';
import 'package:mtbbs/config/toolbar_config.dart';
import 'package:mtbbs/core/utils/shortcut_helper.dart';
import 'package:mtbbs/core/utils/logger.dart';
import 'package:mtbbs/api/home/credit/export.dart' as credit_api;
import 'package:mtbbs/services/api_service.dart';
import 'package:mtbbs/services/thread_cache_service.dart';
import 'package:mtbbs/models/managed_item.dart';
import 'package:mtbbs/core/app/site/site_store.dart';
import 'package:mtbbs/core/app/site/session_registry.dart';
import 'package:mtbbs/core/app/assets/avatar_url.dart';
import 'package:mtbbs/core/app/assets/avatar_redirect_store.dart';
import 'package:mtbbs/core/app/runtime/default_config.dart';
import 'package:mtbbs/core/app/runtime/stagger_queue.dart' as stagger_queue;
import 'package:mtbbs/core/parser/bbcode2html/bbcode2html.dart';
import 'package:mtbbs/core/settings/settings_repository.dart';
import 'package:mtbbs/core/utils/cache_utils.dart';
import 'package:mtbbs/core/utils/db/database_helper.dart';
import 'package:mtbbs/core/app/app_data_files.dart';
import 'package:mtbbs/core/utils/content_filter.dart';
import 'package:mtbbs/core/utils/frequent_order.dart';
import 'package:mtbbs/models/backup/backup_item.dart';
import 'package:mtbbs/models/settings/app_settings.dart';
import 'package:mtbbs/models/settings/backup_settings.dart';
import 'package:mtbbs/services/backup/backup_settings_store.dart';
import 'package:mtbbs/models/settings/settings_defaults.dart'
    as settings_defaults;
import 'package:mtbbs/models/settings/site_settings.dart';
import 'package:mtbbs/platform/optional/secure_store.dart';
import 'package:mtbbs/services/backup/backup_service.dart';
import 'package:mtbbs/services/backup/backup_scheduler.dart';
import 'package:mtbbs/services/backup/backup_web_client.dart';
import 'package:mtbbs/config/update_config.dart';
import 'package:mtbbs/services/update_service.dart';

part 'settings_provider_accessors.dart';
part 'settings_provider_backup.dart';
part 'settings_provider_content.dart';
part 'settings_provider_managed_lists.dart';
part 'settings_provider_sites.dart';
part 'settings_provider_persistence.dart';

/// 设置管理 — 统一通过 [DatabaseHelper] 持久化
class SettingsProvider extends ChangeNotifier {
  double _fontSize = 16;
  List<ManagedItem> _guideTabs = settings_defaults.defaultGuideTabs();

  /// 首页区块（顺序 + 显隐 + 默认展开）
  List<ManagedItem> _homeSections = settings_defaults.defaultHomeSections();
  int _currentSiteIndex = 0;

  /// 默认启动 Tab (0=首页, 1=导读, 2=社区, 3=我的)
  int _defaultTabIndex = 0;

  /// Android 返回键在默认页的「双击退出」（默认开；关闭后按一次返回即退出）
  bool _doubleBackExit = true;

  /// 自定义快捷键（key = 动作ID, value = 按键字符串, 如 "Ctrl+T"）
  Map<String, String> _shortcuts = Map.from(ShortcutHelper.defaults);

  /// 全局禁用的 BBCode 样式标签
  Set<String> _disabledBbcodeTags = <String>{};

  /// 自动识别并链接 URL
  bool _autoDetectUrls = true;

  /// 代码块折叠态最大行数；0 = 不限制
  int _codeBlockMaxLines = 18;

  /// 楼层内评分区最多显示条数；0 = 不限制
  int _ratingMaxRows = 10;

  /// 宽屏帖子页默认上下布局（false = 左右：主帖在左、评论在右）
  bool _threadWideVertical = false;

  /// 消息未读标记样式（隐藏 / 红点 / 数字）
  NoticeBadgeMode _noticeBadgeMode = NoticeBadgeMode.number;

  /// 是否检查新提醒（关掉后完全不请求，见 NoticeBadgeController）
  bool _noticeCheckEnabled = true;

  /// 计入底栏未读的分组 id（默认全部，见 notice_config 的 noticeGroups）
  Set<String> _noticeBadgeGroups = noticeGroupIds;

  /// 消息页 Tab（顺序 + 显隐）
  List<ManagedItem> _noticeTabs = settings_defaults.defaultNoticeTabs();

  /// 「常用项自动前排」：按使用次数把常用的 Tab 排到前面（默认开）
  bool _autoFrequentTabs = true;

  /// Tab 使用次数：scope → id → 次数（scope 见 [kTabUsageGuide] / [kTabUsageNotice]）
  Map<String, Map<String, int>> _tabUsage = {};

  /// 开发者选项是否已解锁（关于页图标连点解锁）。解锁后关于页图标单击即进入
  bool _developerMode = false;

  /// 「激进跟随更新」：开启后，本次更新新增的功能开关默认全部打开。
  ///
  /// 只影响「设置文档里没有该键」的项，也就是新增开关；用户已经存过值的
  /// 旧开关永远不会被它改动。
  bool _aggressiveFollowUpdates = false;

  /// 通用错峰间隔（毫秒），头像/预览等批量请求逐个放行
  int _staggerInterval = 40;

  /// 头像缓存天数（-1 表示永不过期），默认取自 cache.json
  int _avatarCacheDays = DefaultConfig.instance.cacheExpireDays.avatar;

  /// 表情缓存天数（-1 表示永不过期）
  int _emojiCacheDays = DefaultConfig.instance.cacheExpireDays.emoji;

  /// 帖子图片缓存天数（-1 表示永不过期）
  int _imageCacheDays = DefaultConfig.instance.cacheExpireDays.image;

  /// 勋章图片缓存天数（-1 表示永不过期）
  int _medalCacheDays = DefaultConfig.instance.cacheExpireDays.medal;

  /// 帖子自动缓存过期天数（下限 1，不提供「永不过期」）
  int _threadCacheDays = DefaultConfig.instance.threadCacheConfig.expireDays;

  /// 帖子自动缓存总开关（默认开启）。关闭后不再写入新缓存，
  /// 已有缓存仍可查看/管理。
  bool _threadCacheEnabled = true;

  /// 每帖保留的自动缓存正文版本数（默认 3）
  int _threadCacheMaxVersions = ThreadCacheService.defaultMaxVersions;

  /// 单帖最大缓存大小（KB，默认取自 cache.json，当前 128 KB）
  int _threadCacheMaxKB =
      DefaultConfig.instance.threadCacheConfig.maxBytesPerThread ~/ 1024;

  /// 「注入文件提供器」开关（默认关，见 docs/29）
  bool _docProviderEnabled = false;

  /// 用户自定义站点列表（持久化）
  List<Site> _sites = [];

  /// 备份/恢复设置（勾选项、Web 备份服务器、日志保留）
  BackupSettings _backup = BackupSettings.defaults();

  /// 工具栏项配置（全局，只排序+显隐）
  List<ManagedItem> _toolbarItems = defaultToolbarItems();

  /// 编辑器「自定义格式」列表（工具栏 customFormat 按钮弹出，可增删排序）
  List<ManagedItem> _customFormats = defaultCustomFormats();


  /// 工具栏快捷键（与 toolbarItems 分离持久化，key = item id）
  Map<String, String> _toolbarShortcuts = defaultToolbarShortcuts();

  /// 帖子页是否使用内嵌迷你编辑器（关闭则退回原全屏编辑器）
  bool _threadMiniEditor = true;

  /// 帖子迷你编辑器「常用语」（可增删排序；内容限 100 字）
  List<ManagedItem> _quickReplies = settings_defaults.defaultQuickReplies();

  // ==================== 编辑器配置 ====================

  /// 快照最短字数（低于此不保存）
  int _minSnapshotWordCount = 10;

  /// 自动保存间隔（秒）
  int _autoSaveInterval = 30;

  /// 每会话自动快照上限
  int _maxAutoSnapshots = 10;

  // ==================== 浏览历史配置 ====================

  /// 帖子插入格式（占位符如 {title}、{author}、{time}）
  String _historyFormatThread = '{title}';

  /// 用户插入格式（占位符如 {nickname}、{uid}）
  String _historyFormatUser = '{nickname}';

  /// 最大记录数
  int _historyMaxCount = 200;

  /// 历史记录标题格式 — 帖子
  String _historyTitleFormatThread = '{title} by:{author} {time}';

  /// 历史记录标题格式 — 用户
  String _historyTitleFormatUser = '{nickname}(UID={uid})';

  /// 历史记录标题格式 — 我的帖子
  String _historyTitleFormatMythread = '{typeLabel}(UID={uid}, 第{page}页)';

  /// 历史记录标题格式 — 回复
  String _historyTitleFormatReply = '{typeLabel}(UID={uid}, 第{page}页)';

  /// 主题模式
  ThemeMode _themeMode = ThemeMode.system;

  /// 主题种子色
  Color _seedColor = const Color(0xFF9E9E9E);

  /// 纯黑主题（仅深色模式下生效）
  bool _isPureBlackTheme = false;

  /// 预设主题色
  static const Map<String, Color> presetColors = {
    '纯白': Color(0xFF9E9E9E),
    '深紫': Colors.deepPurple,
    '亮蓝': Colors.blue,
    '青色': Colors.teal,
    '翠绿': Colors.green,
    '珊瑚': Color(0xFFFF6B6B),
  };

  static const String defaultFormula = '';

  static List<ManagedItem> defaultHomeSections() =>
      settings_defaults.defaultHomeSections();

  /// 读取区块的展开状态（缺字段视为折叠）
  static bool homeSectionExpanded(ManagedItem item) =>
      item.data?['expanded'] == true;

  static const tabLabels = settings_defaults.kSettingsTabLabels;

  // ==================== 数据库快捷引用 ====================

  DatabaseHelper get _db => DatabaseHelper.instance;

  /// 分层设置的唯一读写入口
  SettingsRepository get _settings => SettingsRepository.instance;

  /// 通知监听者（供 part 扩展复用，规避 @protected 限制）
  void _notify() => notifyListeners();

  bool _showAvatars = true;

  /// 头像尺寸策略（固定某一尺寸可提高头像缓存命中率），默认 middle
  AvatarSizeMode _avatarSizeMode = AvatarSizeMode.middle;

  /// 宽屏时帖子图片最大宽度（px），窄屏占满不受此限制；默认 600
  int _maxImageWidth = 600;

  /// 分享图正文最大高度（逻辑像素）：生成页勾选「截断」时生效
  int _shareImageMaxHeight = 8000;

  /// 「生成图片」只输出正文（不含作者信息 / 评分、页脚与定位信息），默认关
  bool _shareImageContentOnly = false;

  /// 编辑器启动自检（默认开启，关闭后跳过启动报错，无条件进入编辑器）
  bool _editorStartupCheck = true;

  /// 工具栏项被隐藏时，其快捷键是否仍然生效（默认开启）
  bool _toolbarShortcutWhenHidden = true;

  /// 是否显示编辑器悬浮窗（默认关）
  bool _editorFabEnabled = false;

  /// 悬浮窗是否仅在内置浏览器中出现（默认关）
  bool _editorFabBrowserOnly = false;

  /// 悬浮窗边长（逻辑像素，36–72）
  double _editorFabSize = 52;

  /// 拖动结束后多少秒自动贴边（0 = 不贴边）
  int _editorFabSnapSeconds = 3;

  /// 启动时自动检查更新（需构建注入更新源，且受 1 小时限流，见 UpdateService）
  bool _autoCheckUpdate = true;

  /// 用户选择的更新渠道；空串 = 跟随构建期注入的渠道（保持既有行为）。
  /// 见 [AdvancedSettings.updateChannel] 与 `UpdateService.effectiveChannel`。
  String _updateChannel = '';

  /// 用户跳过的新版本 tag（自动检查不再提示；'' = 未跳过）
  String _skippedUpdateVersion = '';

  /// 上次检查更新的时间（Unix 秒，0 = 从未检查）；自动检查 1 小时内不重复
  int _lastUpdateCheckAt = 0;

  // ==================== 内容过滤（个人主页主题 + 评论区） ====================
  /// 主页主题列表板块过滤：true = 屏蔽列表内板块（黑名单，默认）
  bool _threadFilterModeBlock = true;

  /// 板块过滤名单（黑名单时为要屏蔽的板块名；白名单时为仅保留的板块名）
  List<String> _threadFilterBoards = [];

  /// 主页主题列表标题关键词过滤（命中即隐藏，逗号/换行分隔，空 = 不过滤）
  List<String> _threadFilterKeywords = [];

  /// 评论屏蔽配置：开关 + 两种触发方式（仅隐藏贴 / 按板块）+ 屏蔽词。
  /// 持久化为 JSON（key = `commentFilter`），无内置默认词表。
  CommentFilterConfig _commentFilter = const CommentFilterConfig();

  // ==================== 留在类体内的成员 ====================
  //
  // 部分设置项 model（如 content_settings.dart / shortcut_settings.dart）
  // 通过回调类型间接持有 [SettingsProvider]，其所在库并未直接 import 本文件，
  // part 内的扩展成员对它们不可见，故以下 getter/setter 必须保留在类体中。

  double get fontSize => _fontSize;

  /// 代码块折叠态最大行数；0 = 不限制
  int get codeBlockMaxLines => _codeBlockMaxLines;

  /// 楼层内评分区最多显示条数；0 = 不限制
  int get ratingMaxRows => _ratingMaxRows;

  /// 宽屏帖子页默认上下布局（false = 左右）；帖子页顶栏切换只临时生效
  bool get threadWideVertical => _threadWideVertical;

  Set<String> get disabledBbcodeTags => Set.unmodifiable(_disabledBbcodeTags);
  bool get autoDetectUrls => _autoDetectUrls;
  int get historyMaxCount => _historyMaxCount;
  bool get editorStartupCheck => _editorStartupCheck;

  List<ManagedItem> get toolbarItems => List.unmodifiable(_toolbarItems);

  /// 编辑器「自定义格式」（可见项按列表顺序；工具栏 customFormat 面板读取）
  List<ManagedItem> get customFormats => List.unmodifiable(_customFormats);


  String shortcut(String action) =>
      _shortcuts[action] ?? ShortcutHelper.defaults[action] ?? '';

  String toolbarShortcut(String id) =>
      _toolbarShortcuts[id] ?? defaultToolbarShortcuts()[id] ?? '';

  Future<void> setShortcut(String action, String keyString) async {
    _shortcuts[action] = keyString;
    await _persistApp();
    notifyListeners();
  }

  Future<void> setAutoDetectUrls(bool enabled) async {
    _autoDetectUrls = enabled;
    await _persistApp();
    notifyListeners();
  }

  Future<void> setToolbarShortcut(String id, String keyString) async {
    _toolbarShortcuts[id] = keyString;
    await _persistApp();
    notifyListeners();
  }

  Future<void> setEditorStartupCheck(bool value) async {
    _editorStartupCheck = value;
    await _persistApp();
    notifyListeners();
  }

  /// 开关编辑器悬浮窗。
  ///
  /// 关掉时不清除其它三个子设置（大小 / 秒数 / 仅浏览器），
  /// 下次重新打开时用户不用重新配一遍。
  Future<void> setEditorFabEnabled(bool value) async {
    _editorFabEnabled = value;
    await _persistApp();
    notifyListeners();
  }

  /// 悬浮窗是否仅限内置浏览器使用
  Future<void> setEditorFabBrowserOnly(bool value) async {
    _editorFabBrowserOnly = value;
    await _persistApp();
    notifyListeners();
  }

  /// 设置悬浮窗边长（逻辑像素）。
  ///
  /// 这里也要钳一次：调用方不一定是滑杆，以后可能有别的入口。
  Future<void> setEditorFabSize(double value) async {
    _editorFabSize = value.clamp(
      EditorSettings.minEditorFabSize,
      EditorSettings.maxEditorFabSize,
    );
    await _persistApp();
    notifyListeners();
  }

  /// 设置自动贴边秒数（0 = 不贴边，上限 30）
  Future<void> setEditorFabSnapSeconds(int value) async {
    _editorFabSnapSeconds = value.clamp(0, 30);
    await _persistApp();
    notifyListeners();
  }

  /// 开关"工具栏项被隐藏时其快捷键仍然生效"
  Future<void> setToolbarShortcutWhenHidden(bool value) async {
    _toolbarShortcutWhenHidden = value;
    await _persistApp();
    notifyListeners();
  }

  Future<void> setFontSize(double size) async {
    _fontSize = size.clamp(12, 32);
    await _persistApp();
    notifyListeners();
  }

  Future<void> setHistoryMaxCount(int count) async {
    _historyMaxCount = count.clamp(10, 1000);
    await _persistApp();
    notifyListeners();
  }

  // ==================== 内容过滤 getter / setter ====================
  // （留在类体内：settings model 通过回调持有 provider，见上方说明）

  bool get threadFilterModeBlock => _threadFilterModeBlock;
  List<String> get threadFilterBoards => List.unmodifiable(_threadFilterBoards);
  List<String> get threadFilterKeywords =>
      List.unmodifiable(_threadFilterKeywords);

  /// 评论屏蔽配置（开关 + 触发方式 + 屏蔽词）
  CommentFilterConfig get commentFilter => _commentFilter;
  Future<void> setThreadFilterModeBlock(bool value) async {
    _threadFilterModeBlock = value;
    await _db.setSettingBool('threadFilterModeBlock', value);
    notifyListeners();
  }

  Future<void> setThreadFilterBoards(List<String> boards) async {
    _threadFilterBoards = List.of(boards);
    await _db.setSetting('threadFilterBoards', jsonEncode(_threadFilterBoards));
    notifyListeners();
  }

  Future<void> setThreadFilterKeywords(List<String> keywords) async {
    _threadFilterKeywords = List.of(keywords);
    await _db.setSetting(
      'threadFilterKeywords',
      jsonEncode(_threadFilterKeywords),
    );
    notifyListeners();
  }

  /// 写入评论屏蔽配置（整份 JSON 落库）
  Future<void> setCommentFilter(CommentFilterConfig f) async {
    _commentFilter = f;
    await _db.setSetting('commentFilter', jsonEncode(f.toJson()));
    notifyListeners();
  }

  // ==================== 按列表点的帖子屏蔽配置（功能①扩展） ====================
  /// 四个列表点（community / guide / search / user）各一套独立配置，
  /// 持久化键 `threadScopeFilter_<scope>`，值为 ThreadScopeFilter 的 JSON。
  Map<String, ThreadScopeFilter> _threadScopeFilters = {};
  static const List<String> _kThreadScopes = [
    kThreadScopeCommunity,
    kThreadScopeGuide,
    kThreadScopeSearch,
    kThreadScopeUser,
  ];

  /// 取某列表点的过滤配置；未配置时返回默认空配置（不过滤）
  ThreadScopeFilter threadScopeFilter(String scope) =>
      _threadScopeFilters[scope] ?? const ThreadScopeFilter();

  Future<void> setThreadScopeFilter(String scope, ThreadScopeFilter f) async {
    _threadScopeFilters[scope] = f;
    await _db.setSetting('threadScopeFilter_$scope', jsonEncode(f.toJson()));
    notifyListeners();
  }
}
