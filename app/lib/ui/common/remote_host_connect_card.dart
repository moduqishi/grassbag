import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Colors, Tooltip;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../settings/local_runtime_progress.dart';
import '../web/remote_web_login_page.dart';
import 'qr_pair_scanner_page.dart';

/// Unified "连接电脑" pairing flow shared by Onboarding, Top Bar, Settings, and Deep Links:
/// - First screen asks what the user has right now:
///   1) Scan QR code on computer (when camera available)
///   2) Paste pairing / `dsh web` link (always visible)
///   3) Prepare computer guide -> choose "我用 DSH Desktop" or "我已运行 dsh web"
/// - Stays in place after scanning / pasting, displaying target computer name and live progress:
///   `正在连接 → 正在授权 → 正在打开会话` with Cancel support.
/// - Commits host switch ONLY after both real-time WebSocket handshake and sessions API pass,
///   then presents "打开会话" as the primary action.
/// - Preserves original session, drafts, and pairing input on failure, highlighting ONE
///   actionable recovery CTA plus collapsible technical details.
class RemoteHostConnectCard extends ConsumerStatefulWidget {
  const RemoteHostConnectCard({
    super.key,
    this.onConnectedHost,
    this.connectImmediately = true,
    this.showHeader = true,
    this.initiallyShowGuide = false,
    this.autoScanLan = true,
    this.autoLaunchScanner = false,
    this.confirmBeforeConnect = false,
    this.embeddedInSheet = false,
    this.initialInput,
    this.initialToken,
    this.initialPairCode,
    this.initialName,
    this.initialAllowBadCerts = false,
    this.initialKernelId,
    this.initialDiscovery,
    this.initialDiagnosis,
    this.readyActionLabel,
    this.launchExternalBrowserOverride,
    this.onDraftChanged,
    this.onDiagnosisChanged,
  });

  /// Official 1-line CLI command installing `dsh-gbridge.tgz` via China GitHub mirror.
  static const String acceleratedInstallCommand =
      'dsh plugin add $kOfficialGbridgeAcceleratedUrl';

  /// Short guide URL meant to be opened on a computer browser where copy buttons live.
  static const String desktopShortGuideUrl = kOfficialDesktopPairingGuideUrl;

  /// Shared Desktop GUI 1-tap AI prompt used across pairing help, Auth Sheet, and Host Detail.
  static const String desktopGuiPrompt = '''请帮我安装并启用 GrassBag 官方连接助手插件（零端口冲突、无需另开第二套 Web 服务，安装后会在桌面端左侧出现「手机连接」二维码面板）：
1. 请直接使用当前桌面主控端的插件管理能力（或本机命令行工具）安装官方加速包：
   $kOfficialGbridgeAcceleratedUrl
   （若主加速源下载失败，可自动改用备用源 $kOfficialGbridgeDirectUrl ）
2. 插件启用后会自动复用当前运行的主控端实例（桌面端自动在 3081+ 零冲突端口开启局域网桥接，Web 模式直接复用原端口），无需额外启动新的 Web 服务进程；
3. 安装完成后，请在左侧栏点开「手机连接」显示配对二维码，或把配对链接发给我即可用手机 GrassBag 扫码连接。''';

  /// Called when the user confirms opening the newly connected host (or immediately when
  /// [connectImmediately] is false and host is saved).
  final ValueChanged<ManagedHost>? onConnectedHost;

  /// If true, switches to the newly verified host upon real-time + sessions verification.
  final bool connectImmediately;

  /// Whether to render the card's title row ("连接电脑").
  final bool showHeader;

  /// Whether to expand the preparation guide initially.
  final bool initiallyShowGuide;

  /// Whether to automatically trigger a lightweight background LAN/mDNS scan on native platforms.
  final bool autoScanLan;

  /// When true, opens the QR scanner immediately after mount while keeping this pairing sheet open.
  final bool autoLaunchScanner;

  /// When true (e.g. opened from a `grassbag://pair?...` deep link), displays target computer
  /// confirmation first before starting the connection.
  final bool confirmBeforeConnect;

  /// When rendered inside a modal sheet, omits the redundant outer GrassBagCard chrome.
  final bool embeddedInSheet;

  /// Optional prefilled URL/token/pair string.
  final String? initialInput;

  /// Optional prefilled token/pairCode/name/TLS flags preserved across step transitions.
  final String? initialToken;
  final String? initialPairCode;
  final String? initialName;
  final bool initialAllowBadCerts;

  /// Optional preselected remote kernel ID (defaults to `kDefaultKernelId`).
  final String? initialKernelId;

  /// Optional preloaded remote discovery result (useful for tests & previews).
  final KernelRemoteDiscovery? initialDiscovery;

  /// Optional prefilled diagnosis from an earlier attempt.
  final RemoteHostDiagnosis? initialDiagnosis;

  /// Optional override label for the primary button on the verified Ready card.
  final String? readyActionLabel;

  /// Optional external browser launcher override (for widget tests).
  final Future<bool> Function(Uri authUrl)? launchExternalBrowserOverride;

  /// Notifies parent when the user edits address/token/name/TLS flags so state survives step switches.
  final void Function({
    required String address,
    required String token,
    required String name,
    required bool allowBadCerts,
  })? onDraftChanged;

  /// Notifies parent whenever diagnosis updates or clears.
  final ValueChanged<RemoteHostDiagnosis?>? onDiagnosisChanged;

  @override
  ConsumerState<RemoteHostConnectCard> createState() => _RemoteHostConnectCardState();
}

