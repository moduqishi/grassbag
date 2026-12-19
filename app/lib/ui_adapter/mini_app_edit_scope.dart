import 'dart:convert';

import 'mini_app_capabilities.dart' show MiniAppCrypto;
import 'mini_app_home.dart';
import 'ui_protocol.dart';

/// Ephemeral authority for one ordinary foreground turn. The bridge's
/// sessionPolicy is transport metadata, never part of the tool arguments.
/// A model can request a build; it cannot mark that build as trusted.
class MiniAppEditScope {
  const MiniAppEditScope({
    required this.request,
    required this.full,
    required this.readOnly,
    required this.current,
    this.project,
    this.newOnly = false,
    this.editOnly = false,
    this.firstReview = false,
  });

  final String request;
  final bool full;
  final bool readOnly;
  final bool Function() current;
  final GbMiniAppPackage? project;
  final bool newOnly;
  final bool editOnly;

  // Explicitly choosing an existing project is a target, never write or
  // launch authority. Only the first reviewed save establishes a normal link.
  final bool firstReview;

  bool allowsTarget(GbMiniAppPackage? original) =>
      !firstReview || (original != null && _matches(original));

  /// Whether this foreground turn was explicitly authorized (via user-initiated
  /// Studio/Runner handoff or an existing reviewed chat link) to inspect, test,
  /// and propose reviewed edits for the given externally imported Mini-App.
  bool allowsImportedTarget(String appId) =>
      project != null && project!.importedCopy && project!.id == appId;

  static final _noSave = RegExp(
    r'(?:不|别|禁止|无需|勿|不要|不能|不许|先别|暂缓)(?:要|再|自动|直接|地|进行|做|先|实际|真的|任何|立刻|马上|\s)*'
    r'(?:保存|写入|写文件|落盘|修改|覆盖|安装|应用|更改|改|动代码|部署|提交)|'
    r'(?:仅|只)(?:想|需|要|看|做|出|提供|生成|给我|给|先|返回|\s)*(?:草案|方案|草稿|预览|建议|代码|思路|分析|检查|测试)|'
    r"(?:do not|don['’]t|never|no)\s+(?:auto[- ]?|actually\s+)?(?:sav|persist|writ|apply|edit|modif|install|chang|commit)|"
    r'\b(?:preview|draft|plan|read|test)[ -]only\b',
    caseSensitive: false,
  );
  static final _noRun = RegExp(
    r'(?:不|别|禁止|无需|勿)(?:要|自动|直接|再|实际|\s)*(?:运行|打开|启动)|'
    r"(?:do not|don['’]t|never|no)\s+(?:auto[- ]?)?(?:run|open|launch)",
    caseSensitive: false,
  );
  static final _app = RegExp(r'小程序|mini[ -]?app|scripting', caseSensitive: false);
  static final _create =
      RegExp(r'做|创建|开发|写|新增|新建|搭建|构建|制作|生成|create|build|make|implement', caseSensitive: false);
  static final _change = RegExp(
    r'改|调|编辑|新增|增加|加|修|优化|继续|实现|完善|升级|更换|换成|补充|保存|更新|开发|edit|fix|change|improve|update|add|save',
    caseSensitive: false,
  );
  static final _newProject = RegExp(
      r'(?:新建|另做|再做|另写|另外|新的|全新|另一个|另建|单独做|重新创建).{0,25}(?:小程序|mini[ -]?app)|'
      r'\b(?:new|another|separate)\s+mini[ -]?app\b',
      caseSensitive: false);
  static final _run =
      RegExp(r'打开|运行|启动|试用|实测|演示|预览|\b(?:open|run|launch|preview)\b', caseSensitive: false);

  bool get checkOnly => readOnly || _noSave.hasMatch(request);

  static const createHint =
      '新建用 miniapp_build({previewOnly:true,name,files})，由设备分配 ID，不传 appId、id、baseRevision。'
      '按 savePolicy 处理；只有 saved=true 和 revision 才表示已保存。';
  static final _freshRequest = RegExp(
    r'(?:做|写|制作|开发|构建|创建|搭建|生成)\s*(?:一?[个款套]|全新|新的)|'
    r'\b(?:build|create|make|implement)\s+an?\s+',
    caseSensitive: false,
  );
  static final _specificTarget = RegExp(
    r'导入|覆盖|已有|现有|已安装|之前|刚才|修改|修复|续改|appId|baseRevision|'
    r'\b(?:import|replace|existing|edit|fix|update)\b',
    caseSensitive: false,
  );

