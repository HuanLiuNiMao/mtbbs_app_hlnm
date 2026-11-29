import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:mtbbs/api/home/space/export.dart' as space_api;
import 'package:mtbbs/config/build_config.dart';
import 'package:mtbbs/core/app/runtime/app_paths.dart';
import 'package:mtbbs/core/app/site/session_registry.dart';
import 'package:mtbbs/core/app/site/site_store.dart';
import 'package:mtbbs/core/utils/clipboard_helper.dart';
import 'package:mtbbs/core/settings/settings_repository.dart';
import 'package:mtbbs/core/utils/format/formatters.dart';
import 'package:mtbbs/core/utils/logger.dart';
import 'package:mtbbs/core/utils/url/url_router.dart';
import 'package:mtbbs/models/special_thanks.dart';
import 'package:mtbbs/models/user_profile.dart';
import 'package:mtbbs/pages/settings/models/about_settings.dart';
import 'package:mtbbs/providers/settings_provider.dart';
import 'package:mtbbs/services/api_service.dart';
import 'package:mtbbs/services/update_service.dart';
import 'package:mtbbs/widgets/common/toast_utils.dart';
import 'package:mtbbs/widgets/common/user_avatar.dart';

/// 关于页 — 应用标识、作者、相关链接与版本信息。
///
/// 作者资料按 [authorUid] 从站点动态获取并持久化缓存（有效期见
/// [_AboutPageState._profileCacheTtl]）；标题旁有刷新按钮可强制重取。
/// 鸣谢名单已迁到 `assets/config/credits.json`，由致谢二级页展示，本页只留入口。
class AboutPage extends StatefulWidget {
  const AboutPage({super.key, this.showAppBar = true});

  /// 宽屏设置页把本页放进右栏时传 false（外层已有自己的框架）
  final bool showAppBar;

  /// 原作者 UID（本应用上游维护者，MT 论坛 / 52pojie 都有账号）
  ///
  /// 当前浏览站点是 52pojie 时用它的 UID，其它情况（MT 论坛 / 未知站点）用 MT 的。
  static const String authorUidMt = '88062';
  static const String authorUid52 = '2284282';
  static const String site52Host = 'www.52pojie.cn';

  /// 上游作者的**展示名**统一写成「Bin」。
  ///
  /// 站点返回的 `nickname` 是论坛昵称（历史上写作「bin佬」这类口语化叫法），
  /// 在「关于页」这类正式场合不合适。作者名属于产品呈现，不应随站点资料
  /// 变动，因此这里做一次展示层归一化：只要命中原作者 UID，就强制显示
  /// [authorDisplayName]；其它情况仍回落站点昵称。
  static const String authorDisplayName = 'Bin';

  /// 是否为本应用原作者（按 UID 判定，避免按昵称字符串匹配）
  static bool isOriginalAuthorUid(String uid) =>
      uid == authorUidMt || uid == authorUid52;

  /// 作者展示名：原作者强制为 [authorDisplayName]，其余回落站点昵称
  static String displayNameForAuthor(String uid, String fallbackNickname) =>
      isOriginalAuthorUid(uid) ? authorDisplayName : fallbackNickname;

  /// 本 fork 维护者 UID（MT 论坛「环流泥猫」，即当前分发仓库的 owner）
  static const String maintainerUid = '143407';

  /// 本 fork 维护者的论坛昵称
  static const String maintainerName = '环流泥猫';

  /// 本 fork 维护者的个人空间
  static const String maintainerSpaceUrl =
      'https://bbs.binmt.cc/home.php?mod=space&uid=143407&do=profile&from=space';

  /// 开发者所属站点：跟随"当前站点是否为 52pojie"
  ///
  /// 单独标注站点后，头像地址、个人空间链接与请求的 Referer 标识都按该站点生成，
  /// 即使当前正在浏览别的站点也能正确取到对应论坛的资源；
  /// 未来增加其它论坛的作者/鸣谢时，各自带自己的 host 即可。
  static String get authorSiteHost => SiteStore.instance.host == site52Host
      ? site52Host
      : SpecialThanks.defaultSiteHost;

  /// 作者在该站点的 UID
  static String get authorUid =>
      SiteStore.instance.host == site52Host ? authorUid52 : authorUidMt;

