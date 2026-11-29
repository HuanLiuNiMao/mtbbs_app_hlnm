part of 'about_page.dart';

/// 页面视图 —— 头部、作者卡片、链接/数据管理/版本分组与各类瓦片。
extension on _AboutPageState {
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