  bool get _requestsBuild => !firstReview && !editOnly && _app.hasMatch(request) && _create.hasMatch(request);

  // A hint is not a grant. Only a fresh, unambiguous request can be steered
  // towards a device ID. Never turn an unlinked edit into a new project.
  bool get canSuggestNewBuild =>
      full && !checkOnly && _requestsBuild && current() &&
      (newOnly || (!_specificTarget.hasMatch(request) &&
          (_newProject.hasMatch(request) || (project == null && _freshRequest.hasMatch(request)))));

  bool _matches(GbMiniAppPackage pkg) => pkg.id == project?.id && pkg.updatedAtMs == project?.updatedAtMs;

  // Restrict unattended edits to local-only source. Even a new declaration
  // not yet understood by the permission scanner must reach review.
  static bool localOnly(GbMiniAppPackage pkg) {
    if (!MiniAppHome.eligible(pkg)) return false;
    final meta = pkg.scriptingMeta;
    for (final key in ['permissions', 'capabilities', 'skills', 'entitlements']) {
      final declarations = meta[key];
      if (declarations != null &&
          (declarations is! List ||
              declarations.any((item) => key != 'permissions' || item != 'storage'))) {
        return false;
      }
    }
    return true;
  }

  bool accepts(GbMiniAppPackage pkg, {required GbMiniAppPackage? original, required bool newId}) {
    if (firstReview || !full || checkOnly || !current() || !localOnly(pkg)) return false;
    if (original == null) {
      return newId && _requestsBuild;
    }
    if (newOnly || _newProject.hasMatch(request)) return false;
    return _matches(original) && _change.hasMatch(request) && localOnly(original);
  }

  bool canRun(GbMiniAppPackage pkg) =>
      !firstReview &&
      full &&
      !readOnly &&
      current() &&
      _matches(pkg) &&
      localOnly(pkg) &&
      !_noRun.hasMatch(request) &&
      !checkOnly &&
      (_run.hasMatch(request) ||
          _change.hasMatch(request) ||
          (_app.hasMatch(request) && _create.hasMatch(request)));
}

/// The app, not the model, remembers the exact Studio choice for one handoff.
/// An edited draft, another session, or a changed project needs review. No
/// source or prompt is copied into host history or into persistent metadata.
class MiniAppStudioTarget {
  MiniAppStudioTarget({
    required this.host,
    required this.session,
    required this.lifetime,
    required String prompt,
    required GbMiniAppPackage? package,
  })  : id = package?.id,
        revision = package?.updatedAtMs,
        importedCopy = package?.importedCopy == true,
        _digest = _hash(prompt);

  final String host;
  String? session;
  final int lifetime;
  final String? id;
  final int? revision;
  final bool importedCopy;
  final String _digest;
  final _expires = DateTime.now().add(const Duration(minutes: 15));

  static String _hash(String text) => base64Url.encode(MiniAppCrypto.sha256(utf8.encode(text.trim())));

  bool matches(String hostId, String? sessionId, int epoch, String text) =>
      host == hostId &&
      session == sessionId &&
      lifetime == epoch &&
      DateTime.now().isBefore(_expires) &&
      _digest == _hash(text);

  /// For an externally imported package that the user explicitly handed off to
  /// Main Chat (e.g. tapping "AI 修报错"), allow matching even if the user
  /// tweaked the prefilled prompt before sending. Imported packages never get
  /// silent `direct` overwrite or auto-run (`localOnly` is always false), so
  /// this only keeps the user's explicit repair target alive for this session.
  bool matchesImportedSession(String hostId, String? sessionId, int epoch) =>
      importedCopy &&
      id != null &&
      host == hostId &&
      session == sessionId &&
      lifetime == epoch &&
      DateTime.now().isBefore(_expires);

  GbMiniAppPackage? resolve(GbMiniAppPackage? current) =>
      current != null && current.id == id && current.updatedAtMs == revision ? current : null;
}