  /// 作者所属站点的兜底地址（用户把该站点从配置里删掉时使用）
  static String get authorBaseUrl => authorSiteHost == site52Host
      ? 'https://www.52pojie.cn'
      : 'https://bbs.binmt.cc';

  /// 开源仓库（构建注入的更新源优先，未注入回落上游）
  static String get repoUrl => BuildConfig.repoUrl;

  /// 上游原作者仓库（固定值，不随构建注入的更新源变化）
  ///
  /// 关于页「相关链接」里与 [repoUrl] 并列展示，用于对照上游改动或向上游反馈。
  static const String upstreamRepoUrl = 'https://github.com/qcxs/mtbbs_app';

  /// 应用介绍帖
  static const String introUrl = 'https://bbs.binmt.cc/thread-169295-1-1.html';

  /// 应用图标位图（`mipmap-xxxhdpi/ic_launcher.png` 的副本，见 docs/16）
  static const String iconAsset = 'assets/icon/app_icon.png';

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  /// 应用图标的累计旋转圈数；点一下随机叠加，交给 AnimatedRotation 平滑过渡
  double _turns = 0;
  final math.Random _random = math.Random();

  /// 开发者选项解锁手势：未解锁时连点 [_unlockNeedTaps] 次（相邻间隔 ≤2s）解锁
  static const int _unlockNeedTaps = 7;

  /// 作者资料的缓存有效期。
  ///
  /// 签名 / 等级 / 头衔这类字段会变，但变得很慢，没必要每次进页面都发请求；
  /// 但也不能像早期那样**永久缓存**——那样作者改了签名，App 里永远是旧的。
  /// 取 1 天：日常打开基本命中缓存，改完签名最多一天自动生效，
  /// 想立刻看到可以点「作者」标题旁的刷新按钮。
  static const Duration _profileCacheTtl = Duration(days: 1);
  int _unlockTaps = 0;
  DateTime? _lastUnlockTapAt;

  /// 原作者资料（首次从站点获取后持久化，之后读缓存）
  UserProfile? _author;

  /// 本 fork 维护者资料（同上，固定 MT 论坛 uid 143407）
  UserProfile? _maintainer;

  /// 是否正在手动刷新作者资料（用于禁用按钮 / 显示转圈）
  bool _refreshingProfiles = false;

  /// 当前 [_author] 对应的站点（切换站点后需重新加载，避免显示别的站的资料）
  String? _authorLoadedHost;

  /// 开发者空间地址（固定指向作者所属站点）
  String get _authorSpaceUrl =>
      '${SessionRegistry.instance.baseUrlForHost(AboutPage.authorSiteHost) ?? AboutPage.authorBaseUrl}'
      '/home.php?mod=space&uid=${AboutPage.authorUid}&do=profile';

  /// 等级展示文本：优先「等级 + 头衔」，都为空时退回用户组
  String get _authorLevelText {
    final a = _author;
    if (a == null) return '';
    final parts = [
      a.level,
      a.customTitle,
    ].where((s) => s.trim().isNotEmpty).toList();
    return parts.isNotEmpty ? parts.join(' ') : a.userGroup;
  }

  /// 签名展示文本：签名是 BBCode，这里去掉标记只留纯文本（卡片仅两行）
  String get _authorSignatureText => _signatureTextOf(_author);

  /// 维护者签名展示文本（与原作者同规则）
  String get _maintainerSignatureText => _signatureTextOf(_maintainer);

  /// 把 [UserProfile.signature] 的 BBCode 标记剥成纯文本
  ///
  /// 两位作者共用同一套清洗规则，避免出现「一个有签名、一个没有」的显示差异。
  String _signatureTextOf(UserProfile? profile) {
    if (profile == null) return '';
    return profile.signature.replaceAll(RegExp(r'\[[^\[\]]*\]'), '').trim();
  }

  @override
  void initState() {
    super.initState();
    _loadAuthor();
  }

  /// 加载开发者资料：先读持久化缓存（带有效期），失效或 [force] 时抓取并写回
  Future<void> _loadAuthor({bool force = false}) async {
    // 固定本次加载所用的站点与 UID，避免加载途中切换站点导致串号
    final host = AboutPage.authorSiteHost;
    final uid = AboutPage.authorUid;
    _authorLoadedHost = host;
    _author = await _loadProfile(host, uid, 'about_author', force: force);
    // 维护者固定挂在 MT 论坛（与当前站点无关，个人空间链接也是 MT 的）
    _maintainer = await _loadProfile(
      SpecialThanks.defaultSiteHost,
      AboutPage.maintainerUid,
      'about_maintainer',
      force: force,
    );
    if (mounted) setState(() {});
  }