class _RemoteHostConnectCardState extends ConsumerState<RemoteHostConnectCard>
    with WidgetsBindingObserver {
  final TextEditingController _addrCtrl = TextEditingController();
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _tokenCtrl = TextEditingController();
  final TextEditingController _usernameCtrl = TextEditingController();
  final TextEditingController _passwordCtrl = TextEditingController();
  final TextEditingController _portalUrlCtrl = TextEditingController(
    text: 'https://portal.nousresearch.com',
  );
  final FocusNode _addrFocus = FocusNode();
  final FocusNode _tokenFocus = FocusNode();

  late String _selectedKernelId;
  bool _showAdvanced = false;
  bool _showDualAdvanced = false;
  late bool _showGuide;
  int _guideTab = 0; // 0: 我用 DSH Desktop, 1: 我已运行 dsh web
  bool _showCliCommands = false;
  bool _showDesktopAdvancedCopy = false;
  int _cliOsTab = 0; // 0: macOS, 1: Windows, 2: Linux
  bool _allowBadCerts = false;
  bool _allowInsecurePublicHttp = false;
  bool _tokenManuallyEdited = false;
  String? _lastParsedHost;
  bool _obscureToken = true;
  bool _obscurePassword = true;
  bool _explicitEmptyScan = false;
  bool _awaitingDeepLinkConfirm = false;
  bool _showTechnicalDetail = false;
  bool _discovering = false;
  bool _discoveringCloud = false;
  Timer? _discoveryDebounce;
  int _discoveryGen = 0;
  KernelRemoteDiscovery? _discovery;
  KernelCloudDiscoveryResult? _cloudDiscovery;
  String? _selectedOidcProviderId;
  String? _pairCode;
  String? _capturedCookie;
  String? _selectedLanAddr;
  RemoteHostDiagnosis? _diagnosis;

  AgentKernelPort get _selectedKernel => KernelRegistry.resolve(_selectedKernelId);

  bool get _isDualLoginKernel =>
      _selectedKernel.capabilities.passwordAuth ||
      _selectedKernel.capabilities.browserPkceAuth;

  PairingStage _stage = PairingStage.idle;
  String? _targetComputerName;
  ManagedHost? _verifiedHost;
  int? _verifiedSessionCount;
  int _connectRunGen = 0;
  Completer<void>? _activeAuthCancelCompleter;
  Completer<void>? _cloudDiscoveryCancelCompleter;
  bool _awaitingBrowserCallback = false;
  bool _returnedFromBrowserWithoutCallback = false;
  String? _progressSubStatus;

  bool get _isPairingInProgress =>
      _stage == PairingStage.connecting ||
      _stage == PairingStage.authorizing ||
      _stage == PairingStage.openingSession;

  bool get _supportsInAppWebLogin =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  bool get _supportsQrScan =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  bool get _supportsLanDiscovery {
    if (kIsWeb) return false;
    final isLiveApp = WidgetsBinding.instance is WidgetsFlutterBinding &&
        !GrassBagAppleNativeUi.isTestBinding;
    return GrassBagNativeBridge.instance.isPluginVerified ||
        (GrassBagNativeBridge.instance.hasNativeChannel && isLiveApp);
  }

  void _emitDraftChanged() {
    widget.onDraftChanged?.call(
      address: _addrCtrl.text,
      token: _tokenCtrl.text,
      name: _nameCtrl.text,
      allowBadCerts: _allowBadCerts,
    );
  }

  void _setDiagnosisState(RemoteHostDiagnosis? diag) {
    _diagnosis = diag;
    _showTechnicalDetail = false;
    widget.onDiagnosisChanged?.call(diag);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _selectedKernelId = KernelRegistry.normalizeKernelId(widget.initialKernelId);
    _discovery = widget.initialDiscovery;
    final initialOidc = _discovery?.browserProviders ?? const <KernelAuthProviderOption>[];
    if (initialOidc.isNotEmpty) {
      _selectedOidcProviderId = initialOidc.first.id;
    }
    _showGuide = widget.initiallyShowGuide;
    _allowBadCerts = widget.initialAllowBadCerts;
    if (widget.initialInput != null && widget.initialInput!.trim().isNotEmpty) {
      final parsed = parseRemoteHostInput(
        widget.initialInput!.trim(),
        defaultDshPort: _selectedKernel.descriptor.defaultPort,
      );
      if (parsed != null) {
        _addrCtrl.text = parsed.address;
        if (parsed.token != null && parsed.token!.isNotEmpty) {
          _tokenCtrl.text = parsed.token!;
        }
        if (parsed.pairCode != null && parsed.pairCode!.isNotEmpty) {
          _pairCode = parsed.pairCode;
        }
        if (parsed.suggestedName != null && parsed.suggestedName!.isNotEmpty) {
          _nameCtrl.text = parsed.suggestedName!;
          _targetComputerName = parsed.suggestedName;
        }
      } else {
        _addrCtrl.text = widget.initialInput!.trim();
      }
    }
    if (widget.initialToken != null &&
        widget.initialToken!.trim().isNotEmpty &&
        _tokenCtrl.text.trim().isEmpty) {
      _tokenCtrl.text = widget.initialToken!.trim();
    }
    if (widget.initialPairCode != null &&
        widget.initialPairCode!.trim().isNotEmpty &&
        (_pairCode == null || _pairCode!.isEmpty)) {
      _pairCode = widget.initialPairCode!.trim();
    }
    if (widget.initialName != null &&
        widget.initialName!.trim().isNotEmpty &&
        _nameCtrl.text.trim().isEmpty) {
      _nameCtrl.text = widget.initialName!.trim();
      _targetComputerName = widget.initialName!.trim();
    }
    if (widget.confirmBeforeConnect && _addrCtrl.text.trim().isNotEmpty) {
      _awaitingDeepLinkConfirm = true;
    } else if (_tokenCtrl.text.trim().isNotEmpty ||
        _nameCtrl.text.trim().isNotEmpty ||
        _allowBadCerts) {
      _showAdvanced = true;
    }
    if (widget.initialDiagnosis != null) {
      _diagnosis = widget.initialDiagnosis;
      _stage = widget.initialDiagnosis!.canConnectNow
          ? PairingStage.idle
          : PairingStage.failed;
    }
    if (widget.autoScanLan && _supportsLanDiscovery && !widget.confirmBeforeConnect) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final state = ref.read(appProvider);
        if (!state.scanningLan && state.discoveredLanHosts.isEmpty) {
          unawaited(ref.read(appProvider.notifier).scanLanForHosts(silent: true));
        }
      });
    }
    if (widget.autoLaunchScanner && _supportsQrScan) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_scanQrCode());
        }
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        mounted &&
        _awaitingBrowserCallback &&
        _stage == PairingStage.authorizing) {
      setState(() {
        _returnedFromBrowserWithoutCallback = true;
        _progressSubStatus =
            '已切回 GrassBag，但尚未收到系统浏览器回跳回调。可点击下方改用「应用内浏览器登录」或取消重试。';
      });
    }
  }

  void _completeActiveAuthCancel() {
    final c = _activeAuthCancelCompleter;
    _activeAuthCancelCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    _awaitingBrowserCallback = false;
    _returnedFromBrowserWithoutCallback = false;
    _progressSubStatus = null;
  }

  void _completeCloudDiscoveryCancel() {
    final c = _cloudDiscoveryCancelCompleter;
    _cloudDiscoveryCancelCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
  }

  Future<Uri?> _runInAppPkceBrowser(
    Uri authorizeUri,
    String redirectPrefix, {
    required String hostLabel,
  }) async {
    if (!mounted) return null;
    final callbackUrl = await Navigator.of(context).push<String>(
      GrassBagPageRoute<String>(
        builder: (_) => RemoteWebLoginPage(
          hostName: hostLabel,
          baseAddress: authorizeUri.toString(),
          kernelId: _selectedKernelId,
          allowBadCertificates: _allowBadCerts,
          interceptRedirectPrefix: redirectPrefix,
          statusHint: '请在应用内完成登录授权，通过后将自动返回',
        ),
      ),
    );
    if (callbackUrl == null || callbackUrl.trim().isEmpty) return null;
    return Uri.tryParse(callbackUrl.trim());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connectRunGen++;
    _discoveryGen++;
    _completeActiveAuthCancel();
    _completeCloudDiscoveryCancel();
    _discoveryDebounce?.cancel();
    _addrCtrl.dispose();
    _nameCtrl.dispose();
    _tokenCtrl.dispose();
    _usernameCtrl.dispose();
    _passwordCtrl.dispose();
    _portalUrlCtrl.dispose();
    _addrFocus.dispose();
    _tokenFocus.dispose();
    super.dispose();
  }

  void _selectKernel(String kernelId) {
    final normalized = KernelRegistry.normalizeKernelId(kernelId);
    if (normalized == _selectedKernelId || _isPairingInProgress) return;
    _discoveryDebounce?.cancel();
    _discoveryGen++;
    setState(() {
      _selectedKernelId = normalized;
      _discovering = false;
      _discovery = null;
      _cloudDiscovery = null;
      _selectedOidcProviderId = null;
      _allowInsecurePublicHttp = false;
      _stage = PairingStage.idle;
      _setDiagnosisState(null);
    });
    if (_isDualLoginKernel && _addrCtrl.text.trim().isNotEmpty) {
      unawaited(_probeDualKernelServer(silent: true));
    }
  }

  void _scheduleDualDiscovery(String raw) {
    _discoveryDebounce?.cancel();
    final trimmed = raw.trim();
    if (!_isDualLoginKernel || trimmed.length < 4) {
      if (_discovery != null || _discovering) {
        setState(() {
          _discovering = false;
          _discovery = null;
        });
      }
      return;
    }
    _discoveryDebounce = Timer(const Duration(milliseconds: 650), () {
      if (mounted && _isDualLoginKernel && _addrCtrl.text.trim() == trimmed) {
        unawaited(_probeDualKernelServer(silent: true));
      }
    });
  }

  Future<void> _probeDualKernelServer({bool silent = false}) async {
    final raw = _addrCtrl.text.trim();
    if (raw.isEmpty) {
      if (!silent) {
        _addrFocus.requestFocus();
        ref.read(appProvider.notifier).showToast(
              '请先输入 ${_selectedKernel.descriptor.effectiveShortName} 服务器地址',
              tone: ToastTone.warn,
            );
      }
      return;
    }
    final gen = ++_discoveryGen;
    setState(() => _discovering = true);
    try {
      final result = await ref.read(appProvider.notifier).discoverRemoteKernelHost(
            raw,
            kernelId: _selectedKernelId,
            allowBadCertificates: _allowBadCerts,
            probeReverseProxyHints: true,
          );
      if (!mounted || gen != _discoveryGen) return;
      final oidcProviders = result.browserProviders;
      setState(() {
        _discovering = false;
        _discovery = result;
        if (oidcProviders.isNotEmpty &&
            (_selectedOidcProviderId == null ||
                !oidcProviders.any((p) => p.id == _selectedOidcProviderId))) {
          _selectedOidcProviderId = oidcProviders.first.id;
        }
      });
    } catch (e) {
      if (!mounted || gen != _discoveryGen) return;
      final readable = e.toString().replaceFirst(RegExp(r'^[A-Za-z_]+:\s*'), '').trim();
      setState(() {
        _discovering = false;
        _discovery = KernelRemoteDiscovery(
          reachable: false,
          diagnostics: <KernelDiscoveryDiagnostic>[
            KernelDiscoveryDiagnostic(
              code: 'probe_failed',
              severity: KernelDiagnosticSeverity.error,
              title: '暂时无法连接服务器',
              message: readable.isEmpty ? '请检查地址与网络连通性' : readable,
            ),
          ],
        );
      });
    }
  }

  Future<void> _submitDualPasswordLogin() async {
    if (_isPairingInProgress) return;
    final raw = _addrCtrl.text.trim();
    final user = _usernameCtrl.text.trim();
    final pwd = _passwordCtrl.text;
    if (raw.isEmpty) {
      _addrFocus.requestFocus();
      ref.read(appProvider.notifier).showToast('请先输入远程服务器地址', tone: ToastTone.warn);
      return;
    }
    if (user.isEmpty || pwd.isEmpty) {
      ref.read(appProvider.notifier).showToast('请输入用户名和密码', tone: ToastTone.warn);
      return;
    }
    final myGen = ++_connectRunGen;
    _completeActiveAuthCancel();
    final initialComputer = _nameCtrl.text.trim().isNotEmpty ? _nameCtrl.text.trim() : raw;
    setState(() {
      _verifiedHost = null;
      _verifiedSessionCount = null;
      _targetComputerName = initialComputer;
      _stage = PairingStage.authorizing;
      _progressSubStatus = '正在验证账号密码并签发会话凭证…';
      _setDiagnosisState(null);
    });
    try {
      final outcome = await ref.read(appProvider.notifier).loginRemoteHostWithPassword(
            rawInput: raw,
            kernelId: _selectedKernelId,
            username: user,
            password: pwd,
            hostName: _nameCtrl.text.trim().isEmpty ? null : _nameCtrl.text.trim(),
            allowBadCertificates: _allowBadCerts,
            allowInsecurePublicHttp: _allowInsecurePublicHttp,
            switchOnSuccess: widget.connectImmediately,
            isCancelled: () => !mounted || _connectRunGen != myGen,
            onStageChanged: (nextStage, {String? computerName}) {
              if (!mounted || _connectRunGen != myGen) return;
              setState(() {
                _stage = nextStage;
                if (nextStage == PairingStage.openingSession) {
                  _progressSubStatus = '正在建立实时网关连接并拉取会话…';
                }
                if (computerName != null && computerName.trim().isNotEmpty) {
                  _targetComputerName = computerName.trim();
                }
              });
            },
          );
      _finishDualConnectOutcome(outcome, raw, myGen);
    } catch (e) {
      if (!mounted || _connectRunGen != myGen) return;
      _finishDualConnectOutcome(
        RemoteConnectOutcome(
          diagnosis: RemoteHostDiagnosis(
            kind: RemoteDiagnosisKind.needsAuth,
            title: '账号密码登录失败',
            message: GrassBagController.formatReadableError(e),
            technicalDetail: e.toString(),
            normalizedAddress: raw,
          ),
          connected: false,
        ),
        raw,
        myGen,
      );
    }
  }

  Future<void> _submitDualBrowserLogin({
    String? providerId,
    bool inAppWebView = false,
  }) async {
    if (_isPairingInProgress) return;
    final raw = _addrCtrl.text.trim();
    if (raw.isEmpty) {
      _addrFocus.requestFocus();
      ref.read(appProvider.notifier).showToast('请先输入远程服务器地址', tone: ToastTone.warn);
      return;
    }
    final myGen = ++_connectRunGen;
    _completeActiveAuthCancel();
    final cancelCompleter = Completer<void>();
    _activeAuthCancelCompleter = cancelCompleter;
    final initialComputer = _nameCtrl.text.trim().isNotEmpty ? _nameCtrl.text.trim() : raw;
    setState(() {
      _verifiedHost = null;
      _verifiedSessionCount = null;
      _targetComputerName = initialComputer;
      _stage = PairingStage.authorizing;
      _awaitingBrowserCallback = !inAppWebView;
      _returnedFromBrowserWithoutCallback = false;
      _progressSubStatus = inAppWebView
          ? '正在应用内浏览器完成授权…'
          : '正在等待系统浏览器完成授权并返回…';
      _setDiagnosisState(null);
    });
    try {
      final outcome = await ref.read(appProvider.notifier).loginRemoteHostWithBrowser(
            rawInput: raw,
            kernelId: _selectedKernelId,
            providerId: providerId ?? _selectedOidcProviderId,
            hostName: _nameCtrl.text.trim().isEmpty ? null : _nameCtrl.text.trim(),
            allowBadCertificates: _allowBadCerts,
            allowInsecurePublicHttp: _allowInsecurePublicHttp,
            switchOnSuccess: widget.connectImmediately,
            launchExternalBrowserOverride: widget.launchExternalBrowserOverride,
            runInAppBrowser: inAppWebView
                ? (authUri, prefix) => _runInAppPkceBrowser(
                      authUri,
                      prefix,
                      hostLabel: initialComputer,
                    )
                : null,
            cancelSignal: cancelCompleter.future,
            isCancelled: () => !mounted || _connectRunGen != myGen,
            onStageChanged: (nextStage, {String? computerName}) {
              if (!mounted || _connectRunGen != myGen) return;
              setState(() {
                _stage = nextStage;
                if (nextStage == PairingStage.openingSession) {
                  _awaitingBrowserCallback = false;
                  _returnedFromBrowserWithoutCallback = false;
                  _progressSubStatus = '已获取授权令牌，正在建立实时网关连接…';
                }
                if (computerName != null && computerName.trim().isNotEmpty) {
                  _targetComputerName = computerName.trim();
                }
              });
            },
          );
      _finishDualConnectOutcome(outcome, raw, myGen);
    } catch (e) {
      if (!mounted || _connectRunGen != myGen) return;
      _finishDualConnectOutcome(
        RemoteConnectOutcome(
          diagnosis: RemoteHostDiagnosis(
            kind: RemoteDiagnosisKind.needsAuth,
            title: '浏览器登录未完成',
            message: GrassBagController.formatReadableError(e),
            technicalDetail: e.toString(),
            normalizedAddress: raw,
          ),
          connected: false,
        ),
        raw,
        myGen,
      );
    } finally {
      if (identical(_activeAuthCancelCompleter, cancelCompleter)) {
        _activeAuthCancelCompleter = null;
      }
      _awaitingBrowserCallback = false;
      _returnedFromBrowserWithoutCallback = false;
    }
  }

  Future<void> _submitDualSessionToken() async {
    if (_isPairingInProgress) return;
    final raw = _addrCtrl.text.trim();
    final tok = _tokenCtrl.text.trim();
    if (raw.isEmpty) {
      _addrFocus.requestFocus();
      ref.read(appProvider.notifier).showToast('请先输入远程服务器地址', tone: ToastTone.warn);
      return;
    }
    if (tok.isEmpty) {
      _tokenFocus.requestFocus();
      ref.read(appProvider.notifier).showToast('请先输入 Deployment Session Token', tone: ToastTone.warn);
      return;
    }
    final myGen = ++_connectRunGen;
    _completeActiveAuthCancel();
    setState(() {
      _verifiedHost = null;
      _verifiedSessionCount = null;
      _targetComputerName = _nameCtrl.text.trim().isNotEmpty ? _nameCtrl.text.trim() : raw;
      _stage = PairingStage.authorizing;
      _progressSubStatus = '正在校验 Session Token…';
      _setDiagnosisState(null);
    });
    try {
      final outcome = await ref.read(appProvider.notifier).loginRemoteHostWithSessionToken(
            rawInput: raw,
            kernelId: _selectedKernelId,
            sessionToken: tok,
            hostName: _nameCtrl.text.trim().isEmpty ? null : _nameCtrl.text.trim(),
            allowBadCertificates: _allowBadCerts,
            allowInsecurePublicHttp: _allowInsecurePublicHttp,
            switchOnSuccess: widget.connectImmediately,
            isCancelled: () => !mounted || _connectRunGen != myGen,
            onStageChanged: (nextStage, {String? computerName}) {
              if (!mounted || _connectRunGen != myGen) return;
              setState(() {
                _stage = nextStage;
                if (nextStage == PairingStage.openingSession) {
                  _progressSubStatus = '正在建立实时网关连接并拉取会话…';
                }
                if (computerName != null && computerName.trim().isNotEmpty) {
                  _targetComputerName = computerName.trim();
                }
              });
            },
          );
      _finishDualConnectOutcome(outcome, raw, myGen);
    } catch (e) {
      if (!mounted || _connectRunGen != myGen) return;
      _finishDualConnectOutcome(
        RemoteConnectOutcome(
          diagnosis: RemoteHostDiagnosis(
            kind: RemoteDiagnosisKind.needsAuth,
            title: '令牌校验失败',
            message: GrassBagController.formatReadableError(e),
            technicalDetail: e.toString(),
            normalizedAddress: raw,
          ),
          connected: false,
        ),
        raw,
        myGen,
      );
    }
  }

  Future<void> _discoverCloudInstances({bool inAppWebView = false}) async {
    if (_discoveringCloud || _isPairingInProgress) return;
    final portalUrl = _portalUrlCtrl.text.trim();
    if (portalUrl.isEmpty) {
      ref.read(appProvider.notifier).showToast('请输入云端门户地址', tone: ToastTone.warn);
      return;
    }
    _completeCloudDiscoveryCancel();
    final cancelCompleter = Completer<void>();
    _cloudDiscoveryCancelCompleter = cancelCompleter;
    setState(() => _discoveringCloud = true);
    try {
      final res = await ref.read(appProvider.notifier).discoverCloudKernelInstances(
            kernelId: _selectedKernelId,
            portalBaseUrl: portalUrl,
            allowBadCertificates: _allowBadCerts,
            launchExternalBrowserOverride: widget.launchExternalBrowserOverride,
            runInAppBrowser: inAppWebView
                ? (authUri, prefix) => _runInAppPkceBrowser(
                      authUri,
                      prefix,
                      hostLabel: '云端门户登录',
                    )
                : null,
            cancelSignal: cancelCompleter.future,
            existingPortalAccessToken: _cloudDiscovery?.portalAccessToken,
            existingPortalRefreshToken: _cloudDiscovery?.portalRefreshToken,
          );
      if (!mounted) return;
      setState(() {
        _discoveringCloud = false;
        _cloudDiscovery = res;
      });
      if (res.instances.isEmpty) {
        ref.read(appProvider.notifier).showToast('当前账号下未发现可用的云端实例', tone: ToastTone.info);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _discoveringCloud = false);
      if (cancelCompleter.isCompleted || e.toString().contains('login_cancelled')) {
        ref.read(appProvider.notifier).showToast('已取消云端实例发现', tone: ToastTone.info);
        return;
      }
      ref.read(appProvider.notifier).showError('发现云端实例失败', error: e);
    } finally {
      if (identical(_cloudDiscoveryCancelCompleter, cancelCompleter)) {
        _cloudDiscoveryCancelCompleter = null;
      }
    }
  }

  Future<void> _connectCloudInstance(KernelCloudInstance instance) async {
    final cloud = _cloudDiscovery;
    if (cloud == null || _isPairingInProgress) return;
    final myGen = ++_connectRunGen;
    _completeActiveAuthCancel();
    setState(() {
      _verifiedHost = null;
      _verifiedSessionCount = null;
      _targetComputerName = instance.name;
      _stage = PairingStage.authorizing;
      _progressSubStatus = '正在签发云端实例连接凭证…';
      _setDiagnosisState(null);
    });
    try {
      final outcome = await ref.read(appProvider.notifier).connectCloudKernelInstance(
            kernelId: _selectedKernelId,
            portalBaseUrl: _portalUrlCtrl.text.trim(),
            portalAccessToken: cloud.portalAccessToken,
            instance: instance,
            allowBadCertificates: _allowBadCerts,
            switchOnSuccess: widget.connectImmediately,
            isCancelled: () => !mounted || _connectRunGen != myGen,
            onStageChanged: (nextStage, {String? computerName}) {
              if (!mounted || _connectRunGen != myGen) return;
              setState(() {
                _stage = nextStage;
                if (nextStage == PairingStage.openingSession) {
                  _progressSubStatus = '正在建立云端实时网关连接…';
                }
                if (computerName != null && computerName.trim().isNotEmpty) {
                  _targetComputerName = computerName.trim();
                }
              });
            },
          );
      _finishDualConnectOutcome(outcome, instance.url, myGen);
    } catch (e) {
      if (!mounted || _connectRunGen != myGen) return;
      _finishDualConnectOutcome(
        RemoteConnectOutcome(
          diagnosis: RemoteHostDiagnosis(
            kind: RemoteDiagnosisKind.needsAuth,
            title: '连接云端实例失败',
            message: GrassBagController.formatReadableError(e),
            technicalDetail: e.toString(),
            normalizedAddress: instance.url,
            hostName: instance.name,
          ),
          connected: false,
        ),
        instance.url,
        myGen,
      );
    }
  }

  void _finishDualConnectOutcome(RemoteConnectOutcome outcome, String raw, int myGen) {
    if (!mounted || _connectRunGen != myGen) return;
    _awaitingBrowserCallback = false;
    _returnedFromBrowserWithoutCallback = false;
    _progressSubStatus = null;
    if (outcome.cancelled) {
      setState(() => _stage = PairingStage.idle);
      return;
    }
    setState(() {
      _applyDiagnosisFields(outcome.diagnosis, raw);
      if (outcome.connected && outcome.host != null) {
        _verifiedHost = outcome.host;
        _verifiedSessionCount = outcome.sessionCount;
        _targetComputerName = outcome.host!.name;
        _stage = PairingStage.ready;
      } else {
        _stage = PairingStage.failed;
      }
    });
  }

  Future<void> _scanQrCode() async {
    if (_isPairingInProgress) return;
    final raw = await Navigator.of(context).push<String>(
      GrassBagPageRoute<String>(
        builder: (_) => const QrPairScannerPage(),
      ),
    );
    if (!mounted || raw == null || raw.trim().isEmpty) return;
    await _applyParsedRemoteText(raw.trim(), sourceLabel: '二维码');
  }

  Future<void> _applyParsedRemoteText(String text, {required String sourceLabel}) async {
    final parsed = parseRemoteHostInput(text);
    if (parsed == null) {
      _addrCtrl.text = text;
      setState(() {
        _capturedCookie = null;
        _pairCode = null;
        _awaitingDeepLinkConfirm = false;
        _verifiedHost = null;
        _stage = PairingStage.failed;
        _setDiagnosisState(const RemoteHostDiagnosis(
          kind: RemoteDiagnosisKind.invalidAddress,
          title: '未识别到有效链接',
          message: '请扫描电脑端「手机连接」二维码，或粘贴完整连接链接。',
        ));
      });
      _emitDraftChanged();
      return;
    }
    final addrChanged = _addrCtrl.text.trim() != parsed.address;
    _addrCtrl.text = parsed.address;
    if (parsed.token != null && parsed.token!.isNotEmpty) {
      _tokenCtrl.text = parsed.token!;
    } else if (addrChanged) {
      _tokenCtrl.clear();
    }
    _pairCode = parsed.pairCode;
    if (parsed.suggestedName != null && parsed.suggestedName!.isNotEmpty) {
      if (addrChanged || _nameCtrl.text.trim().isEmpty) {
        _nameCtrl.text = parsed.suggestedName!;
      }
      _targetComputerName = parsed.suggestedName;
    } else {
      _targetComputerName = parsed.address;
    }
    setState(() {
      if (addrChanged) _capturedCookie = null;
      _allowInsecurePublicHttp = false;
      _tokenManuallyEdited = false;
      _lastParsedHost = parsed.address;
      _selectedLanAddr = null;
      _awaitingDeepLinkConfirm = false;
      _verifiedHost = null;
      _verifiedSessionCount = null;
      _stage = PairingStage.idle;
      _setDiagnosisState(null);
    });
    _emitDraftChanged();
    await _connectNow();
  }

  Future<void> _pasteFromClipboard() async {
    if (_isPairingInProgress) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      ref.read(appProvider.notifier).showToast('剪贴板为空，请先复制连接链接', tone: ToastTone.info);
      return;
    }
    final parsed = parseRemoteHostInput(text);
    final looksBareToken = _addrCtrl.text.trim().isNotEmpty &&
        parsed == null &&
        !text.contains('://') &&
        !text.contains('/') &&
        RegExp(r'^[A-Za-z0-9._~+/=-]{8,}$').hasMatch(text);
    if (looksBareToken) {
      _tokenCtrl.text = text;
      setState(() {
        _showAdvanced = true;
        _awaitingDeepLinkConfirm = false;
        _stage = PairingStage.idle;
        _setDiagnosisState(null);
      });
      _emitDraftChanged();
      await _connectNow();
      return;
    }
    await _applyParsedRemoteText(text, sourceLabel: '剪贴板');
  }

  void _cancelPairing() {
    if (!_isPairingInProgress) return;
    _connectRunGen++;
    _completeActiveAuthCancel();
    unawaited(GrassBagNativeBridge.instance.dismissAuthWebBrowser());
    setState(() {
      _stage = PairingStage.idle;
      _setDiagnosisState(null);
    });
    ref.read(appProvider.notifier).showToast('已取消连接', tone: ToastTone.info);
  }

  Future<void> _openInAppWebLogin() async {
    final parsed = parseRemoteHostInput(
      _addrCtrl.text.trim(),
      defaultDshPort: _selectedKernel.descriptor.defaultPort,
    );
    if (parsed == null) {
      ref.read(appProvider.notifier).showToast('请先填写或粘贴远程服务器地址', tone: ToastTone.warn);
      return;
    }
    final displayName =
        _nameCtrl.text.trim().isNotEmpty ? _nameCtrl.text.trim() : (parsed.suggestedName ?? '远程主机');
    final cookie = await Navigator.of(context).push<String>(
      GrassBagPageRoute<String>(
        builder: (_) => RemoteWebLoginPage(
          hostName: displayName,
          baseAddress: parsed.address,
          kernelId: _selectedKernelId,
          allowBadCertificates: _allowBadCerts,
        ),
      ),
    );
    if (!mounted || cookie == null || cookie.trim().isEmpty) return;
    setState(() => _capturedCookie = cookie.trim());
    await _connectNow(preferCapturedCookie: true);
  }

  void _applyDiagnosisFields(RemoteHostDiagnosis diag, String raw) {
    if (diag.normalizedAddress != null && diag.normalizedAddress != raw) {
      _addrCtrl.text = diag.normalizedAddress!;
    }
    if (diag.extractedToken != null &&
        diag.extractedToken!.isNotEmpty &&
        _tokenCtrl.text.trim().isEmpty) {
      _tokenCtrl.text = diag.extractedToken!;
    }
    if (diag.extractedPairCode != null && diag.extractedPairCode!.isNotEmpty) {
      _pairCode = diag.extractedPairCode;
    }
    if (diag.capturedCookie != null && diag.capturedCookie!.isNotEmpty) {
      _capturedCookie = diag.capturedCookie;
    }
    if (diag.hostName != null && diag.hostName!.trim().isNotEmpty) {
      _targetComputerName = diag.hostName!.trim();
    }
    _setDiagnosisState(diag);
    _emitDraftChanged();
  }

  Future<void> _connectNow({bool preferCapturedCookie = false}) async {
    if (_isPairingInProgress) return;
    final raw = _addrCtrl.text.trim();
    if (raw.isEmpty) {
      _addrFocus.requestFocus();
      ref.read(appProvider.notifier).showToast('请先扫码，或粘贴电脑上的连接链接', tone: ToastTone.warn);
      return;
    }
    final parsed = parseRemoteHostInput(
      raw,
      defaultDshPort: _selectedKernel.descriptor.defaultPort,
    );
    final initialComputer = _nameCtrl.text.trim().isNotEmpty
        ? _nameCtrl.text.trim()
        : (parsed?.suggestedName ?? raw);
    final myGen = ++_connectRunGen;
    _completeActiveAuthCancel();

    setState(() {
      _awaitingDeepLinkConfirm = false;
      _verifiedHost = null;
      _verifiedSessionCount = null;
      _targetComputerName = initialComputer;
      _stage = PairingStage.connecting;
      _progressSubStatus = null;
      _setDiagnosisState(null);
    });

    final ctrl = ref.read(appProvider.notifier);
    // Prefer an embedded token/pairCode in a freshly pasted URL over any stale cached _tokenCtrl!
    final embeddedToken = parsed?.token?.trim();
    final embeddedPairCode = parsed?.pairCode?.trim();
    if (embeddedToken != null && embeddedToken.isNotEmpty && !_tokenManuallyEdited) {
      if (_tokenCtrl.text.trim() != embeddedToken) {
        _tokenCtrl.text = embeddedToken;
      }
    }
    if (embeddedPairCode != null && embeddedPairCode.isNotEmpty) {
      _pairCode = embeddedPairCode;
    }
    if (parsed != null) {
      _lastParsedHost = parsed.address;
    }
    final tokenText = preferCapturedCookie
        ? ''
        : ((embeddedToken != null && embeddedToken.isNotEmpty && !_tokenManuallyEdited)
            ? embeddedToken
            : _tokenCtrl.text.trim());

    try {
      final outcome = await ctrl.connectRemoteInput(
        raw,
        name: _nameCtrl.text.trim().isEmpty ? null : _nameCtrl.text.trim(),
        token: tokenText.isEmpty ? null : tokenText,
        pairCode: _pairCode,
        cookie: _capturedCookie,
        kernelId: _selectedKernelId,
        authMode: preferCapturedCookie ? 'cookie' : ManagedHost.defaultAuthMode,
        allowBadCertificates: _allowBadCerts,
        allowInsecurePublicHttp: _allowInsecurePublicHttp,
        switchOnSuccess: widget.connectImmediately,
        isCancelled: () => !mounted || _connectRunGen != myGen,
        onStageChanged: (nextStage, {String? computerName}) {
          if (!mounted || _connectRunGen != myGen) return;
          setState(() {
            _stage = nextStage;
            if (computerName != null && computerName.trim().isNotEmpty) {
              _targetComputerName = computerName.trim();
            }
          });
        },
      );

      if (!mounted || _connectRunGen != myGen) return;
      if (outcome.cancelled) {
        setState(() {
          _stage = PairingStage.idle;
        });
        return;
      }

      setState(() {
        _applyDiagnosisFields(outcome.diagnosis, raw);
        if (outcome.connected && outcome.host != null) {
          _verifiedHost = outcome.host;
          _verifiedSessionCount = outcome.sessionCount;
          _targetComputerName = outcome.host!.name;
          _stage = PairingStage.ready;
        } else {
          _stage = PairingStage.failed;
          if (outcome.diagnosis.kind == RemoteDiagnosisKind.needsAuth) {
            _showAdvanced = true;
          }
        }
      });
    } catch (e) {
      if (!mounted || _connectRunGen != myGen) return;
      setState(() {
        _stage = PairingStage.failed;
        _setDiagnosisState(RemoteHostDiagnosis(
          kind: RemoteDiagnosisKind.unreachable,
          title: '连接未完成',
          message: GrassBagController.formatReadableError(e),
          technicalDetail: e.toString(),
          normalizedAddress: parsed?.address ?? raw,
          hostName: initialComputer,
        ));
      });
    }
  }

  Future<void> _onTapLanHost(DiscoveredLanHost h) async {
    if (_isPairingInProgress) return;
    final changed = _addrCtrl.text.trim() != h.address;
    _addrCtrl.text = h.address;
    _nameCtrl.text = h.name;
    _targetComputerName = h.name;
    setState(() {
      if (changed) {
        _capturedCookie = null;
        _tokenCtrl.clear();
        _pairCode = null;
        _tokenManuallyEdited = false;
      }
      _allowInsecurePublicHttp = false;
      _lastParsedHost = h.address;
      _selectedLanAddr = h.address;
      _awaitingDeepLinkConfirm = false;
      _verifiedHost = null;
      _stage = PairingStage.idle;
      _setDiagnosisState(null);
    });
    _emitDraftChanged();
    await _connectNow();
  }

  void _focusReplaceLink() {
    setState(() {
      _stage = PairingStage.idle;
      _setDiagnosisState(null);
    });
    _addrFocus.requestFocus();
    _addrCtrl.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _addrCtrl.text.length,
    );
  }

  void _copyText(String content, String toastMsg) {
    Clipboard.setData(ClipboardData(text: content));
    ref.read(appProvider.notifier).showToast(toastMsg, tone: ToastTone.ok);
  }

  (String label, String cmd) _currentCliCommand(KernelRuntimeDescriptor kernelDesc) {
    final cliWeb = kernelDesc.cliWebCommand;
    return switch (_cliOsTab) {
      0 => (
          'macOS 终端（自动绑定当前网卡 IP）',
          '$cliWeb '
              r'--host $(ipconfig getifaddr $(route -n get default 2>/dev/null | awk "/interface:/{print \$2}" | head -n1) 2>/dev/null || ipconfig getifaddr en0) --no-open',
        ),
      1 => (
          'Windows PowerShell（自动绑定当前网卡 IP）',
          r'$ip=(Get-NetRoute -DestinationPrefix 0.0.0.0/0 | Sort-Object RouteMetric | Select-Object -First 1 | Get-NetIPAddress -AddressFamily IPv4).IPAddress; '
              '$cliWeb '
              r'--host $ip --no-open',
        ),
      _ => (
          'Linux 终端（自动绑定当前网卡 IP）',
          '$cliWeb '
              r'--host $(ip -4 route get 1.1.1.1 | awk "{for(i=1;i<=NF;i++) if(\$i==\"src\") {print \$(i+1); exit}}") --no-open',
        ),
    };
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          scanningLan: s.scanningLan,
          discoveredLanHosts: s.discoveredLanHosts,
          kernel: s.kernel,
          kernelDesc: s.kernel.descriptor,
        ),
      ),
    );
    final ctrl = ref.read(appProvider.notifier);
    final diag = _diagnosis;
    final remoteKernels = <AgentKernelPort>[
      for (final k in KernelRegistry.remoteAdapters)
        k.descriptor.kernelId == kDefaultKernelId ? slice.kernel : k,
    ];
    final selectedKernelIdx = remoteKernels
        .indexWhere((k) =>
            k.descriptor.kernelId == _selectedKernelId ||
            (_selectedKernelId == kDefaultKernelId && identical(k, slice.kernel)))
        .clamp(0, remoteKernels.isEmpty ? 0 : remoteKernels.length - 1);

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.showHeader) ...[
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.desktopcomputer,
                color: t.primary,
                size: 36,
                iconSize: 17,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _isDualLoginKernel
                          ? '连接远程 ${_selectedKernel.descriptor.effectiveShortName}'
                          : '连接电脑',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],

        if (remoteKernels.length > 1 &&
            !_awaitingDeepLinkConfirm &&
            !_isPairingInProgress &&
            _stage != PairingStage.ready) ...[
          GrassBagLiquidSegmentedControl(
            key: const ValueKey('pair-kernel-segmented'),
            labels: [
              for (final k in remoteKernels) k.descriptor.effectiveShortName,
            ],
            selectedIndex: selectedKernelIdx,
            height: 36,
            tier: slice.glassTier,
            onSelected: (idx) {
              if (idx >= 0 && idx < remoteKernels.length) {
                final picked = remoteKernels[idx];
                _selectKernel(
                  identical(picked, slice.kernel)
                      ? kDefaultKernelId
                      : picked.descriptor.kernelId,
                );
              }
            },
          ),
          const SizedBox(height: 12),
        ],

        // -------------------------------------------------------------------
        // A. Deep-link confirmation gate ("先展示目标电脑再继续")
        // -------------------------------------------------------------------
        if (_awaitingDeepLinkConfirm && _stage == PairingStage.idle) ...[
          _DeepLinkConfirmCard(
            computerName: _targetComputerName ?? _addrCtrl.text.trim(),
            address: _addrCtrl.text.trim(),
            tier: slice.glassTier,
            onConfirm: _connectNow,
            onCancel: () {
              setState(() {
                _awaitingDeepLinkConfirm = false;
              });
            },
          ),
          const SizedBox(height: 10),
        ],

        // -------------------------------------------------------------------
        // B. Live in-place pairing progress stepper (stays on page after scan!)
        // -------------------------------------------------------------------
        if (_isPairingInProgress) ...[
          _PairingProgressCard(
            computerName: _targetComputerName ?? _addrCtrl.text.trim(),
            address: _addrCtrl.text.trim(),
            stage: _stage,
            subStatus: _progressSubStatus,
            tier: slice.glassTier,
            onSwitchToInAppBrowser: (_awaitingBrowserCallback &&
                    _supportsInAppWebLogin &&
                    _isDualLoginKernel)
                ? () {
                    _cancelPairing();
                    unawaited(_submitDualBrowserLogin(inAppWebView: true));
                  }
                : null,
            onSwitchToProxyWebLogin: (_returnedFromBrowserWithoutCallback &&
                    _supportsInAppWebLogin &&
                    _isDualLoginKernel)
                ? () {
                    _cancelPairing();
                    unawaited(_openInAppWebLogin());
                  }
                : null,
            onCancel: _cancelPairing,
          ),
        ]
        // -------------------------------------------------------------------
        // C. Verified Ready state — ONLY after WS handshake + sessions API pass
        // -------------------------------------------------------------------
        else if (_stage == PairingStage.ready && _verifiedHost != null) ...[
          _PairingReadyCard(
            host: _verifiedHost!,
            sessionCount: _verifiedSessionCount,
            message: diag?.message ?? '连接已就绪，可以开始对话。',
            actionLabel: widget.readyActionLabel ?? '打开会话',
            tier: slice.glassTier,
            onOpenSession: () {
              final host = _verifiedHost!;
              widget.onConnectedHost?.call(host);
            },
          ),
        ]
        // -------------------------------------------------------------------
        // D. Dual-Mode Login flow for remote password / browser PKCE kernels
        // -------------------------------------------------------------------
        else if (_isDualLoginKernel) ...[
          _buildDualLoginFlow(t, slice.glassTier, diag),
        ]
        // -------------------------------------------------------------------
        // E. Normal / Recovery first-screen pairing actions (DSH)
        // -------------------------------------------------------------------
        else ...[
          // Action 1: Scan QR code on computer (mobile / macOS camera devices)
          if (_supportsQrScan && diag == null) ...[
            GrassBagPrimaryGlassButton(
              key: const ValueKey('pair-scan-qr-btn'),
              label: '扫电脑二维码',
              icon: CupertinoIcons.qrcode_viewfinder,
              height: 44,
              tier: slice.glassTier,
              insideGlass: true,
              onTap: _scanQrCode,
            ),
            const SizedBox(height: 10),
          ],

          // Action 2: Always-visible Paste Link bar & smart input
          GrassBagTextField(
            key: const ValueKey('pair-link-input'),
            controller: _addrCtrl,
            focusNode: _addrFocus,
            placeholder: '连接地址',
            insideGlass: true,
            monospace: true,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.done,
            fontSize: 13,
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
            suffix: ValueListenableBuilder<TextEditingValue>(
              valueListenable: _addrCtrl,
              builder: (_, val, __) {
                if (val.text.isNotEmpty) {
                  return GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      _addrCtrl.clear();
                      _tokenCtrl.clear();
                      _pairCode = null;
                      _capturedCookie = null;
                      _selectedLanAddr = null;
                      _allowInsecurePublicHttp = false;
                      _tokenManuallyEdited = false;
                      _lastParsedHost = null;
                      setState(() {
                        _stage = PairingStage.idle;
                        _setDiagnosisState(null);
                      });
                      _emitDraftChanged();
                    },
                    child: Tooltip(
                      message: '清空链接',
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: Center(
                          child: Icon(
                            CupertinoIcons.xmark_circle_fill,
                            size: 16,
                            color: t.text3,
                          ),
                        ),
                      ),
                    ),
                  );
                }
                return Padding(
                  padding: const EdgeInsets.only(right: 5),
                  child: GrassBagSpringTap(
                    key: const ValueKey('pair-paste-link-btn'),
                    enablePointerGlow: false,
                    haptic: true,
                    onTap: _pasteFromClipboard,
                    child: GrassBagFresnelGlassSurface(
                      borderRadius: 10,
                      innerWell: true,
                      interactive: true,
                      tintColor: t.primarySoft,
                      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(CupertinoIcons.doc_on_clipboard, size: 12.5, color: t.primary),
                          const SizedBox(width: 4),
                          Text(
                            '粘贴连接链接',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: t.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
            onChanged: (v) {
              _allowInsecurePublicHttp = false;
              final parsed = parseRemoteHostInput(v.trim());
              final embeddedTok = parsed?.token?.trim();
              final embeddedPair = parsed?.pairCode?.trim();
              final hostChanged = parsed != null &&
                  _lastParsedHost != null &&
                  parsed.address.toLowerCase() != _lastParsedHost!.toLowerCase();
              if (embeddedTok != null && embeddedTok.isNotEmpty) {
                _tokenCtrl.text = embeddedTok;
                _tokenManuallyEdited = false;
              } else if (!_tokenManuallyEdited &&
                  (hostChanged || (embeddedPair != null && embeddedPair.isNotEmpty))) {
                _tokenCtrl.clear();
                _tokenManuallyEdited = false;
              }
              if (parsed != null) {
                _lastParsedHost = parsed.address;
              }
              _emitDraftChanged();
              if (_diagnosis != null ||
                  _capturedCookie != null ||
                  _selectedLanAddr != null ||
                  _pairCode != null) {
                setState(() {
                  _capturedCookie = null;
                  _selectedLanAddr = null;
                  _pairCode = embeddedPair;
                  _stage = PairingStage.idle;
                  _setDiagnosisState(null);
                });
              } else {
                setState(() {
                  _pairCode = embeddedPair;
                });
              }
            },
            onSubmitted: (_) => _connectNow(),
          ),

          // Primary Connect CTA when user typed/pasted a link (and no failure banner overriding primary CTA)
          if (diag == null && _addrCtrl.text.trim().isNotEmpty && !_awaitingDeepLinkConfirm) ...[
            const SizedBox(height: 10),
            GrassBagPrimaryGlassButton(
              key: const ValueKey('pair-connect-submit-btn'),
              label: '连接这台电脑',
              icon: CupertinoIcons.arrow_right_circle_fill,
              height: 44,
              tier: slice.glassTier,
              insideGlass: true,
              onTap: _connectNow,
            ),
          ] else if (diag == null && !_supportsQrScan && !_awaitingDeepLinkConfirm) ...[
            const SizedBox(height: 10),
            GrassBagPrimaryGlassButton(
              key: const ValueKey('pair-paste-primary-btn'),
              label: '粘贴连接链接并连接',
              icon: CupertinoIcons.doc_on_clipboard,
              height: 44,
              tier: slice.glassTier,
              insideGlass: true,
              onTap: _pasteFromClipboard,
            ),
          ],

          // Live Failure Recovery Banner (single primary actionable CTA + collapsible tech details)
          if (diag != null && _stage == PairingStage.failed) ...[
            const SizedBox(height: 10),
            GrassBagStatusBanner(
              key: const ValueKey('pair-failure-banner'),
              tone: diag.kind == RemoteDiagnosisKind.selfDevice ||
                      diag.needsWebOrTokenAuth
                  ? GrassBagBannerTone.warn
                  : GrassBagBannerTone.error,
              icon: diag.needsWebOrTokenAuth
                  ? CupertinoIcons.lock_shield_fill
                  : (diag.kind == RemoteDiagnosisKind.selfDevice
                      ? CupertinoIcons.info_circle_fill
                      : CupertinoIcons.exclamationmark_triangle_fill),
              title: diag.title,
              message: diag.message,
              padding: const EdgeInsets.all(12),
              borderRadius: 16,
              action: _buildSingleCtaFailureActions(diag, slice.glassTier),
            ),
          ],

          // Nearby Devices — ONLY displayed on native platforms when scanning OR results exist
          // (or when an explicit rescan returned empty, highlighting "扫码或粘贴链接")
          GrassBagSmoothDisclosure(
            expanded: _supportsLanDiscovery &&
                (slice.discoveredLanHosts.isNotEmpty ||
                    slice.scanningLan ||
                    _explicitEmptyScan),
            fade: false,
            child: !(_supportsLanDiscovery &&
                    (slice.discoveredLanHosts.isNotEmpty ||
                        slice.scanningLan ||
                        _explicitEmptyScan))
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(top: 11),
                    child: _NearbyDevicesSection(
                      scanning: slice.scanningLan,
                      hosts: slice.discoveredLanHosts,
                      selectedAddr: _selectedLanAddr,
                      tier: slice.glassTier,
                      onRescan: () {
                        setState(() => _explicitEmptyScan = true);
                        ctrl.scanLanForHosts(silent: true);
                      },
                      onSelectHost: _onTapLanHost,
                      onScanOrPaste: _supportsQrScan ? _scanQrCode : _pasteFromClipboard,
                    ),
                  ),
          ),

          // Action 3: "电脑上还没有链接？" + Collapsible Manual / Advanced Options row
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: GestureDetector(
                  key: const ValueKey('pair-prepare-guide-btn'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _showGuide = !_showGuide),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 2),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          CupertinoIcons.desktopcomputer,
                          size: 13.5,
                          color: t.primary,
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            _showGuide ? '收起电脑准备说明' : '电脑上还没有链接？',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: t.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              GestureDetector(
                key: const ValueKey('pair-advanced-toggle'),
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _showAdvanced = !_showAdvanced),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _showAdvanced
                            ? CupertinoIcons.chevron_down
                            : CupertinoIcons.chevron_right,
                        size: 11.5,
                        color: t.text3,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _tokenCtrl.text.trim().isNotEmpty
                            ? '高级选项（已填令牌）'
                            : (_addrCtrl.text.trim().isNotEmpty && !_addrCtrl.text.contains('token=')
                                ? '填写 Token / 高级选项'
                                : '高级选项'),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: (_addrCtrl.text.trim().isNotEmpty &&
                                  !_addrCtrl.text.contains('token=') &&
                                  _tokenCtrl.text.trim().isEmpty)
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: (_addrCtrl.text.trim().isNotEmpty &&
                                  !_addrCtrl.text.contains('token=') &&
                                  _tokenCtrl.text.trim().isEmpty)
                              ? t.primary
                              : t.text3,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),

          // Collapsible Manual / Advanced Options (Token, Name, Self-signed TLS, Manual LAN scan)
          GrassBagSmoothDisclosure(
            expanded: _showAdvanced,
            fade: false,
            child: !_showAdvanced
                ? const SizedBox.shrink()
                : Padding(
              padding: const EdgeInsets.only(top: 6, bottom: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  GrassBagTextField(
                    controller: _tokenCtrl,
                    focusNode: _tokenFocus,
                    placeholder: '访问令牌 Token（选填）',
                    insideGlass: true,
                    monospace: true,
                    obscureText: _obscureToken,
                    textInputAction: TextInputAction.done,
                    fontSize: 13,
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                    onChanged: (_) {
                      _tokenManuallyEdited = true;
                      _emitDraftChanged();
                      if (_diagnosis != null) {
                        setState(() {
                          _stage = PairingStage.idle;
                          _setDiagnosisState(null);
                        });
                      }
                    },
                    onSubmitted: (_) => _connectNow(),
                    suffix: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _obscureToken = !_obscureToken),
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: Center(
                          child: Icon(
                            _obscureToken ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                            size: 15,
                            color: t.text3,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  GrassBagTextField(
                    controller: _nameCtrl,
                    placeholder: '备注名（选填，如：办公室 Mac）',
                    insideGlass: true,
                    textInputAction: TextInputAction.done,
                    onChanged: (_) => _emitDraftChanged(),
                    onSubmitted: (_) => _connectNow(),
                    fontSize: 13,
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                  ),
                  const SizedBox(height: 8),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () {
                      setState(() {
                        _allowBadCerts = !_allowBadCerts;
                        _setDiagnosisState(null);
                      });
                      _emitDraftChanged();
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '信任自签名 HTTPS 证书',
                              style: TextStyle(fontSize: 12, color: t.text2),
                            ),
                          ),
                          const SizedBox(width: 10),
                          GrassBagGlassSwitch(
                            value: _allowBadCerts,
                            tier: slice.glassTier,
                            onChanged: (v) {
                              setState(() {
                                _allowBadCerts = v;
                                _setDiagnosisState(null);
                              });
                              _emitDraftChanged();
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_supportsLanDiscovery &&
                      slice.discoveredLanHosts.isEmpty &&
                      !slice.scanningLan) ...[
                    const SizedBox(height: 6),
                    GrassBagSecondaryGlassButton(
                      label: '扫描同局域网附近电脑',
                      icon: CupertinoIcons.antenna_radiowaves_left_right,
                      height: 36,
                      tier: slice.glassTier,
                      insideGlass: true,
                      onTap: () {
                        setState(() => _explicitEmptyScan = true);
                        ctrl.scanLanForHosts(silent: true);
                      },
                    ),
                  ],
                ],
              ),
            ),
          ),

          // Preparation Guide: first choose "我用 DSH Desktop" or "我已运行 dsh web"
          GrassBagSmoothDisclosure(
            expanded: _showGuide,
            fade: false,
            child: !_showGuide
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: _buildPreparationGuide(t, slice.glassTier, slice.kernelDesc),
                  ),
          ),
        ],
      ],
    );

    if (widget.embeddedInSheet) return body;
    return GrassBagCard(
      borderRadius: 24,
      padding: const EdgeInsets.all(15),
      child: body,
    );
  }

  Widget _buildDualLoginFlow(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    RemoteHostDiagnosis? diag,
  ) {
    final kernel = _selectedKernel;
    final discovery = _discovery;
    final oidcProviders = discovery?.browserProviders ?? const <KernelAuthProviderOption>[];
    final showPasswordSection = kernel.capabilities.passwordAuth &&
        (discovery == null || !discovery.reachable || discovery.supportsPasswordLogin);
    final showBrowserSection = kernel.capabilities.browserPkceAuth &&
        (discovery == null ||
            !discovery.reachable ||
            discovery.supportsNativePkce ||
            oidcProviders.isNotEmpty);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Server URL Input + One-Tap Discovery Probe
        GrassBagTextField(
          key: const ValueKey('dual-login-addr-input'),
          controller: _addrCtrl,
          focusNode: _addrFocus,
          placeholder: kernel.formatHostAddressPlaceholder(),
          insideGlass: true,
          monospace: true,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.next,
          fontSize: 13,
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
          suffix: Padding(
            padding: const EdgeInsets.only(right: 5),
            child: GrassBagSpringTap(
              key: const ValueKey('dual-login-probe-btn'),
              enablePointerGlow: false,
              haptic: true,
              onTap: () {
                if (!_discovering) {
                  unawaited(_probeDualKernelServer(silent: false));
                }
              },
              child: GrassBagFresnelGlassSurface(
                borderRadius: 10,
                innerWell: true,
                interactive: !_discovering,
                tintColor: t.primarySoft,
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_discovering)
                      GrassBagActivityIndicator(radius: 6.5, color: t.primary)
                    else
                      Icon(CupertinoIcons.antenna_radiowaves_left_right, size: 12.5, color: t.primary),
                    const SizedBox(width: 4),
                    Text(
                      _discovering ? '探测中' : '探测',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          onChanged: (v) {
            _allowInsecurePublicHttp = false;
            _emitDraftChanged();
            if (_diagnosis != null) {
              setState(() {
                _stage = PairingStage.idle;
                _setDiagnosisState(null);
              });
            }
            _scheduleDualDiscovery(v);
          },
          onSubmitted: (_) => _probeDualKernelServer(silent: false),
        ),

        // 2. Refined Liquid Glass Discovery & Reverse-Proxy Diagnostics Banner
        if (discovery != null) ...[
          const SizedBox(height: 10),
          _buildDiscoveryBanner(t, tier, discovery),
        ],

        // 3. Failure Banner (429 / Wrong Password / Public HTTP / Self-Signed TLS)
        if (diag != null && _stage == PairingStage.failed) ...[
          const SizedBox(height: 10),
          GrassBagStatusBanner(
            key: const ValueKey('dual-login-failure-banner'),
            tone: diag.kind == RemoteDiagnosisKind.insecurePublicHttp ||
                    diag.kind == RemoteDiagnosisKind.selfSignedTls
                ? GrassBagBannerTone.warn
                : GrassBagBannerTone.error,
            icon: diag.kind == RemoteDiagnosisKind.insecurePublicHttp
                ? CupertinoIcons.exclamationmark_shield_fill
                : CupertinoIcons.exclamationmark_triangle_fill,
            title: diag.title,
            message: diag.message,
            padding: const EdgeInsets.all(12),
            borderRadius: 16,
            action: diag.kind == RemoteDiagnosisKind.selfSignedTls
                ? GrassBagSecondaryGlassButton(
                    label: '信任自签名证书并重测',
                    icon: CupertinoIcons.checkmark_shield_fill,
                    height: 34,
                    tier: tier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: () {
                      setState(() {
                        _allowBadCerts = true;
                        _setDiagnosisState(null);
                        _stage = PairingStage.idle;
                      });
                      unawaited(_probeDualKernelServer(silent: false));
                    },
                  )
                : (diag.kind == RemoteDiagnosisKind.insecurePublicHttp
                    ? GrassBagSecondaryGlassButton(
                        label: '我已了解明文风险，允许继续',
                        icon: CupertinoIcons.exclamationmark_shield,
                        height: 34,
                        tier: tier,
                        insideGlass: true,
                        onTap: () {
                          setState(() {
                            _allowInsecurePublicHttp = true;
                            _setDiagnosisState(null);
                            _stage = PairingStage.idle;
                          });
                        },
                      )
                    : null),
          ),
        ],

        // 4. Dual-Mode Login Area: Native Username/Password + Browser PKCE OAuth/OIDC
        if (showPasswordSection) ...[
          const SizedBox(height: 12),
          GrassBagSheetSection(
            key: const ValueKey('dual-login-password-section'),
            borderRadius: 18,
            padding: const EdgeInsets.all(12),
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(
                        CupertinoIcons.person_crop_circle,
                        size: 14,
                        color: t.primary,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '账号密码登录',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        '加密存入保险库',
                        style: TextStyle(fontSize: 11, color: t.text3),
                      ),
                    ],
                  ),
                  const SizedBox(height: 9),
                  AutofillGroup(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        GrassBagTextField(
                          key: const ValueKey('dual-login-username-input'),
                          controller: _usernameCtrl,
                          placeholder: '用户名',
                          insideGlass: true,
                          autofillHints: const [AutofillHints.username],
                          textInputAction: TextInputAction.next,
                          fontSize: 13.5,
                          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10.5),
                        ),
                        const SizedBox(height: 8),
                        GrassBagTextField(
                          key: const ValueKey('dual-login-password-input'),
                          controller: _passwordCtrl,
                          placeholder: '密码',
                          insideGlass: true,
                          obscureText: _obscurePassword,
                          autofillHints: const [AutofillHints.password],
                          textInputAction: TextInputAction.done,
                          fontSize: 13.5,
                          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10.5),
                          suffix: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() => _obscurePassword = !_obscurePassword),
                            child: SizedBox(
                              width: 34,
                              height: 34,
                              child: Center(
                                child: Icon(
                                  _obscurePassword
                                      ? CupertinoIcons.eye
                                      : CupertinoIcons.eye_slash,
                                  size: 15.5,
                                  color: t.text3,
                                ),
                              ),
                            ),
                          ),
                          onSubmitted: (_) => _submitDualPasswordLogin(),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  GrassBagPrimaryGlassButton(
                    key: const ValueKey('dual-login-password-submit-btn'),
                    label: '账号密码登录并连接',
                    icon: CupertinoIcons.person_crop_circle_badge_checkmark,
                    height: 42,
                    tier: tier,
                    insideGlass: true,
                    onTap: _submitDualPasswordLogin,
                  ),
                ],
              ),
            ],
          ),
        ],

        if (showBrowserSection) ...[
          const SizedBox(height: 10),
          GrassBagSheetSection(
            key: const ValueKey('dual-login-browser-section'),
            borderRadius: 18,
            padding: const EdgeInsets.all(12),
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(CupertinoIcons.globe, size: 14, color: t.primary),
                      const SizedBox(width: 5),
                      Text(
                        '浏览器登录（OAuth / OIDC / SSO）',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                    ],
                  ),
                  if (oidcProviders.length > 1) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final prov in oidcProviders)
                          () {
                            final isSelected = _selectedOidcProviderId == prov.id;
                            final selectedAccent = t.isDark ? t.primaryHi : t.primary;
                            return GrassBagSpringTap(
                              key: ValueKey('dual-login-provider-${prov.id}'),
                              haptic: true,
                              enablePointerGlow: false,
                              onTap: () => setState(() => _selectedOidcProviderId = prov.id),
                              child: GrassBagFresnelGlassSurface(
                                isPill: true,
                                innerWell: true,
                                paintTopSheen: false,
                                tintColor: isSelected
                                    ? selectedAccent.withValues(alpha: t.isDark ? 0.24 : 0.14)
                                    : (t.isDark
                                        ? Colors.white.withValues(alpha: 0.09)
                                        : Colors.black.withValues(alpha: 0.055)),
                                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
                                child: Text(
                                  prov.displayName,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                                    color: isSelected ? selectedAccent : t.text2,
                                  ),
                                ),
                              ),
                            );
                          }(),
                      ],
                    ),
                  ],
                  const SizedBox(height: 9),
                  GrassBagSecondaryGlassButton(
                    key: const ValueKey('dual-login-browser-btn'),
                    label: oidcProviders.length == 1
                        ? '使用 ${oidcProviders.first.displayName} 浏览器登录'
                        : '打开系统浏览器登录',
                    icon: CupertinoIcons.arrow_up_right_square,
                    height: 40,
                    tier: tier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: () => _submitDualBrowserLogin(),
                  ),
                  if (_supportsInAppWebLogin) ...[
                    const SizedBox(height: 8),
                    GrassBagSecondaryGlassButton(
                      key: const ValueKey('dual-login-inapp-pkce-btn'),
                      label: '应用内浏览器登录（免系统回跳）',
                      icon: CupertinoIcons.device_phone_portrait,
                      height: 36,
                      tier: tier,
                      insideGlass: true,
                      onTap: () => _submitDualBrowserLogin(inAppWebView: true),
                    ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerRight,
                      child: GestureDetector(
                        key: const ValueKey('dual-login-proxy-webview-btn'),
                        behavior: HitTestBehavior.opaque,
                        onTap: _openInAppWebLogin,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 2),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '处于 Cloudflare Access / 反代门禁？使用反代网页登录',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: t.text3,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                              const SizedBox(width: 2),
                              Icon(CupertinoIcons.chevron_right, size: 11.5, color: t.text3),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ],

        // 5. Collapsible Advanced Options (Session Token / Portal Cloud / Name / Self-Signed TLS)
        const SizedBox(height: 8),
        GestureDetector(
          key: const ValueKey('dual-login-advanced-toggle'),
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _showDualAdvanced = !_showDualAdvanced),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
            child: Row(
              children: [
                Icon(
                  _showDualAdvanced ? CupertinoIcons.chevron_down : CupertinoIcons.chevron_right,
                  size: 11.5,
                  color: t.text3,
                ),
                const SizedBox(width: 5),
                Text(
                  '高级选项（Session Token / 云端实例 / 自签名证书）',
                  style: TextStyle(fontSize: 12, color: t.text3, fontWeight: FontWeight.w500),
                ),
              ],
            ),
          ),
        ),
        GrassBagSmoothDisclosure(
          expanded: _showDualAdvanced,
          fade: false,
          child: !_showDualAdvanced
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      GrassBagTextField(
                        key: const ValueKey('dual-login-session-token-input'),
                        controller: _tokenCtrl,
                        focusNode: _tokenFocus,
                        placeholder: 'Deployment Session Token（选填）',
                        insideGlass: true,
                        monospace: true,
                        obscureText: _obscureToken,
                        fontSize: 13,
                        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                        suffix: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setState(() => _obscureToken = !_obscureToken),
                          child: SizedBox(
                            width: 34,
                            height: 34,
                            child: Center(
                              child: Icon(
                                _obscureToken ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
                                size: 15,
                                color: t.text3,
                              ),
                            ),
                          ),
                        ),
                        onSubmitted: (_) => _submitDualSessionToken(),
                      ),
                      const SizedBox(height: 8),
                      GrassBagSecondaryGlassButton(
                        key: const ValueKey('dual-login-session-token-btn'),
                        label: '使用 Session Token 连接',
                        icon: CupertinoIcons.lock_shield_fill,
                        height: 38,
                        tier: tier,
                        insideGlass: true,
                        onTap: _submitDualSessionToken,
                      ),
                      if (kernel.capabilities.portalCloudAuth) ...[
                        const SizedBox(height: 10),
                        GrassBagTextField(
                          key: const ValueKey('dual-login-portal-url-input'),
                          controller: _portalUrlCtrl,
                          placeholder: '云端门户地址',
                          insideGlass: true,
                          monospace: true,
                          fontSize: 12.5,
                          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9.5),
                        ),
                        const SizedBox(height: 7),
                        Row(
                          children: [
                            Expanded(
                              child: GrassBagSecondaryGlassButton(
                                key: const ValueKey('dual-login-cloud-portal-btn'),
                                label: _discoveringCloud ? '正在发现云端实例…' : '一键发现云端实例',
                                icon: CupertinoIcons.cloud_download,
                                height: 38,
                                tier: tier,
                                insideGlass: true,
                                accentForeground: true,
                                enabled: !_discoveringCloud,
                                onTap: _discoveringCloud
                                    ? null
                                    : () => _discoverCloudInstances(),
                              ),
                            ),
                            if (_discoveringCloud) ...[
                              const SizedBox(width: 8),
                              GrassBagSecondaryGlassButton(
                                key: const ValueKey('dual-login-cloud-portal-cancel-btn'),
                                label: '取消',
                                icon: CupertinoIcons.xmark,
                                height: 38,
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                                tier: tier,
                                insideGlass: true,
                                onTap: () {
                                  _completeCloudDiscoveryCancel();
                                  unawaited(
                                    GrassBagNativeBridge.instance.dismissAuthWebBrowser(),
                                  );
                                },
                              ),
                            ] else if (_supportsInAppWebLogin) ...[
                              const SizedBox(width: 8),
                              GrassBagSecondaryGlassButton(
                                key: const ValueKey('dual-login-cloud-inapp-btn'),
                                label: '应用内登录',
                                icon: CupertinoIcons.device_phone_portrait,
                                height: 38,
                                padding: const EdgeInsets.symmetric(horizontal: 11),
                                tier: tier,
                                insideGlass: true,
                                onTap: () => _discoverCloudInstances(inAppWebView: true),
                              ),
                            ],
                          ],
                        ),
                        if (_cloudDiscovery != null && _cloudDiscovery!.instances.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          GrassBagSheetSection(
                            borderRadius: 14,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            children: [
                              for (final inst in _cloudDiscovery!.instances)
                                GrassBagListTile(
                                  leading: GrassBagSquircleIcon(
                                    icon: CupertinoIcons.cloud_fill,
                                    color: t.primary,
                                    size: 30,
                                    iconSize: 14,
                                  ),
                                  title: Text(
                                    inst.name,
                                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
                                  ),
                                  subtitle: Text(
                                    '${inst.url}${inst.status.isNotEmpty && inst.status != 'unknown' ? ' · ${inst.status}' : ''}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontFamily: 'monospace', fontSize: 11, color: t.text3),
                                  ),
                                  trailing: GrassBagSecondaryGlassButton(
                                    label: '连接',
                                    height: 28,
                                    padding: const EdgeInsets.symmetric(horizontal: 10),
                                    tier: tier,
                                    insideGlass: true,
                                    accentForeground: true,
                                    onTap: () => _connectCloudInstance(inst),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ],
                      const SizedBox(height: 8),
                      GrassBagTextField(
                        controller: _nameCtrl,
                        placeholder: '备注名（选填，如：云端工作站）',
                        insideGlass: true,
                        fontSize: 13,
                        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                        onChanged: (_) => _emitDraftChanged(),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '信任自签名 HTTPS 证书',
                              style: TextStyle(fontSize: 12, color: t.text2),
                            ),
                          ),
                          const SizedBox(width: 10),
                          GrassBagGlassSwitch(
                            key: const ValueKey('dual-login-self-signed-switch'),
                            value: _allowBadCerts,
                            tier: tier,
                            onChanged: (v) {
                              setState(() {
                                _allowBadCerts = v;
                                _setDiagnosisState(null);
                              });
                              _emitDraftChanged();
                              if (_addrCtrl.text.trim().isNotEmpty) {
                                unawaited(_probeDualKernelServer(silent: true));
                              }
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  Widget _buildDiscoveryBanner(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelRemoteDiscovery discovery,
  ) {
    final hasError = discovery.diagnostics
        .any((d) => d.severity == KernelDiagnosticSeverity.error);
    final hasWarn = discovery.diagnostics
        .any((d) => d.severity == KernelDiagnosticSeverity.warning);
    final tint = !discovery.reachable || hasError
        ? t.errSoft
        : (hasWarn ? t.warnSoft : t.okSoft);
    final accent = !discovery.reachable || hasError
        ? t.err
        : (hasWarn ? t.warn : t.ok);
    final methodBadges = <String>[
      if (discovery.supportsPasswordLogin) '账号密码',
      if (discovery.supportsNativePkce) '浏览器 OAuth',
      if (discovery.isSessionTokenOnly) 'Session Token',
    ];
    final cleanVersion = discovery.version.trim();
    final summaryText = discovery.reachable
        ? '已探测到 ${_selectedKernel.descriptor.effectiveShortName}'
            '${(discovery.hostName ?? '').trim().isNotEmpty ? '（${discovery.hostName!.trim()}）' : ''}'
        : '暂时无法连通远程服务器';
    return GrassBagFresnelGlassSurface(
      key: const ValueKey('dual-login-discovery-banner'),
      borderRadius: 16,
      innerWell: true,
      tintColor: tint,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                discovery.reachable
                    ? (hasWarn
                        ? CupertinoIcons.exclamationmark_circle_fill
                        : CupertinoIcons.checkmark_seal_fill)
                    : CupertinoIcons.wifi_exclamationmark,
                size: 14.5,
                color: accent,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  summaryText,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w600,
                    color: accent,
                  ),
                ),
              ),
              if (discovery.latencyMs != null)
                Text(
                  '${discovery.latencyMs}ms',
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'monospace',
                    color: accent.withValues(alpha: 0.85),
                  ),
                ),
            ],
          ),
          if (discovery.reachable && (cleanVersion.isNotEmpty || methodBadges.isNotEmpty)) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 5,
              runSpacing: 4,
              children: [
                if (cleanVersion.isNotEmpty)
                  GrassBagKernelBadge(
                    label: cleanVersion.startsWith('v') ? cleanVersion : 'v$cleanVersion',
                    compact: true,
                  ),
                for (final badge in methodBadges)
                  GrassBagKernelBadge(label: badge, compact: true),
              ],
            ),
          ],
          for (final item in discovery.diagnostics) ...[
            const SizedBox(height: 6),
            Text(
              '• ${item.title}：${item.message}',
              style: TextStyle(
                fontSize: 11.5,
                height: 1.4,
                color: item.severity == KernelDiagnosticSeverity.error
                    ? t.err
                    : (item.severity == KernelDiagnosticSeverity.warning
                        ? t.warn
                        : t.text2),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPreparationGuide(
    GrassBagTokens t,
    GrassBagGlassTier tier,
    KernelRuntimeDescriptor kernelDesc,
  ) {
    final cliCmd = _currentCliCommand(kernelDesc);
    return GrassBagSheetSection(
      borderRadius: 16,
      padding: const EdgeInsets.all(12),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '你电脑上现在打开的是哪一种？',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: t.text,
              ),
            ),
            const SizedBox(height: 8),
            GrassBagSegmentedControl(
              labels: [
                '我用 ${kernelDesc.desktopCoreLabel}',
                '我已运行 ${kernelDesc.cliWebCommand}',
              ],
              selectedIndex: _guideTab,
              tier: tier,
              height: 34,
              onSelected: (idx) => setState(() => _guideTab = idx),
            ),
            const SizedBox(height: 11),
            GrassBagDirectionalTabSwitcher(
              direction: _guideTab == 0 ? -1 : 1,
              duration: const Duration(milliseconds: 170),
              child: KeyedSubtree(
                key: ValueKey('pair-guide-body-$_guideTab'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_guideTab == 0) ...[
                      _CompactStepRow(
                        step: '1',
                        text: '已安装助手：在 ${kernelDesc.desktopCoreLabel} 左侧点开「手机连接」并扫码。',
                      ),
                      const SizedBox(height: 8),
                      const _CompactStepRow(
                        step: '2',
                        text: '未安装助手：在电脑浏览器打开指南链接，按步骤安装插件。',
                      ),
                      const SizedBox(height: 10),
                      GrassBagSecondaryGlassButton(
                        key: const ValueKey('pair-copy-desktop-guide-btn'),
                        label: '复制电脑端指南链接',
                        icon: CupertinoIcons.compass,
                        height: 40,
                        tier: tier,
                        insideGlass: true,
                        accentForeground: true,
                        onTap: () => _copyText(
                          RemoteHostConnectCard.desktopShortGuideUrl,
                          '已复制指南链接，在电脑浏览器打开即可安装',
                        ),
                      ),
                      const SizedBox(height: 4),
                      GrassBagSpringTap(
                        enablePointerGlow: false,
                        haptic: true,
                        onTap: () => setState(() => _showDesktopAdvancedCopy = !_showDesktopAdvancedCopy),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AnimatedRotation(
                                turns: _showDesktopAdvancedCopy ? 0.25 : 0.0,
                                duration: GrassBagMotion.duration(
                                  context,
                                  GrassBagMotion.disclosureDuration,
                                ),
                                curve: Curves.easeOutCubic,
                                child: Icon(
                                  CupertinoIcons.chevron_right,
                                  size: 11,
                                  color: t.text3,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '或者直接复制插件包地址 / AI 安装指令',
                                style: TextStyle(fontSize: 11.5, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                      ),
                      GrassBagSmoothDisclosure(
                        expanded: _showDesktopAdvancedCopy,
                        child: _showDesktopAdvancedCopy
                            ? Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: GrassBagSecondaryGlassButton(
                                        label: '复制插件包地址',
                                        icon: CupertinoIcons.link,
                                        height: 38,
                                        padding: const EdgeInsets.symmetric(horizontal: 8),
                                        tier: tier,
                                        insideGlass: true,
                                        onTap: () => _copyText(
                                          kOfficialGbridgeAcceleratedUrl,
                                          '已复制插件包 .tgz 地址',
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: GrassBagSecondaryGlassButton(
                                        label: '复制 AI 指令',
                                        icon: CupertinoIcons.sparkles,
                                        height: 38,
                                        padding: const EdgeInsets.symmetric(horizontal: 8),
                                        tier: tier,
                                        insideGlass: true,
                                        onTap: () => _copyText(
                                          RemoteHostConnectCard.desktopGuiPrompt,
                                          '已复制 AI 安装指令',
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ] else ...[
                      const _CompactStepRow(
                        step: '1',
                        text: '复制电脑终端输出的 `http://<局域网IP>:<端口>/?token=...` 链接。',
                      ),
                      const SizedBox(height: 7),
                      const _CompactStepRow(
                        step: '2',
                        text: '发到手机后点上方「粘贴连接链接」即可接入（30 天免重登）。',
                      ),
                      const SizedBox(height: 4),
                      GrassBagSpringTap(
                        enablePointerGlow: false,
                        haptic: true,
                        onTap: () => setState(() => _showCliCommands = !_showCliCommands),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AnimatedRotation(
                                turns: _showCliCommands ? 0.25 : 0.0,
                                duration: GrassBagMotion.duration(
                                  context,
                                  GrassBagMotion.disclosureDuration,
                                ),
                                curve: Curves.easeOutCubic,
                                child: Icon(
                                  CupertinoIcons.chevron_right,
                                  size: 11,
                                  color: t.primary,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                _showCliCommands ? '收起局域网启动命令' : '链接是 127.0.0.1？查看局域网启动命令',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: t.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      GrassBagSmoothDisclosure(
                        expanded: _showCliCommands,
                        child: _showCliCommands
                            ? Padding(
                                padding: const EdgeInsets.only(top: 6),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    GrassBagSegmentedControl(
                                      labels: const ['macOS', 'Windows', 'Linux'],
                                      selectedIndex: _cliOsTab,
                                      tier: tier,
                                      height: 34,
                                      onSelected: (idx) => setState(() => _cliOsTab = idx),
                                    ),
                                    const SizedBox(height: 8),
                                    _CommandCopyRow(
                                      label: cliCmd.$1,
                                      command: cliCmd.$2,
                                      onCopy: (cmd) => _copyText(cmd, '已复制启动命令到剪贴板'),
                                    ),
                                  ],
                                ),
                              )
                            : const SizedBox.shrink(),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Renders ONE clear primary recovery CTA tailored to the exact failure cause,
  /// plus optional collapsible technical details so raw errors never confuse users.
  Widget _buildSingleCtaFailureActions(RemoteHostDiagnosis diag, GrassBagGlassTier tier) {
    final t = GrassBagTokens.of(context);
    final rawTech = diag.technicalDetail?.trim();
    final hasTechDetail =
        rawTech != null && rawTech.isNotEmpty && rawTech != diag.message.trim();

    late final Widget primaryCta;
    Widget? secondaryRow;

    switch (diag.kind) {
      case RemoteDiagnosisKind.selfDevice:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: '换成电脑上的连接链接',
          icon: CupertinoIcons.arrow_2_squarepath,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: _focusReplaceLink,
        );
        secondaryRow = Row(
          children: [
            if (_supportsQrScan) ...[
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '扫电脑二维码',
                  icon: CupertinoIcons.qrcode_viewfinder,
                  height: 36,
                  tier: tier,
                  insideGlass: true,
                  onTap: _scanQrCode,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '查看电脑准备说明',
                icon: CupertinoIcons.question_circle,
                height: 36,
                tier: tier,
                insideGlass: true,
                onTap: () => setState(() => _showGuide = true),
              ),
            ),
          ],
        );
      case RemoteDiagnosisKind.pairingCodeExpired:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: _supportsQrScan ? '扫描新二维码' : '粘贴新连接链接',
          icon: _supportsQrScan
              ? CupertinoIcons.qrcode_viewfinder
              : CupertinoIcons.doc_on_clipboard,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: _supportsQrScan ? _scanQrCode : _pasteFromClipboard,
        );
        if (_supportsQrScan) {
          secondaryRow = GrassBagSecondaryGlassButton(
            label: '改为粘贴最新链接',
            icon: CupertinoIcons.doc_on_clipboard,
            height: 36,
            tier: tier,
            insideGlass: true,
            onTap: _pasteFromClipboard,
          );
        }
      case RemoteDiagnosisKind.realtimeFailed:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: '重新连接',
          icon: CupertinoIcons.refresh,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: _connectNow,
        );
        secondaryRow = Row(
          children: [
            if (_supportsQrScan) ...[
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '重新扫码',
                  icon: CupertinoIcons.qrcode_viewfinder,
                  height: 36,
                  tier: tier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: _scanQrCode,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '修改连接链接',
                icon: CupertinoIcons.pencil,
                height: 36,
                tier: tier,
                insideGlass: true,
                onTap: _focusReplaceLink,
              ),
            ),
          ],
        );
      case RemoteDiagnosisKind.htmlLoginPage:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: _supportsInAppWebLogin ? '完成网页登录' : '粘贴连接链接',
          icon: _supportsInAppWebLogin
              ? CupertinoIcons.globe
              : CupertinoIcons.doc_on_clipboard,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: _supportsInAppWebLogin ? _openInAppWebLogin : _pasteFromClipboard,
        );
      case RemoteDiagnosisKind.needsAuth:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: _tokenCtrl.text.trim().isNotEmpty
              ? '重新连接'
              : (_supportsQrScan ? '扫描新二维码' : '粘贴含授权的连接链接'),
          icon: _tokenCtrl.text.trim().isNotEmpty
              ? CupertinoIcons.refresh
              : (_supportsQrScan
                  ? CupertinoIcons.qrcode_viewfinder
                  : CupertinoIcons.doc_on_clipboard),
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: _tokenCtrl.text.trim().isNotEmpty
              ? _connectNow
              : (_supportsQrScan ? _scanQrCode : _pasteFromClipboard),
        );
        secondaryRow = Row(
          children: [
            if (_supportsInAppWebLogin) ...[
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '网页登录',
                  icon: CupertinoIcons.globe,
                  height: 36,
                  tier: tier,
                  insideGlass: true,
                  onTap: _openInAppWebLogin,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '手动填写令牌',
                icon: CupertinoIcons.lock,
                height: 36,
                tier: tier,
                insideGlass: true,
                onTap: () {
                  setState(() => _showAdvanced = true);
                  _tokenFocus.requestFocus();
                },
              ),
            ),
          ],
        );
      case RemoteDiagnosisKind.selfSignedTls:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: '信任自签名证书并连接',
          icon: CupertinoIcons.checkmark_shield_fill,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: () {
            setState(() => _allowBadCerts = true);
            _connectNow();
          },
        );
      case RemoteDiagnosisKind.insecurePublicHttp:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: '改用 HTTPS 连接',
          icon: CupertinoIcons.lock_shield_fill,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: () {
            final cur = _addrCtrl.text.trim();
            if (cur.toLowerCase().startsWith('http://')) {
              _addrCtrl.text = 'https://${cur.substring(7)}';
            }
            setState(() => _allowInsecurePublicHttp = false);
            _connectNow();
          },
        );
        secondaryRow = GrassBagSecondaryGlassButton(
          label: '仍以明文继续',
          icon: CupertinoIcons.exclamationmark_triangle,
          height: 36,
          tier: tier,
          insideGlass: true,
          onTap: () {
            setState(() => _allowInsecurePublicHttp = true);
            _connectNow();
          },
        );
      case RemoteDiagnosisKind.invalidAddress:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: _supportsQrScan ? '扫电脑二维码' : '粘贴连接链接',
          icon: _supportsQrScan
              ? CupertinoIcons.qrcode_viewfinder
              : CupertinoIcons.doc_on_clipboard,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: _supportsQrScan ? _scanQrCode : _pasteFromClipboard,
        );
        if (_supportsQrScan) {
          secondaryRow = GrassBagSecondaryGlassButton(
            label: '粘贴新链接',
            icon: CupertinoIcons.doc_on_clipboard,
            height: 36,
            tier: tier,
            insideGlass: true,
            accentForeground: true,
            onTap: _pasteFromClipboard,
          );
        }
      case RemoteDiagnosisKind.untrustedHost:
      case RemoteDiagnosisKind.unreachable:
      case RemoteDiagnosisKind.readyGbridge:
      case RemoteDiagnosisKind.readyDirect:
        primaryCta = GrassBagPrimaryGlassButton(
          key: const ValueKey('pair-failure-primary-cta'),
          label: diag.isLoopbackTarget ? '换成电脑上的连接链接' : '重新连接',
          icon: diag.isLoopbackTarget
              ? CupertinoIcons.arrow_2_squarepath
              : CupertinoIcons.refresh,
          height: 40,
          tier: tier,
          insideGlass: true,
          onTap: diag.isLoopbackTarget ? _focusReplaceLink : _connectNow,
        );
        secondaryRow = LayoutBuilder(
          builder: (context, constraints) {
            final guideBtn = GrassBagSecondaryGlassButton(
              label: _showGuide ? '已展开说明' : '查看连接引导',
              icon: CupertinoIcons.question_circle,
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              tier: tier,
              insideGlass: true,
              onTap: () => setState(() => _showGuide = true),
            );
            final editBtn = GrassBagSecondaryGlassButton(
              label: '修改地址',
              icon: CupertinoIcons.pencil,
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              tier: tier,
              insideGlass: true,
              onTap: _focusReplaceLink,
            );
            if (_supportsQrScan && constraints.maxWidth < 340) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: GrassBagSecondaryGlassButton(
                          label: '重新扫码',
                          icon: CupertinoIcons.qrcode_viewfinder,
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tier: tier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: _scanQrCode,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(child: editBtn),
                    ],
                  ),
                  const SizedBox(height: 8),
                  guideBtn,
                ],
              );
            }
            return Row(
              children: [
                if (_supportsQrScan) ...[
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '重新扫码',
                      icon: CupertinoIcons.qrcode_viewfinder,
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      tier: tier,
                      insideGlass: true,
                      accentForeground: true,
                      onTap: _scanQrCode,
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(child: editBtn),
                const SizedBox(width: 8),
                Expanded(child: guideBtn),
              ],
            );
          },
        );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (diag.suggestedCommand != null && diag.suggestedCommand!.isNotEmpty) ...[
          _CommandCopyRow(
            label: '在电脑端启动命令',
            command: diag.suggestedCommand!,
            onCopy: (cmd) => _copyText(cmd, '已复制启动命令'),
          ),
          const SizedBox(height: 8),
        ],
        primaryCta,
        if (secondaryRow != null) ...[
          const SizedBox(height: 8),
          secondaryRow,
        ],
        if (hasTechDetail) ...[
          const SizedBox(height: 8),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _showTechnicalDetail = !_showTechnicalDetail),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _showTechnicalDetail
                        ? CupertinoIcons.chevron_down
                        : CupertinoIcons.chevron_right,
                    size: 11.5,
                    color: t.text3,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    _showTechnicalDetail ? '收起技术详情' : '查看技术详情',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500, color: t.text3),
                  ),
                ],
              ),
            ),
          ),
          if (_showTechnicalDetail) ...[
            const SizedBox(height: 6),
            GrassBagFresnelGlassSurface(
              borderRadius: 10,
              innerWell: true,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Text(
                rawTech,
                style: TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 11,
                  height: 1.35,
                  color: t.text2,
                ),
              ),
            ),
          ],
        ],
      ],
    );
  }
}

