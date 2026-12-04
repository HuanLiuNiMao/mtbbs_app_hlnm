import 'dart:convert';
import 'dart:io' show Cookie;

import 'package:cookie_jar/cookie_jar.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as webview;
import 'package:mtbbs/core/utils/logger.dart';
import 'package:mtbbs/models/stored_cookie.dart';

export 'package:mtbbs/models/stored_cookie.dart' show StoredCookie;

// ==================== 核心 / 临时 Cookie ====================
//
// Cookie 分两类：
//   · **核心 cookie** —— 站点自己的会话 / 身份（Discuz 的 `{cookiepre}auth`、`sid`…）
//   · **临时 cookie** —— 边缘下发的防护 cookie（人机验证、CDN）与站点配置类
//
// 只有核心 cookie 会被持久化成"登录态"（`Account.cookieString`）。临时 cookie 有效期
// 极短（实测 `acw_tc` 只有 1 小时），一旦进了登录态，就会被每次启动 / 切账号 / 导入
// 导出反复"复活"；服务端收到过期的它只肯回挑战页，于是那条值永远刷不新，形成
// "每次冷启动都要验证"的死锁（见 docs/07 #73）。临时 cookie 留在 CookieJar 里，
// 由服务端响应按需刷新即可。

/// 从 cookie 名列表推断**站点核心 cookie 前缀**（Discuz 的 `cookiepre`）。
///
/// ① Discuz 用 `{cookiepre}auth` 判定是否登录，所以形如 `cQWy_2132_auth` 的名字去掉
///    末尾 `auth` 就是前缀——有它时以此为准；
/// ② 没有 `auth` 时退化为统计：取出现 ≥2 次的"下划线前缀"里最多的那个；
/// ③ 都推不出则返回空串，此时 [isCoreCookie] 不筛选（保持旧行为）。
String inferCookiePrefix(Iterable<String> names) {
  final list = names.where((n) => n.isNotEmpty).toList();
  const authSuffix = 'auth';
  for (final n in list) {
    if (n.length > authSuffix.length && n.endsWith(authSuffix)) {
      return n.substring(0, n.length - authSuffix.length);
    }
  }

  final counts = <String, int>{};
  for (final n in list) {
    final i = n.lastIndexOf('_');
    if (i <= 0) continue;
    final p = n.substring(0, i + 1);
    counts[p] = (counts[p] ?? 0) + 1;
  }
  if (counts.isEmpty) return '';
  final best = counts.entries.reduce((a, b) => b.value > a.value ? b : a);
  return best.value >= 2 ? best.key : '';
}

/// 该 cookie 名是否属于核心 cookie（`prefix` 为空 = 未识别出前缀，一律视为核心）。
bool isCoreCookie(String name, String prefix) =>
    prefix.isEmpty || name.startsWith(prefix);

/// 过滤 cookie 串，只留核心 cookie（用于登录态持久化与注入 WebView）。
String coreCookiesOf(String cookieStr) {
  final pairs = cookieStr
      .split(';')
      .map((p) => p.trim())
      .where((p) => p.isNotEmpty)
      .toList();
  if (pairs.isEmpty) return cookieStr;
  final prefix = inferCookiePrefix(pairs.map((p) => p.split('=').first.trim()));
  if (prefix.isEmpty) return cookieStr;
  return pairs
      .where((p) => isCoreCookie(p.split('=').first.trim(), prefix))
      .join('; ');
}

// ==================== 跨罐共享的白名单 ====================
//
// 验证流程结束后，会把「本次新拿到的 cookie」补写到本站点的其它罐（游客罐 +
// 其余账号罐），否则每切一个账号都要重新过一遍人机验证。
//
// 但「新拿到的」只说明名字没出现过，**不说明它与账号无关**。站点若在验证过程
// 中新下发一条会话 / 身份 cookie，按名字差集扩散就等于把当前账号的登录态复制
// 给其它账号。
//
// 因此这里改成**白名单**：只有明确属于「边缘防护 / 客户端级」的条目才允许跨罐
// 复制，其余一律视为账号相关，留在原罐。判断依据是名字本身（`cookie_jar` 的
// `Cookie` 在 `saveFromResponse` 之后拿不到服务端语义，只能按已知的防护族名匹配）。

