/// 结构化 Cookie —— 保存登录态时保留作用域与安全属性。
///
/// 为什么需要它：账号里原本只存 `name=value; name=value` 这种**字符串**，
/// 重新注入 WebView 时只能猜 `domain` / `path`，`HttpOnly` / `Secure` /
/// `SameSite` 全部丢失。于是一条本来受 `HttpOnly` + `Secure` + 窄 `Path`
/// 保护的登录 Cookie，被重建成 `path=/`、无 HttpOnly 的普通 Cookie ——
/// 任何注入型脚本都能读到它，明文 HTTP 页面也会带上它。
///
/// 现在登录成功时把 WebView 里的原始属性一并存下来（`Account.cookies`），
/// 注入时按原样还原；只有旧版本留下的纯字符串记录才走「保守兜底」路径
/// （见 `syncCookieStringToWebView`）。
///
/// JSON 形状刻意保持扁平、字段可选：老备份没有 `cookies` 键时
/// [fromJson] 返回 null，调用方继续用字符串，不影响导入。
class StoredCookie {
  const StoredCookie({
    required this.name,
    required this.value,
    this.domain,
    this.path = '/',
    this.secure = false,
    this.httpOnly = false,
    this.sameSite,
  });

  final String name;
  final String value;

  /// Cookie 域（不带前导点号表示 host-only）。
  final String? domain;

  final String path;
  final bool secure;
  final bool httpOnly;

  /// `lax` / `strict` / `none`（小写），未知或未提供时为 null。
  final String? sameSite;

  bool get isValid => name.isNotEmpty;

  Map<String, dynamic> toJson() => {
    'name': name,
    'value': value,
    if (domain != null && domain!.isNotEmpty) 'domain': domain,
    'path': path,
    'secure': secure,
    'httpOnly': httpOnly,
    if (sameSite != null && sameSite!.isNotEmpty) 'sameSite': sameSite,
  };

  static StoredCookie? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = raw['name']?.toString() ?? '';
    if (name.isEmpty) return null;
    final path = raw['path']?.toString() ?? '/';
    return StoredCookie(
      name: name,
      value: raw['value']?.toString() ?? '',
      domain: raw['domain']?.toString(),
      path: path.isEmpty ? '/' : path,
      secure: raw['secure'] == true,
      httpOnly: raw['httpOnly'] == true,
      sameSite: raw['sameSite']?.toString(),
    );
  }

  static List<StoredCookie> listFromJson(Object? raw) {
    if (raw is! List) return const [];
    final out = <StoredCookie>[];
    for (final item in raw) {
      final cookie = fromJson(item);
      if (cookie != null) out.add(cookie);
    }
    return out;
  }

  List<Map<String, dynamic>> listToJson(List<StoredCookie> cookies) =>
      cookies.map((c) => c.toJson()).toList(growable: false);

  /// 是否适用于 [host]（host-only 精确匹配，或父域后缀匹配）。
  bool matchesHost(String host) {
    final d = (domain ?? '').trim().toLowerCase();
    if (d.isEmpty) return true; // 没有域信息：交给调用方按目标 host 注入
    final bare = d.startsWith('.') ? d.substring(1) : d;
    final h = host.toLowerCase();
    return h == bare || h.endsWith('.$bare');
  }

  @override
  String toString() => '$name=$value (domain=$domain, path=$path)';
}