class _DeepLinkConfirmCard extends StatelessWidget {
  const _DeepLinkConfirmCard({
    required this.computerName,
    required this.address,
    required this.tier,
    required this.onConfirm,
    required this.onCancel,
  });

  final String computerName;
  final String address;
  final GrassBagGlassTier tier;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagFresnelGlassSurface(
      key: const ValueKey('pair-deeplink-confirm-card'),
      borderRadius: 18,
      innerWell: true,
      tintColor: t.primarySoft,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.desktopcomputer,
                color: t.primary,
                size: 38,
                iconSize: 18,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '确认连接到「$computerName」',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      address,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        color: t.text2,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          GrassBagPrimaryGlassButton(
            key: const ValueKey('pair-deeplink-confirm-btn'),
            label: '连接「$computerName」',
            icon: CupertinoIcons.link,
            height: 42,
            tier: tier,
            insideGlass: true,
            onTap: onConfirm,
          ),
          const SizedBox(height: 7),
          GrassBagSecondaryGlassButton(
            label: '先不连接，改用其他方式',
            height: 36,
            tier: tier,
            insideGlass: true,
            onTap: onCancel,
          ),
        ],
      ),
    );
  }
}

class _PairingProgressCard extends StatelessWidget {
  const _PairingProgressCard({
    required this.computerName,
    required this.address,
    required this.stage,
    this.subStatus,
    this.onSwitchToInAppBrowser,
    this.onSwitchToProxyWebLogin,
    required this.tier,
    required this.onCancel,
  });