/// 已知的「与账号无关」的防护 / 客户端级 cookie 名（或其前缀）。
///
/// 只收录实际见过的反爬 / CDN 族：
/// - `acw_*` / `acw_sc__v2`：阿里云滑块（本站最常见的挑战）
/// - `cdn_sec_tc` / `__cf_bm` / `cf_clearance` / `_cfuvid`：Cloudflare
/// - `__jsluid*` / `__jsl_clearance*`：加速乐
/// - `ssxmod_itna*` / `sajssdk_*`：瑞数
/// - `Hm_lvt_*` / `Hm_lpvt_*`：百度统计（纯统计，与身份无关）
///
/// 新增条目时请确认：该 cookie 在所有账号下取值相同（按 IP / UA 下发），
/// 且**不能**单独用于识别登录用户。
const List<String> kSharedCookiePrefixes = [
  'acw_',
  'cdn_sec_',
  '__cf',
  'cf_clearance',
  '_cfuvid',
  '__jsluid',
  '__jsl_clearance',
  'ssxmod_',
  'sajssdk_',
  'hm_lvt_',
  'hm_lpvt_',
];

/// 该 cookie 是否**与账号绑定**（= 不允许跨罐复制）。
///
/// 判定采取「默认绑定」：不在 [kSharedCookiePrefixes] 白名单里的一律算账号相关。
/// 这样即使站点新增了某种会话 cookie，也只会留在当前账号罐里 —— 漏扩散的代价
/// 是「切账号后可能要重新验证一次」，而不是把凭据发给别的账号。
bool isAccountBoundCookie(String name) {
  if (name.isEmpty) return true;
  final lower = name.toLowerCase();
  for (final prefix in kSharedCookiePrefixes) {
    if (lower.startsWith(prefix)) return false;
  }
  return true;
}

/// 把 WebView 的 Cookie 转成可持久化的结构化记录（保留作用域与安全属性）。
///
/// 与 [toJarCookies] 的区别：那个是喂 `CookieJar` 的（domain 统一加前导点号、
/// 一律按会话 cookie）；这里是**存档**用的，必须原样保留 `HttpOnly` / `Secure` /
/// `Path` / `SameSite`，否则重新注入时这些约束就永久丢失了（见 F6）。
///
/// `expiresDate` 依旧不保留：各端单位不可信，且登录态本就按会话 cookie 处理
/// （见 docs/07 #73）。
List<StoredCookie> toStoredCookies(
  List<webview.Cookie> webCookies,
  Uri siteUri,
) {
  final out = <StoredCookie>[];
  for (final wc in webCookies) {
    if (wc.name.isEmpty) continue;
    final rawDomain = (wc.domain ?? '').trim();
    final path = (wc.path ?? '/').trim();
    out.add(
      StoredCookie(
        name: wc.name,
        value: wc.value,
        // 取不到 domain 时留空：注入阶段按目标 host 处理，不擅自放宽到父域
        domain: rawDomain.isEmpty ? siteUri.host : rawDomain,
        path: path.isEmpty ? '/' : path,
        secure: wc.isSecure ?? (siteUri.scheme == 'https'),
        httpOnly: wc.isHttpOnly ?? false,
        sameSite: _sameSiteName(wc.sameSite),
      ),
    );
  }
  return out;
}