  /// 手动刷新作者资料：忽略缓存重新抓取（作者改了签名想立刻看到时用）
  Future<void> _refreshProfiles() async {
    if (_refreshingProfiles) return;
    setState(() => _refreshingProfiles = true);
    try {
      await _loadAuthor(force: true);
      if (mounted) showToast('作者资料已刷新');
    } finally {
      if (mounted) setState(() => _refreshingProfiles = false);
    }
  }

  /// 读取某个站点某 UID 的资料：先读持久化缓存，缺失时按 UID 抓取一次并写回。
  ///
  /// 失败（人机验证 / 防火墙 / 网络异常）一律静默：能拿到旧缓存就返回旧值，
  /// 否则返回 null 让调用方显示占位。
  Future<UserProfile?> _loadProfile(
    String host,
    String uid,
    String cacheKey, {
    bool force = false,
  }) async {
    // 缓存里能救出来的旧值：网络失败时拿它兜底，避免资料整块变空
    UserProfile? stale;
    if (!force) {
      final cached = await SettingsRepository.instance.getSiteState(
        host,
        cacheKey,
      );
      if (cached != null && cached.isNotEmpty) {
        try {
          final doc = jsonDecode(cached) as Map<String, dynamic>;
          // 新结构：{fetchedAt: <毫秒时间戳>, profile: {...}}
          // 老结构：整份就是 UserProfile 的 map（没有 fetchedAt）
          final fetchedAt = doc['fetchedAt'];
          final profileMap = doc['profile'];
          if (profileMap is Map) {
            stale = UserProfile.fromMap(profileMap.cast<String, dynamic>());
            if (fetchedAt is int) {
              final age = DateTime.now().difference(
                DateTime.fromMillisecondsSinceEpoch(fetchedAt),
              );
              if (age < _profileCacheTtl) return stale;
            }
            // 时间戳缺失或已过期 → 往下走网络
          } else {
            // 老结构：没有时间戳，无法判断新鲜度。先当兜底值留着，
            // 网络重取一次升级成新结构（失败也不至于把已有资料清空）。
            stale = UserProfile.fromMap(doc);
          }
        } catch (_) {
          // 缓存损坏则走网络重新获取
        }
      }
    }
    try {
      // 资料固定在所属站点获取，携带的 Cookie/Referer 不会跟着当前站点漂移。
      // 当前站点必须用全局 Dio（带当前登录账号）：scopedDio 默认是游客罐，
      // 而个人空间页对游客可能直接返回拦截页（见 docs/27 的"当前站点不建作用域会话"）。
      final isCurrentSite = host == SiteStore.instance.host;
      final dio = isCurrentSite
          ? ApiService().dio
          : await ApiService().scopedDio(
              host: host,
              baseUrl:
                  SessionRegistry.instance.baseUrlForHost(host) ??
                  AboutPage.authorBaseUrl,
              account: SessionRegistry.instance.defaultAccountFor(host),
            );
      final raw = await space_api.getUserProfile(
        dio,
        uid: uid,
        // 资料是「进入关于页」附带的非关键请求：命中人机验证 / 防火墙时
        // 不能弹全局验证页（会盖在关于页上、且此请求并非用户主动发起）。
        // 打上「已处理」标记，让拦截器直接返回原响应，静默失败保留占位即可。
        options: Options(extra: {kInterstitialHandledFlag: true}),
      );
      if (raw['success'] != true || raw['profile'] == null) return stale;
      final profile = UserProfile.fromMap(
        (raw['profile'] as Map).cast<String, dynamic>(),
      );
      await SettingsRepository.instance.setSiteState(
        host,
        cacheKey,
        jsonEncode({
          'fetchedAt': DateTime.now().millisecondsSinceEpoch,
          'profile': profile.toMap(),
        }),
      );
      return profile;
    } catch (e) {
      AppLogger.w('ABOUT', '作者信息获取失败($uid@$host): $e');
      // 有旧值就用旧值，至少签名/等级不会突然变成空白
      return stale;
    }
  }