  final String computerName;
  final String address;
  final PairingStage stage;
  final String? subStatus;
  final VoidCallback? onSwitchToInAppBrowser;
  final VoidCallback? onSwitchToProxyWebLogin;
  final GrassBagGlassTier tier;
  final VoidCallback onCancel;

  int get _activeIdx => switch (stage) {
        PairingStage.connecting => 0,
        PairingStage.authorizing => 1,
        PairingStage.openingSession => 2,
        _ => 0,
      };

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    const steps = ['正在连接', '正在授权', '正在打开会话'];
    final activeIdx = _activeIdx;

    // Flat-translucent inset well inside outer GrassBagCard: borderless in
    // liquid/frosted to avoid nested double strokes; crisp semantic boundary
    // in solid and high-contrast modes.
    final cardFill = t.isDark
        ? Colors.white.withValues(
            alpha: isSolid ? 0.088 : (isLiquid ? 0.042 : 0.064),
          )
        : const Color(0xFF122436).withValues(
            alpha: isSolid ? 0.062 : (isLiquid ? 0.032 : 0.046),
          );
    final cardSide = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(color: t.sep, width: 0.65)
            : BorderSide.none);

    final pillFill = t.primary.withValues(
      alpha: t.isDark
          ? (isSolid ? 0.24 : (isLiquid ? 0.14 : 0.19))
          : (isSolid ? 0.15 : (isLiquid ? 0.09 : 0.12)),
    );
    final pillSide = highContrast
        ? BorderSide(
            color: t.primary.withValues(alpha: t.isDark ? 0.78 : 0.68),
            width: 1.0,
          )
        : (isSolid
            ? BorderSide(
                color: t.primary.withValues(alpha: t.isDark ? 0.36 : 0.26),
                width: 0.65,
              )
            : BorderSide.none);
    final pillTextColor = t.isDark
        ? (highContrast
            ? Colors.white
            : Color.lerp(t.primary, Colors.white, 0.20)!)
        : t.primary;

    return Container(
      key: const ValueKey('pair-progress-card'),
      padding: const EdgeInsets.all(14),
      decoration: ShapeDecoration(
        color: cardFill,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(16),
          side: cardSide,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.desktopcomputer,
                color: t.primary,
                size: 36,
                iconSize: 17,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      computerName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      address,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.5,
                        color: t.text3,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                key: const ValueKey('pair-progress-step-pill'),
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
                decoration: ShapeDecoration(
                  color: pillFill,
                  shape: StadiumBorder(side: pillSide),
                ),
                child: Text(
                  '${activeIdx + 1} / ${steps.length}',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: pillTextColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          GrassBagThreeStageStepper(
            key: const ValueKey('pair-stepper-track'),
            steps: steps,
            activeIndex: activeIdx,
          ),
          if (subStatus != null && subStatus!.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              subStatus!,
              key: const ValueKey('pair-progress-substatus'),
              style: TextStyle(
                fontSize: 12,
                height: 1.4,
                color: t.text2,
              ),
            ),
          ],
          if (onSwitchToInAppBrowser != null) ...[
            const SizedBox(height: 10),
            GrassBagSecondaryGlassButton(
              key: const ValueKey('pair-switch-inapp-browser-btn'),
              label: '改用应用内浏览器登录',
              icon: CupertinoIcons.device_phone_portrait,
              height: 36,
              tier: ambientTier,
              insideGlass: true,
              accentForeground: true,
              onTap: onSwitchToInAppBrowser,
            ),
          ],
          if (onSwitchToProxyWebLogin != null) ...[
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
              key: const ValueKey('pair-switch-proxy-webview-btn'),
              label: '改用反代网页登录',
              icon: CupertinoIcons.shield_lefthalf_fill,
              height: 36,
              tier: ambientTier,
              insideGlass: true,
              onTap: onSwitchToProxyWebLogin,
            ),
          ],
          const SizedBox(height: 12),
          GrassBagSecondaryGlassButton(
            key: const ValueKey('pair-cancel-btn'),
            label: '取消',
            icon: CupertinoIcons.xmark,
            height: 38,
            tier: ambientTier,
            insideGlass: true,
            onTap: onCancel,
          ),
        ],
      ),
    );
  }
}