/// `HTTPCookieSameSitePolicy` → 小写名字（存档用，未知返回 null）。
String? _sameSiteName(webview.HTTPCookieSameSitePolicy? policy) {
  switch (policy) {
    case webview.HTTPCookieSameSitePolicy.NONE:
      return 'none';
    case webview.HTTPCookieSameSitePolicy.LAX:
      return 'lax';
    case webview.HTTPCookieSameSitePolicy.STRICT:
      return 'strict';
    default:
      return null;
  }
}

/// 把存档的结构化 Cookie 写回 WebView。
///
/// 逐条按**原始** `domain` / `path` / `HttpOnly` / `Secure` / `SameSite` 还原；
/// 只写入适用于 [baseUrl] 站点的那几条（存档可能混着别的域的条目）。
/// 返回实际写入条数，供调用方在「一条都没写进去」时决定是否降级。
Future<int> injectStoredCookies(
  List<StoredCookie> cookies,
  String baseUrl,
) async {
  final uri = Uri.tryParse(baseUrl);
  if (uri == null || uri.host.isEmpty) return 0;
  final manager = webview.CookieManager.instance();
  var written = 0;
  for (final cookie in cookies) {
    if (!cookie.isValid || !cookie.matchesHost(uri.host)) continue;
    try {
      await manager.setCookie(
        url: webview.WebUri(baseUrl),
        name: cookie.name,
        value: cookie.value,
        domain: cookie.domain,
        path: cookie.path,
        isSecure: cookie.secure,
        isHttpOnly: cookie.httpOnly,
        sameSite: _sameSitePolicyOf(cookie.sameSite),
      );
      written++;
    } catch (e) {
      AppLogger.d('PAGE', '注入结构化 cookie "${cookie.name}" 失败: $e');
    }
  }
  return written;
}

webview.HTTPCookieSameSitePolicy? _sameSitePolicyOf(String? name) {
  switch ((name ?? '').toLowerCase()) {
    case 'none':
      return webview.HTTPCookieSameSitePolicy.NONE;
    case 'lax':
      return webview.HTTPCookieSameSitePolicy.LAX;
    case 'strict':
      return webview.HTTPCookieSameSitePolicy.STRICT;
    default:
      return null;
  }
}

// ==================== Dio → WebView ====================

/// 将账号 Cookie 同步到 WebView 原生 CookieManager
///
/// 每次打开内置浏览器或切换账号时调用，确保 WebView 携带与 API 请求相同的 Cookie。
///
/// 两种来源，优先级不同：
/// 1. [structured] 非空 —— 用 [injectStoredCookies] 按**原始** domain / path /
///    HttpOnly / Secure / SameSite 逐条还原（新版本登录后都会存这份）；
/// 2. 只有 [cookieStr]（`name1=value1; name2=value2`）—— 旧版本留下的记录，
///    原始属性已经丢失，此时走**保守兜底**：按 `HttpOnly` + `Secure`（HTTPS 站点）
///    注入。宁可让页面脚本读不到，也不要凭空把服务端的保护性属性放宽成「无约束」。
///    这类账号建议用户在设置里重新登录一次，之后就会升级成结构化记录。
///
/// 注意：重复调用会覆盖同名 Cookie（domain/path/name 相同），不会产生重复条目。
Future<void> syncCookieStringToWebView(
  String? cookieStr,
  String baseUrl, {
  List<StoredCookie> structured = const [],
}) async {
  final url = webview.WebUri(baseUrl);
  final hasStructured = structured.isNotEmpty;
  if (!hasStructured && (cookieStr == null || cookieStr.isEmpty)) {
    // 空 Cookie = 游客态：只清本站点，不动其他站点
    await clearCookiesForHost(baseUrl);
    return;
  }

  if (hasStructured) {
    final written = await injectStoredCookies(structured, baseUrl);
    if (written > 0) return;
    // 结构化记录一条都没写进去（存档来自别的域 / 平台拒绝）时退回字符串路径，
    // 否则内置浏览器会变成"未登录"
    AppLogger.w(
      'PAGE',
      '结构化 cookie 未写入任何条目（${structured.length} 条存档），退回字符串注入',
    );
    if (cookieStr == null || cookieStr.isEmpty) return;
  }

  final uri = Uri.parse(baseUrl);
  final host = uri.host;
  final secureSite = uri.scheme == 'https';
  // 只注入核心 cookie：临时 cookie（防护类）由站点自己下发，把手里那条旧值灌回去
  // 只会让挑战继续基于旧值进行（见 docs/07 #73）
  for (final pair in coreCookiesOf(cookieStr!).split(';')) {
    final trimmed = pair.trim();
    if (trimmed.isEmpty) continue;
    final eq = trimmed.indexOf('=');
    if (eq <= 0) continue;
    final name = trimmed.substring(0, eq);
    final value = trimmed.substring(eq + 1);
    await webview.CookieManager.instance().setCookie(
      url: url,
      name: name,
      value: value,
      domain: host, // 不使用前导点号，某些平台不支持带前导点号的 domain
      path: '/',
      // 旧记录没有属性信息：保守地按 HttpOnly + Secure 注入，避免把服务端
      // 原本受保护的登录 cookie 重建成脚本可读、明文可发的普通 cookie
      isHttpOnly: true,
      isSecure: secureSite,
    );
  }
}