  /// 随机方向转 0.5~1.5 圈
  void _spinIcon() {
    final delta = 0.5 + _random.nextDouble();
    setState(() => _turns += _random.nextBool() ? delta : -delta);
  }

  /// 图标点击：已解锁开发者选项 → 直接进入；未解锁 → 转个圈并累计次数，满
  /// [_unlockNeedTaps] 次解锁（相邻两次超过 2 秒则重新计数）。
  void _onIconTap() {
    final settings = context.read<SettingsProvider>();
    if (settings.developerMode) {
      context.push('/settings/developer');
      return;
    }
    _spinIcon();
    final now = DateTime.now();
    if (_lastUnlockTapAt == null ||
        now.difference(_lastUnlockTapAt!) > const Duration(seconds: 2)) {
      _unlockTaps = 0;
    }
    _lastUnlockTapAt = now;
    _unlockTaps++;
    final left = _unlockNeedTaps - _unlockTaps;
    if (left > 0) {
      showToast('再点击 $left 次进入开发者选项');
    } else {
      _unlockTaps = 0;
      settings.setDeveloperMode(true);
      showToast('已解锁开发者选项，再次点击图标即可进入');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final settings = context.watch<SettingsProvider>();
    // 切换站点后作者身份（UID/所属站点）会变，重新读该站点的资料
    if (_authorLoadedHost != AboutPage.authorSiteHost) {
      _author = null;
      _loadAuthor();
    }
    final hash = BuildConfig.commitHash;
    final shortHash = hash.length > 7 ? hash.substring(0, 7) : hash;
    // 未注入时 buildTime 为 0，显示占位而非 1970
    final buildTime = BuildConfig.buildTime > 0
        ? formatDateTimeFull(
            DateTime.fromMillisecondsSinceEpoch(
              BuildConfig.buildTime * 1000,
              isUtc: true,
            ).toLocal(),
          )
        : 'N/A';

    return Scaffold(
      appBar: widget.showAppBar
          ? AppBar(title: const Text('关于'), centerTitle: true)
          : null,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        children: [
          _header(cs),

          _sectionTitle('作者', trailing: _authorRefreshButton(cs)),
          _authorCard(cs),

          _sectionTitle('相关链接'),
          _card([
            _linkTile(
              icon: Icons.article_outlined,
              title: '应用介绍',
              subtitle: '《使用 Flutter 开发的 MT 论坛 app》',
              onTap: () => _openLink(AboutPage.introUrl),
            ),
            const Divider(height: 1, indent: 56),
            _linkTile(
              icon: Icons.code,
              title: 'GitHub 仓库',
              subtitle: AboutPage.repoUrl,
              onTap: () => _openLink(AboutPage.repoUrl),
              trailing: IconButton(
                icon: const Icon(Icons.copy, size: 18),
                tooltip: '复制地址',
                onPressed: () async {
                  await ClipboardHelper.write(AboutPage.repoUrl);
                  if (context.mounted) {
                    showToast('仓库地址已复制', duration: const Duration(seconds: 1));
                  }
                },
              ),
            ),
            const Divider(height: 1, indent: 56),
            // 上游原作者仓库：与自己的仓库并列展示，方便对照 diff / 反馈问题
            _linkTile(
              icon: Icons.account_tree_outlined,
              title: '上游仓库（原作者）',
              subtitle: AboutPage.upstreamRepoUrl,
              onTap: () => _openLink(AboutPage.upstreamRepoUrl),
              trailing: IconButton(
                icon: const Icon(Icons.copy, size: 18),
                tooltip: '复制地址',
                onPressed: () async {
                  await ClipboardHelper.write(AboutPage.upstreamRepoUrl);
                  if (context.mounted) {
                    showToast(
                      '上游仓库地址已复制',
                      duration: const Duration(seconds: 1),
                    );
                  }
                },
              ),
            ),
            const Divider(height: 1, indent: 56),
            _linkTile(
              icon: Icons.description_outlined,
              title: '开源许可',
              subtitle: 'GPL-3.0，二改须开源并注明原作者',
              onTap: () => showLicensePage(
                context: context,
                applicationName: 'MTBBS',
                applicationVersion: BuildConfig.versionName,
                applicationLegalese: '© MTBBS contributors',
              ),
            ),
          ]),

          _sectionTitle('数据管理'),
          _card([
            // 备份入口统一收拢到 `/settings/backup`：
            // 旧的「导出/导入设置」「导出/导入 Cookie」四个按钮已并入新的
            // 可勾选备份包（BackupService），保留旧按钮会出现两套互不兼容的
            // 导出格式（见 docs/28）。
            _linkTile(
              icon: Icons.settings_backup_restore_outlined,
              title: '备份与恢复',
              subtitle: '自选备份内容 · 导入导出 · Web 备份 · 运行日志',
              onTap: () => context.push('/settings/backup'),
            ),
            const Divider(height: 1, indent: 56),
            // 错误日志：把崩溃/未捕获异常摊开给用户看，便于反馈问题时直接复制。
            // 页面形式借鉴 PiliPlus（页面顶部有出处小字，见 error_log_page.dart）。
            _linkTile(
              icon: Icons.bug_report_outlined,
              title: '错误日志',
              subtitle: '崩溃与未捕获异常记录 · 一键复制给开发者',
              onTap: () => context.push('/settings/about/error-logs'),
            ),
          ]),

          _sectionTitle('版本信息'),
          _card([
            _infoTile('当前版本', BuildConfig.versionName),
            // 最新版本来自检测更新：有值即表示检测成功（失败保持原样）
            _latestVersionTile(),
            _infoTile('构建号', '${BuildConfig.versionCode}'),
            _infoTile('构建提交', shortHash),
            _infoTile('构建时间', buildTime),
            // 更新相关项来自 aboutPageSettings() —— 与设置搜索的索引**同一份数据源**：
            // 新增/改文案只动一处，不会再出现「页面里有、搜索却搜不到」（见 docs/07 #51）
            for (final item in aboutPageSettings()) ...[
              const Divider(height: 1, indent: 16),
              item.build(context, settings),
            ],
          ]),

          _sectionTitle('致谢'),
          _card([
            _linkTile(
              icon: Icons.favorite_outline,
              title: '致谢名单',
              subtitle: '上游作者、特别鸣谢、技术栈与底层开源依赖',
              onTap: () => context.push('/settings/credits'),
            ),
          ]),
        ],
      ),
    );
  }