class _PairingReadyCard extends StatelessWidget {
  const _PairingReadyCard({
    required this.host,
    required this.sessionCount,
    required this.message,
    this.actionLabel = '打开会话',
    required this.tier,
    required this.onOpenSession,
  });

  final ManagedHost host;
  final int? sessionCount;
  final String message;
  final String actionLabel;
  final GrassBagGlassTier tier;
  final VoidCallback onOpenSession;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;

    final cardFill = t.ok.withValues(
      alpha: t.isDark
          ? (isSolid ? 0.13 : (isLiquid ? 0.072 : 0.098))
          : (isSolid ? 0.088 : (isLiquid ? 0.042 : 0.062)),
    );
    final cardSide = highContrast
        ? BorderSide(
            color: t.ok.withValues(alpha: t.isDark ? 0.78 : 0.68),
            width: 1.0,
          )
        : (isSolid
            ? BorderSide(
                color: t.ok.withValues(alpha: t.isDark ? 0.36 : 0.26),
                width: 0.65,
              )
            : BorderSide.none);

    return Container(
      key: const ValueKey('pair-ready-card'),
      padding: const EdgeInsets.all(14),
      decoration: ShapeDecoration(
        color: cardFill,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(16),
          side: cardSide,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.checkmark_alt,
                color: t.ok,
                size: 36,
                iconSize: 17,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '已连接到「${host.name}」',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.2,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      message,
                      style: TextStyle(fontSize: 12, height: 1.35, color: t.text2),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const GrassBagThreeStageStepper(
            key: ValueKey('pair-ready-stepper-track'),
            steps: ['正在连接', '正在授权', '正在打开会话'],
            activeIndex: 2,
            completedAll: true,
            compact: true,
          ),
          const SizedBox(height: 12),
          GrassBagPrimaryGlassButton(
            key: const ValueKey('pair-open-session-btn'),
            label: actionLabel,
            icon: CupertinoIcons.chat_bubble_2_fill,
            height: 44,
            tier: ambientTier,
            insideGlass: true,
            onTap: onOpenSession,
          ),
        ],
      ),
    );
  }
}