/// 清除指定站点的 WebView Cookie，**不影响其他站点**。
///
/// WebView 的 CookieManager 是平台级单例：`deleteAllCookies()` 会清掉所有
/// 站点的 Cookie，多站点下会出现「登录/切游客 A 站，把 B 站的 WebView 登录态
/// 一起清掉」。这里改为只清当前站点。
///
/// **不要用 `getAllCookies()`**：Windows 端未实现——底层
/// `PlatformCookieManager.getAllCookies()` 直接 `throw UnimplementedError`。
/// 改用 `getCookies(url:)`（Windows / Android 都已实现），它天然只返回该 URL
/// 适用的 Cookie，等于已经按站点隔离，无需再按 domain 过滤（Android 上
/// domain 还可能因缺 `WebViewFeature.GET_COOKIE_INFO` 而为 null）。
///
/// 本函数**尽力而为、不抛异常**：它是 Cookie 注入前的清理步骤，失败只能记日志，
/// 绝不能连累后面的注入（否则浏览器会变成"未登录"）。
Future<void> clearCookiesForHost(String baseUrl) async {
  final host = Uri.tryParse(baseUrl)?.host ?? '';
  if (host.isEmpty) return;

  final manager = webview.CookieManager.instance();
  var scanned = 0;
  var deleted = 0;
  try {
    final cookies = await manager.getCookies(url: webview.WebUri(baseUrl));
    for (final cookie in cookies) {
      scanned++;
      // 一条 Cookie 要按多个 domain 写法各删一次，原因见 [_domainCandidates]
      for (final domain in _domainCandidates(cookie.domain, host)) {
        try {
          await manager.deleteCookie(
            url: webview.WebUri(baseUrl),
            name: cookie.name,
            path: cookie.path ?? '/',
            domain: domain,
          );
          deleted++;
        } catch (e) {
          AppLogger.d(
            'PAGE',
            'delete webview cookie "${cookie.name}" failed: $e',
          );
        }
      }
    }
  } catch (e) {
    AppLogger.w('PAGE', 'clear webview cookies for $host failed: $e');
  }
  AppLogger.d(
    'PAGE',
    'clear webview cookies for $host: 扫描 $scanned 条 / 删除调用 $deleted 次',
  );
}

