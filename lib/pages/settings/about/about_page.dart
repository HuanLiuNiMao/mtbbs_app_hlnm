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

part 'about_page_author.dart';
part 'about_page_view.dart';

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


  @override
  void initState() {
    super.initState();
    _loadAuthor();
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

  /// 供 part 扩展使用（扩展无法直接访问 setState）
  void _setState(VoidCallback fn) {
    if (mounted) setState(fn);
  }
}