class _NearbyDevicesSection extends StatelessWidget {
  const _NearbyDevicesSection({
    required this.scanning,
    required this.hosts,
    required this.selectedAddr,
    required this.tier,
    required this.onRescan,
    required this.onSelectHost,
    required this.onScanOrPaste,
  });

  final bool scanning;
  final List<DiscoveredLanHost> hosts;
  final String? selectedAddr;
  final GrassBagGlassTier tier;
  final VoidCallback onRescan;
  final ValueChanged<DiscoveredLanHost> onSelectHost;
  final VoidCallback onScanOrPaste;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagFresnelGlassSurface(
      key: const ValueKey('pair-nearby-section'),
      borderRadius: 16,
      innerWell: true,
      padding: const EdgeInsets.all(11),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (scanning)
                SizedBox(
                  width: 14,
                  height: 14,
                  child: GrassBagActivityIndicator(radius: 6.5, color: t.primary),
                )
              else
                Icon(
                  hosts.isNotEmpty
                      ? CupertinoIcons.wifi
                      : CupertinoIcons.antenna_radiowaves_left_right,
                  size: 14,
                  color: hosts.isNotEmpty ? t.ok : t.text3,
                ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  scanning
                      ? '正在查找附近电脑…'
                      : (hosts.isNotEmpty
                          ? '发现 ${hosts.length} 台附近电脑'
                          : '没有发现附近设备'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
              ),
              GrassBagSpringTap(
                enablePointerGlow: false,
                haptic: true,
                enabled: !scanning,
                onTap: onRescan,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                  child: Text(
                    scanning ? '查找中' : '重新查找',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: scanning ? t.text3 : t.primary,
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (hosts.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (int i = 0; i < hosts.length; i++) ...[
              if (i > 0) const SizedBox(height: 6),
              _LanHostTile(
                host: hosts[i],
                selected: selectedAddr == hosts[i].address,
                onTap: () => onSelectHost(hosts[i]),
              ),
            ],
          ] else if (!scanning) ...[
            const SizedBox(height: 8),
            GrassBagSecondaryGlassButton(
              label: '扫码或粘贴链接',
              icon: CupertinoIcons.qrcode_viewfinder,
              height: 34,
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              onTap: onScanOrPaste,
            ),
          ],
        ],
      ),
    );
  }
}