/// 删除某站点下所有「浏览方式」Cookie（Discuz 的 `{前缀}_mobile`）。
///
/// Discuz 的模板优先级是 `?mobile=` 参数 / `*_mobile` Cookie **高于** UA
/// （见 docs/07 #72）。内置浏览器切「桌面模式」时只改 UA，若罐里已经有
/// `*_mobile=no|yes`，页面仍按旧模板渲染 —— 表现为"切了桌面模式还是移动版"。
Future<void> clearBrowseModeCookiesForHost(String baseUrl) async {
  final host = Uri.tryParse(baseUrl)?.host ?? '';
  if (host.isEmpty) return;

  final manager = webview.CookieManager.instance();
  try {
    final cookies = await manager.getCookies(url: webview.WebUri(baseUrl));
    for (final cookie in cookies.where((c) => c.name.endsWith('_mobile'))) {
      for (final domain in _domainCandidates(cookie.domain, host)) {
        try {
          await manager.deleteCookie(
            url: webview.WebUri(baseUrl),
            name: cookie.name,
            path: cookie.path ?? '/',
            domain: domain,
          );
        } catch (e) {
          AppLogger.d(
            'PAGE',
            'delete browse-mode cookie "${cookie.name}" failed: $e',
          );
        }
      }
    }
  } catch (e) {
    AppLogger.w('PAGE', 'clear browse-mode cookies for $host failed: $e');
  }
}

/// 删除某条 Cookie 时应当尝试的 domain 候选值（按序执行）。
///
/// 平台 API 的坑（`flutter_inappwebview_android` 的 `MyCookieManager.java`）：
/// - `getCookies` **只在 WebView 支持 `GET_COOKIE_INFO` 时才回填 `domain`**，
///   否则一律为 null（`cookieMap.put("domain", null)`）；
/// - 原生 `deleteCookie` 在 `domain == null` 时**不写 `Domain=` 属性**，
///   于是只会命中 host-only 的那条。
///
/// 两者叠加的结果：Discuz 那种 `Domain=.bbs.binmt.cc` 的**域 Cookie 永远删不掉**，
/// 且删除接口照样返回成功（静默）。登录页因此一直带着上一个账号的登录态，
/// 用户无法登录其他账号。
///
/// 这里把三种存储形态都试一遍：
/// - `null`    → 不带 Domain，命中 host-only 形态
/// - `.{host}` → 命中最常见的 `Domain=.bbs.binmt.cc`
/// - 平台回填的 `cookie.domain`（可能是不带点号或父域写法）
///
/// 删除不存在的 Cookie 是无副作用的空操作，多试几次的代价可以接受。
List<String?> _domainCandidates(String? cookieDomain, String host) {
  final out = <String?>[null, '.$host'];
  final raw = (cookieDomain ?? '').trim();
  if (raw.isNotEmpty && !out.contains(raw)) out.add(raw);
  return out;
}

// ==================== WebView → Dio（反向同步） ====================

/// 把 WebView 的 Cookie 转换为可写入 [CookieJar] 的 `dart:io` Cookie。
///
/// - domain：统一成**前导点号**形式，与 App 自身存 Cookie 的写法一致
///   （见 AuthProvider._parseCookieString）。不一致会因 domain 键不同而
///   与已有条目**共存**，同一个 Cookie 名被发两次。
///   某些 Android 设备取不到 domain（依赖 `WebViewFeature.GET_COOKIE_INFO`），
///   此时回退到站点 host。
/// - 单条非法（`dart:io` 的 Cookie 按 RFC 6265 严格校验 name/value，值含 `,`
///   会抛 FormatException，见 docs/07 #26）时跳过该条，不让整次回流失败。
///
/// **一律不带 expires**（当作会话 cookie）。两个原因（见 docs/07 #73）：
/// - 各端 `expiresDate` 的单位/含义都不可信：Windows 给的是 CDP 的 `expires`
///   （**秒**）；Android 在支持 `GET_COOKIE_INFO` 时算
///   `currentTimeMillis() + maxAge`，而 `maxAge` 是**秒**，于是得到
///   "现在 + N 毫秒"这种瞬时过期值
/// - App 所有罐都是 `ignoreExpires: true`（本就不按过期丢 cookie），过期值的唯一
///   实际作用，是让 `cookie_jar` 在**落盘**时静默丢弃该条
///   （`PersistCookieJar._filterPathEntries` 无视 `ignoreExpires`）
///
/// 带上它只会制造"内存有、磁盘没有"的失效 —— 重启后又弹人机验证。
List<Cookie> toJarCookies(List<webview.Cookie> webCookies, Uri siteUri) {
  final result = <Cookie>[];
  for (final wc in webCookies) {
    if (wc.name.isEmpty) continue;
    try {
      final rawDomain = (wc.domain ?? '').trim();
      final domain = rawDomain.isEmpty
          ? '.${siteUri.host}'
          : (rawDomain.startsWith('.') ? rawDomain : '.$rawDomain');

      result.add(
        Cookie(wc.name, wc.value)
          ..domain = domain
          ..path = wc.path ?? '/'
          ..secure = wc.isSecure ?? (siteUri.scheme == 'https')
          ..httpOnly = wc.isHttpOnly ?? false,
      );
    } catch (e) {
      AppLogger.d('PAGE', 'skip invalid cookie "${wc.name}": $e');
    }
  }
  return result;
}

