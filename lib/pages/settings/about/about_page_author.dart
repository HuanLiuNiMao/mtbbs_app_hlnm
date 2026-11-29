part of 'about_page.dart';

/// 作者资料 —— 加载开发者/维护者资料、图标旋转与开发者选项解锁。
extension on _AboutPageState {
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
}