  /// 顶部应用标识
  Widget _header(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.only(top: 24, bottom: 4),
      child: Column(
        children: [
          // 图标位图自带圆角与透明角，无需再裁切或描边；点一下随机转个角度；
          // 连点 7 次解锁开发者选项，解锁后单击即进入（见 _onIconTap）
          GestureDetector(
            onTap: _onIconTap,
            behavior: HitTestBehavior.opaque,
            child: AnimatedRotation(
              turns: _turns,
              duration: const Duration(milliseconds: 600),
              curve: Curves.easeOutCubic,
              child: Image.asset(
                AboutPage.iconAsset,
                width: 72,
                height: 72,
                filterQuality: FilterQuality.medium,
              ),
            ),
          ),
          const SizedBox(height: 12),
          const Text(
            'MTBBS',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          Text(
            'v${BuildConfig.versionName} (${BuildConfig.versionCode})',
            style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          Text(
            'Discuz 论坛客户端 · 支持 Android / Windows',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// 作者卡片：维护者（二改作者）在左、上游原作者在右，各自点击进入个人空间
  ///
  /// 资料来自 [_author] / [_maintainer]（按 UID 动态获取并持久化）；
  /// 未取到时只显示头像与占位。
  Widget _authorCard(ColorScheme cs) {
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Row(
          children: [
            // 本 fork 维护者（二改作者）：头像 + 昵称 + 等级 + 签名（固定 MT 论坛）
            Expanded(
              child: _personBlock(
                cs,
                uid: AboutPage.maintainerUid,
                nickname: _maintainer?.nickname.isNotEmpty == true
                    ? _maintainer!.nickname
                    : AboutPage.maintainerName,
                level: _maintainerLevelText,
                role: '二改作者',
                signature: _maintainerSignatureText,
                siteHost: SpecialThanks.defaultSiteHost,
                onTap: () => _openLink(AboutPage.maintainerSpaceUrl),
              ),
            ),
            // 竖分隔线，两个头像视觉上"并排"但不粘连
            Container(
              width: 1,
              height: 88,
              color: cs.outlineVariant,
              margin: const EdgeInsets.symmetric(horizontal: 4),
            ),
            // 上游原作者：头像 + 昵称 + 等级 + 签名
            Expanded(
              child: _personBlock(
                cs,
                uid: AboutPage.authorUid,
                nickname: AboutPage.displayNameForAuthor(
                  AboutPage.authorUid,
                  _author?.nickname ?? '',
                ),
                level: _authorLevelText,
                role: '上游作者',
                signature: _authorSignatureText,
                siteHost: AboutPage.authorSiteHost,
                onTap: () => _openLink(_authorSpaceUrl),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 维护者等级文本（与原作者同规则，资料缺失时为空）
  String get _maintainerLevelText {
    final a = _maintainer;
    if (a == null) return '';
    final parts = [
      a.level,
      a.customTitle,
    ].where((s) => s.trim().isNotEmpty).toList();
    return parts.isNotEmpty ? parts.join(' ') : a.userGroup;
  }

  /// 单个作者块：头像在上，昵称/角色/等级/站点标识/签名在下，整块可点
  Widget _personBlock(
    ColorScheme cs, {
    required String uid,
    required String nickname,
    required String level,
    required String role,
    required String signature,
    required String siteHost,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            UserAvatar(
              uid: uid,
              nickname: nickname,
              radius: 28,
              siteHost: siteHost,
              tapAction: AvatarTapAction.none,
            ),
            const SizedBox(height: 8),
            Text(
              nickname.isEmpty ? '—' : nickname,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
            ),
            // 角色标签：区分「二改作者」与「上游作者」，用强调色以便一眼看出
            const SizedBox(height: 4),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: cs.primaryContainer,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                role,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: cs.onPrimaryContainer,
                ),
              ),
            ),
            if (level.isNotEmpty) ...[
              const SizedBox(height: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  level,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    color: cs.onSecondaryContainer,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 4),
            _siteBadge(cs, siteHost),
            if (signature.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                signature,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 用户所属站点标识（如 MT论坛）：头像、链接与 Referer 都按该站点归属
  Widget _siteBadge(ColorScheme cs, String host) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: cs.outlineVariant),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.forum_outlined, size: 10, color: cs.onSurfaceVariant),
          const SizedBox(width: 3),
          Text(
            SessionRegistry.instance.siteNameForHost(host),
            style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    );
  }

  /// 优先用 URL 路由匹配站内页面，匹配不到（或属于其他站点）再交给内置浏览器
  void _openLink(String url) {
    if (url.isEmpty) return;
    // resolveTarget 会为"已配置且已支持作用域"的站点补齐 site 参数，
    // 因此鸣谢里的 MT 论坛帖子/用户页在其它站点下也能直接进 App（只读）
    final target = UrlRouter.resolveTarget(url);
    if (target != null) context.push(target);
  }

  Widget _sectionTitle(String text, {Widget? trailing}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 20, 4, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
          if (trailing != null) trailing,
        ],
      ),
    );
  }

  /// 「作者」标题右侧的刷新按钮：强制重新抓取作者资料（签名改了想立刻看到时用）
  Widget _authorRefreshButton(ColorScheme cs) {
    return InkWell(
      onTap: _refreshingProfiles ? null : _refreshProfiles,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _refreshingProfiles
                ? SizedBox(
                    width: 11,
                    height: 11,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      color: cs.onSurfaceVariant,
                    ),
                  )
                : Icon(
                    Icons.refresh_rounded,
                    size: 13,
                    color: cs.onSurfaceVariant,
                  ),
            const SizedBox(width: 3),
            Text(
              '刷新',
              style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _linkTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Widget? trailing,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: Text(subtitle, style: const TextStyle(fontSize: 12)),
      trailing: trailing ?? Icon(Icons.chevron_right, color: cs.outline),
      onTap: onTap,
    );
  }

  Widget _card(List<Widget> children) {
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(children: children),
    );
  }

  Widget _infoTile(String label, String value) {
    return ListTile(
      dense: true,
      title: Text(label, style: const TextStyle(fontSize: 13)),
      trailing: SelectableText(value, style: const TextStyle(fontSize: 13)),
    );
  }

  /// 最新版本行 —— 取值来自检测更新结果，未检测到 / 检测失败时显示占位
  Widget _latestVersionTile() {
    return ValueListenableBuilder(
      valueListenable: UpdateService.instance.latestRelease,
      builder: (context, latest, _) => _infoTile(
        '最新版本',
        latest?.tagName.isNotEmpty == true ? latest!.tagName : '—',
      ),
    );
  }
}