/// WebView → Dio：把 WebView 里属于 [baseUrl] 站点的 Cookie 写回 [jar]。
///
/// 场景：在内置浏览器/登录页里过了验证码、重新登录，或站点刷新了会话 Cookie——
/// 这些 Cookie 只落在 WebView 的 CookieManager 里。不回流的话，App 后续请求仍带
/// 旧 Cookie，表现为「浏览器里明明验证通过了，App 里还是失败」。
///
/// 用 `getCookies(url:)` 而不是 `getAllCookies()`：前者天然按 URL 过滤（只返回
/// 会发给该 URL 的 Cookie），不依赖 domain 字段（Android 上可能取不到）。
///
/// **返回本次「账号罐里原本没有」的 Cookie** —— 即验证 / 防火墙新下发的客户端级
/// cookie。调用方用它们补写到本站点的其它罐（见
/// `ApiService.mirrorToAllJarsForHost`）：这类 cookie 与账号无关，而罐按
/// `{host}/{账号}` 隔离，只写活跃罐的话，切账号 / 切游客 / 重启落到别的罐就要
/// 重新验证。
Future<List<Cookie>> syncWebViewCookiesToJar({
  required CookieJar jar,
  required String baseUrl,
}) async {
  final uri = Uri.tryParse(baseUrl);
  if (uri == null || uri.host.isEmpty) return const [];

  final webCookies = await webview.CookieManager.instance().getCookies(
    url: webview.WebUri(baseUrl),
  );
  if (webCookies.isEmpty) return const [];

  final cookies = toJarCookies(webCookies, uri);
  if (cookies.isEmpty) return const [];

  // 「账号罐里已有哪些名字」必须在写入前取快照：写入之后这些 cookie 也算已有，
  // 差集就永远为空了。
  Set<String>? existingNames;
  try {
    existingNames = (await jar.loadForRequest(uri)).map((c) => c.name).toSet();
  } catch (e) {
    AppLogger.w('PAGE', '读取账号罐 cookie 失败: $e');
  }

  // saveFromResponse 按 (domain, path, name) 覆盖同名条目，不会重复累积
  await jar.saveFromResponse(uri, cookies);

  // 快照失败时不补写：宁可不扩散，也不能把整份（含账号登录态）灌进别的罐
  final extras = existingNames == null
      ? const <Cookie>[]
      : cookies.where((c) => !existingNames!.contains(c.name)).toList();
  AppLogger.i(
    'PAGE',
    'WebView → Dio 回流 ${uri.host}: ${cookies.length} 条'
        '${extras.isEmpty ? '' : '（新增 ${extras.length}: ${extras.map((c) => c.name).join(', ')}）'}',
  );
  return extras;
}