class _LanHostTile extends StatelessWidget {
  const _LanHostTile({
    required this.host,
    required this.selected,
    required this.onTap,
  });

  final DiscoveredLanHost host;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final oneTapReady = !host.requiresAuth && host.isDsh;
    return GrassBagSpringTap(
      enablePointerGlow: false,
      haptic: true,
      onTap: onTap,
      child: GrassBagFresnelGlassSurface(
        borderRadius: 14,
        innerWell: !selected,
        interactive: true,
        tintColor: selected ? t.primarySoft : null,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            Icon(
              host.isDsh ? CupertinoIcons.desktopcomputer : CupertinoIcons.globe,
              size: 15,
              color: oneTapReady ? t.ok : t.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    host.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: t.text,
                    ),
                  ),
                  Text(
                    '${host.address} · ${host.latencyMs}ms',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10.5,
                      color: t.text3,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            GrassBagFresnelGlassSurface(
              isPill: true,
              innerWell: true,
              tintColor: oneTapReady ? t.okSoft : t.primarySoft,
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
              child: Text(
                oneTapReady ? '连接' : '连接并授权',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: oneTapReady ? t.ok : t.primary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CompactStepRow extends StatelessWidget {
  const _CompactStepRow({required this.step, required this.text});

  final String step;
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: GrassBagFresnelGlassSurface(
            isCircle: true,
            innerWell: true,
            tintColor: t.primarySoft,
            width: 18,
            height: 18,
            alignment: Alignment.center,
            child: Text(
              step,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                color: t.primary,
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 12, height: 1.4, color: t.text2),
          ),
        ),
      ],
    );
  }
}

class _CommandCopyRow extends StatelessWidget {
  const _CommandCopyRow({
    required this.label,
    required this.command,
    required this.onCopy,
  });

  final String label;
  final String command;
  final ValueChanged<String> onCopy;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagFresnelGlassSurface(
      borderRadius: 12,
      innerWell: true,
      padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: t.text3),
                ),
                const SizedBox(height: 3),
                Text(
                  command,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 11,
                    height: 1.35,
                    color: t.text,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          Tooltip(
            message: '复制命令',
            child: GrassBagSpringTap(
              enablePointerGlow: false,
              haptic: true,
              onTap: () => onCopy(command),
              child: GrassBagFresnelGlassSurface(
                borderRadius: 9,
                innerWell: true,
                interactive: true,
                tintColor: t.primarySoft,
                width: 32,
                height: 32,
                alignment: Alignment.center,
                child: Icon(CupertinoIcons.doc_on_doc, size: 13.5, color: t.primary),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
