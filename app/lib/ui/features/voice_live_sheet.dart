import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

/// Convenience launcher for the Apple Liquid Glass Real-Time Voice & Wake Word
/// control sheet (`capabilities.voiceRealtime`).
Future<void> showVoiceLiveSheet(
  BuildContext context, {
  KernelVoiceLivePort? voicePortOverride,
  int initialModeIndex = 0,
}) {
  return showGrassBagSheet<void>(
    context,
    title: '实时语音与声控',
    subtitle: '4 引擎服务端持钥双工通话 · 流式 STT/TTS · 唤醒词',
    bodyBuilder: (_) => VoiceLiveSheet(
      voicePortOverride: voicePortOverride,
      initialModeIndex: initialModeIndex,
      embeddedInSheet: true,
    ),
  );
}

/// Full-page Apple Liquid Glass wrapper for navigating directly to the Real-Time
/// Voice & Wake Word panel from All Features / Settings.
class VoiceLivePage extends ConsumerWidget {
  const VoiceLivePage({
    super.key,
    this.voicePortOverride,
    this.initialModeIndex = 0,
    this.initialTranscriptOverride,
  });

  final KernelVoiceLivePort? voicePortOverride;
  final int initialModeIndex;
  final String? initialTranscriptOverride;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final glassTier = ref.watch(appProvider.select((s) => s.glassTier));
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: isWide ? 760 : double.infinity,
                    ),
                    child: CustomScrollView(
                      physics: const BouncingScrollPhysics(
                        parent: AlwaysScrollableScrollPhysics(),
                      ),
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(
                            16,
                            topPad + 76,
                            16,
                            32 + botPad,
                          ),
                          sliver: SliverToBoxAdapter(
                            child: VoiceLiveSheet(
                              voicePortOverride: voicePortOverride,
                              initialModeIndex: initialModeIndex,
                              initialTranscriptOverride:
                                  initialTranscriptOverride,
                              embeddedInSheet: false,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagUnifiedHeader(
                  title: '实时语音与声控',
                  subtitle: '4 大实时语音引擎与流式声控',
                  tier: glassTier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(context).maybePop(),
                ),
              ),
              const GrassBagToastOverlay(bottomOffset: 28),
            ],
          ),
        ),
      ),
    );
  }
}

/// Capability-driven native Apple Liquid Glass Real-Time Voice & Wake Word Panel
/// (`capabilities.voiceRealtime`).
///
/// Features:
/// - Liquid Glass breathing acoustic waveform hero viewport
/// - Segmented mode switch:
///   0. 实时通话（4 引擎: `GPT-Live` / `Gemini Live` / `Grok Voice` / `ElevenLabs Realtime`）
///   1. 低延迟流式 STT / TTS（`/api/audio/transcribe-stream` + `/api/audio/speak-stream` + Barge-in `stop`）
/// - Server-held API key security & LAN direct/relay indicator badges
/// - Model & Voice selectors, live transcript captions, one-tap Start / Hang-up (`release`),
///   instant Barge-in interrupt button, and dedicated Wake Word control card.
class VoiceLiveSheet extends ConsumerStatefulWidget {
  const VoiceLiveSheet({
    super.key,
    this.voicePortOverride,
    this.initialModeIndex = 0,
    this.initialTranscriptOverride,
    this.embeddedInSheet = false,
  });

  final KernelVoiceLivePort? voicePortOverride;
  final int initialModeIndex;
  final String? initialTranscriptOverride;
  final bool embeddedInSheet;

  @override
  ConsumerState<VoiceLiveSheet> createState() => _VoiceLiveSheetState();
}

class _VoiceLiveSheetState extends ConsumerState<VoiceLiveSheet>
    with SingleTickerProviderStateMixin {
  late final AnimationController _waveCtrl;
  late int _modeIndex; // 0 = 4-engine realtime call, 1 = streaming STT/TTS

  bool _loading = true;
  String? _loadError;

  KernelVoiceConfig _config = const KernelVoiceConfig();
  KernelVoiceLiveStatus _liveStatus = const KernelVoiceLiveStatus();
  KernelWakeWordStatus _wakeStatus = const KernelWakeWordStatus();

  String _selectedEngineId = 'gpt-live';
  List<KernelVoiceModelOption> _models = const <KernelVoiceModelOption>[];
  List<KernelVoiceOption> _voices = const <KernelVoiceOption>[];
  String _selectedModelId = '';
  String _selectedVoiceId = '';

  KernelVoiceLiveSession? _activeSession;
  bool _sessionBusy = false;
  bool _wakeBusy = false;

  // Streaming STT / TTS handles & live transcript state
  KernelTranscribeStreamHandle? _sttHandle;
  KernelSpeakStreamHandle? _ttsHandle;
  StreamSubscription<KernelVoiceStreamEvent>? _sttSub;
  StreamSubscription<KernelVoiceStreamEvent>? _ttsSub;
  bool _sttActive = false;
  bool _ttsSpeaking = false;
  String _liveTranscript = '';
  String _partialCaption = '';
  final TextEditingController _ttsInputCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _modeIndex = widget.initialModeIndex.clamp(0, 1);
    if (widget.initialTranscriptOverride != null) {
      _liveTranscript = widget.initialTranscriptOverride!;
    }
    _waveCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2800),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!GrassBagMotion.reduceMotion(context)) {
        _waveCtrl.repeat();
      }
      unawaited(_loadAll());
    });
  }

  @override
  void dispose() {
    _waveCtrl.dispose();
    _ttsInputCtrl.dispose();
    unawaited(_closeStreams());
    super.dispose();
  }

  Future<void> _closeStreams() async {
    await _sttSub?.cancel();
    await _ttsSub?.cancel();
    _sttSub = null;
    _ttsSub = null;
    try {
      await _sttHandle?.close();
    } catch (_) {}
    try {
      await _ttsHandle?.close();
    } catch (_) {}
    _sttHandle = null;
    _ttsHandle = null;
  }

  KernelVoiceLivePort? _resolvePort() =>
      widget.voicePortOverride ?? ref.read(appProvider.notifier).voiceLivePort;

  Future<void> _loadAll() async {
    final port = _resolvePort();
    if (port == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = null;
        });
      }
      return;
    }
    if (mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        port.loadVoiceConfig().catchError((_) => const KernelVoiceConfig()),
        port
            .loadVoiceLiveStatus()
            .catchError((_) => const KernelVoiceLiveStatus()),
        port.loadWakeStatus().catchError((_) => const KernelWakeWordStatus()),
      ]);
      if (!mounted) return;
      final cfg = results[0] as KernelVoiceConfig;
      final live = results[1] as KernelVoiceLiveStatus;
      final wake = results[2] as KernelWakeWordStatus;

      final firstAvail = live.engines
          .where((e) => e.available)
          .map((e) => e.id)
          .firstOrNull;
      final nextEngine = live.activeEngineId ??
          firstAvail ??
          (cfg.defaultEngine.isNotEmpty ? cfg.defaultEngine : 'gpt-live');

      setState(() {
        _config = cfg;
        _liveStatus = live;
        _wakeStatus = wake;
        _selectedEngineId = nextEngine;
        if (live.activeSessionId != null && live.activeSessionId!.isNotEmpty) {
          _activeSession = KernelVoiceLiveSession(
            sessionId: live.activeSessionId!,
            engineId: live.activeEngineId ?? nextEngine,
            status: 'active',
          );
        }
        _loading = false;
      });
      await _loadEngineOptions(nextEngine);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  Future<void> _loadEngineOptions(String engineId) async {
    final port = _resolvePort();
    if (port == null) return;
    try {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        port
            .listRealtimeModels(engineId)
            .catchError((_) => const <KernelVoiceModelOption>[]),
        port
            .listVoices(engineId)
            .catchError((_) => const <KernelVoiceOption>[]),
      ]);
      if (!mounted || _selectedEngineId != engineId) return;
      final models = results[0] as List<KernelVoiceModelOption>;
      final voices = results[1] as List<KernelVoiceOption>;
      setState(() {
        _models = models;
        _voices = voices;
        _selectedModelId = models.isNotEmpty ? models.first.id : '';
        _selectedVoiceId = voices.isNotEmpty ? voices.first.id : '';
      });
    } catch (_) {}
  }

  Future<void> _toggleLiveCall() async {
    final port = _resolvePort();
    if (port == null || _sessionBusy) return;
    setState(() => _sessionBusy = true);
    try {
      if (_activeSession != null) {
        final sid = _activeSession!.sessionId;
        await port.releaseVoiceLiveSession(sid);
        if (!mounted) return;
        setState(() {
          _activeSession = null;
          _sessionBusy = false;
          _partialCaption = '';
        });
        ref.read(appProvider.notifier).showToast('已挂断并释放实时语音会话',
            tone: ToastTone.info);
      } else {
        final sess = await port.startVoiceLiveSession(
          engineId: _selectedEngineId,
          model: _selectedModelId.isNotEmpty ? _selectedModelId : null,
          voice: _selectedVoiceId.isNotEmpty ? _selectedVoiceId : null,
        );
        if (!mounted) return;
        setState(() {
          _activeSession = sess;
          _sessionBusy = false;
          if (_liveTranscript.isEmpty) {
            _liveTranscript =
                '实时通道已就绪（${_engineDisplayName(sess.engineId)} · ${sess.transport.toUpperCase()}）';
          }
        });
        ref.read(appProvider.notifier).showToast(
              '已接入 ${_engineDisplayName(sess.engineId)} 实时通话',
              tone: ToastTone.ok,
            );
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _sessionBusy = false);
      ref.read(appProvider.notifier).showToast('语音会话操作失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _toggleStreamingStt() async {
    final port = _resolvePort();
    if (port == null) return;
    if (_sttActive) {
      _sttHandle?.commit();
      _sttHandle?.stop();
      await _sttSub?.cancel();
      await _sttHandle?.close();
      _sttSub = null;
      _sttHandle = null;
      if (mounted) setState(() => _sttActive = false);
      return;
    }
    try {
      final handle = await port.openTranscribeStream(
        sampleRate: _config.sampleRate,
      );
      _sttHandle = handle;
      _sttSub = handle.events.listen((ev) {
        if (!mounted) return;
        if (ev.type == 'partial' && ev.text != null) {
          setState(() => _partialCaption = ev.text!);
        } else if (ev.isFinal && ev.text != null) {
          setState(() {
            _liveTranscript = _liveTranscript.isEmpty
                ? ev.text!
                : '$_liveTranscript\n${ev.text!}';
            _partialCaption = '';
          });
        }
      });
      // Send a minimal silent frame header so loopback / live endpoints confirm readiness.
      handle.sendPcm(Uint8List(320));
      if (mounted) setState(() => _sttActive = true);
    } catch (e) {
      if (!mounted) return;
      ref.read(appProvider.notifier).showToast('开启流式转写失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _triggerStreamingTts() async {
    final port = _resolvePort();
    final text = _ttsInputCtrl.text.trim().isEmpty
        ? '已就绪，请说出你的指令。'
        : _ttsInputCtrl.text.trim();
    if (port == null) return;
    try {
      _ttsHandle ??= await port.openSpeakStream();
      _ttsSub ??= _ttsHandle!.events.listen((ev) {
        if (!mounted) return;
        if (ev.type == 'audio_start') {
          setState(() => _ttsSpeaking = true);
        } else if (ev.type == 'audio_end') {
          setState(() => _ttsSpeaking = false);
        }
      });
      setState(() => _ttsSpeaking = true);
      _ttsHandle!.speak(
        text,
        utteranceId: 'utt-${DateTime.now().millisecondsSinceEpoch}',
        voice: _selectedVoiceId.isNotEmpty ? _selectedVoiceId : null,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _ttsSpeaking = false);
      ref.read(appProvider.notifier).showToast('流式播报失败：$e',
          tone: ToastTone.error);
    }
  }

  void _triggerBargeInStop() {
    _ttsHandle?.bargeInStop();
    _sttHandle?.stop();
    if (mounted) {
      setState(() {
        _ttsSpeaking = false;
        _partialCaption = '已触发 Barge-in 瞬时语音打断';
      });
    }
    ref.read(appProvider.notifier).showToast('已瞬时打断当前播报', tone: ToastTone.info);
  }

  Future<void> _controlWake(String action) async {
    final port = _resolvePort();
    if (port == null || _wakeBusy) return;
    setState(() => _wakeBusy = true);
    try {
      final next = switch (action) {
        'start' => await port.startWake(
            phrase: _wakeStatus.phrase.isNotEmpty ? _wakeStatus.phrase : null,
          ),
        'stop' => await port.stopWake(),
        'pause' => await port.pauseWake(),
        _ => await port.resumeWake(),
      };
      if (!mounted) return;
      setState(() {
        _wakeStatus = next;
        _wakeBusy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _wakeBusy = false);
      ref.read(appProvider.notifier).showToast('唤醒词控制失败：$e',
          tone: ToastTone.error);
    }
  }

  String _engineDisplayName(String id) {
    for (final e in _liveStatus.engines) {
      if (e.id == id) return e.displayName;
    }
    return switch (id) {
      'gpt-live' => 'GPT-Live',
      'gemini-live' => 'Gemini Live',
      'grok-voice' => 'Grok Voice',
      'elevenlabs-realtime' => 'ElevenLabs Realtime',
      _ => id,
    };
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          voiceCap: s.kernel.capabilities.voiceRealtime,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final port = _resolvePort();
    final canUse = widget.voicePortOverride != null || slice.voiceCap;

    if (!canUse) {
      return GrassBagFeatureEmptyCard(
        icon: CupertinoIcons.waveform_circle,
        title: '当前内核未开放实时语音',
        subtitle: '连接支持双工实时语音引擎的主机后即可开启声控通话。',
        tier: slice.glassTier,
      );
    }

    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 42),
        child: Center(child: GrassBagActivityIndicator(radius: 13)),
      );
    }

    if (port == null) {
      return GrassBagFeatureEmptyCard(
        icon: CupertinoIcons.wifi_exclamationmark,
        title: '尚未连接到远程主机',
        subtitle: '连接在线主机后即可启动 4 引擎实时语音通话或低延迟流式 STT/TTS。',
        tier: slice.glassTier,
      );
    }

    final isLiveActive = _activeSession != null || _sttActive || _ttsSpeaking;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_loadError != null) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.error,
            icon: CupertinoIcons.exclamationmark_triangle_fill,
            title: '加载语音状态失败',
            message: _loadError!,
            borderRadius: 16,
          ),
          const SizedBox(height: 12),
        ],

        // Mode switcher
        GrassBagLiquidSegmentedControl(
          labels: const ['实时通话 (4引擎)', '流式 STT / TTS'],
          selectedIndex: _modeIndex,
          tier: slice.glassTier,
          onSelected: (i) => setState(() => _modeIndex = i),
        ),
        const SizedBox(height: 14),

        // Liquid Glass Breathing Acoustic Waveform Hero Viewport
        GrassBagCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  GrassBagFeatureStatusPill(
                    label: _config.serverHeldKeys ? '服务端安全持钥' : '客户端密钥',
                    tone: GrassBagFeatureStatusTone.success,
                    icon: CupertinoIcons.lock_shield_fill,
                    compact: true,
                  ),
                  GrassBagFeatureStatusPill(
                    label: _config.lanDirectAvailable ? '局域网直连可用' : '服务端加密中继',
                    tone: _config.lanDirectAvailable
                        ? GrassBagFeatureStatusTone.primary
                        : GrassBagFeatureStatusTone.neutral,
                    icon: CupertinoIcons.wifi,
                    compact: true,
                  ),
                  if (_activeSession != null)
                    GrassBagFeatureStatusPill(
                      label: '通话中 · ${_engineDisplayName(_activeSession!.engineId)}',
                      tone: GrassBagFeatureStatusTone.success,
                      showDot: true,
                      compact: true,
                    ),
                ],
              ),
              const SizedBox(height: 14),
              // Breathing Waveform Stage
              Container(
                height: 112,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: t.isDark
                        ? [
                            t.primary.withValues(alpha: 0.16),
                            t.dusk.withValues(alpha: 0.14),
                          ]
                        : [
                            t.primary.withValues(alpha: 0.08),
                            const Color(0xFFE0F2FE).withValues(alpha: 0.65),
                          ],
                  ),
                  border: Border.all(
                    color: t.isDark
                        ? Colors.white.withValues(alpha: 0.10)
                        : t.primary.withValues(alpha: 0.14),
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: AnimatedBuilder(
                    animation: _waveCtrl,
                    builder: (context, _) => CustomPaint(
                      painter: _LiquidAcousticWavePainter(
                        phase: _waveCtrl.value,
                        active: isLiveActive,
                        primary: t.primary,
                        secondary: t.dusk,
                        accent: t.ok,
                        isDark: t.isDark,
                      ),
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              isLiveActive
                                  ? CupertinoIcons.waveform
                                  : CupertinoIcons.mic_fill,
                              size: 26,
                              color: isLiveActive ? t.primary : t.text2,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _activeSession != null
                                  ? '${_engineDisplayName(_activeSession!.engineId)} 双工通话进行中'
                                  : (_sttActive
                                      ? '正在接收 16kHz PCM 流式转写…'
                                      : (_ttsSpeaking
                                          ? '正在低延迟流式语音播报…'
                                          : '轻触下方按钮开启实时语音')),
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                                color: t.text,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),

              // Live Transcript Subtitles Box
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: t.isDark
                      ? Colors.white.withValues(alpha: 0.05)
                      : Colors.white.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: t.sep),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '实时转写字幕',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: t.text3,
                          ),
                        ),
                        const Spacer(),
                        if (_partialCaption.isNotEmpty)
                          Flexible(
                            child: Text(
                              _partialCaption,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: t.primary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _liveTranscript.isNotEmpty
                          ? _liveTranscript
                          : '等待语音输入，实时字幕与打断状态将在此流式呈现…',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.4,
                        color: _liveTranscript.isNotEmpty ? t.text : t.text3,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // Primary Call & Instant Barge-in Row
              Row(
                children: [
                  Expanded(
                    flex: 3,
                    child: _modeIndex == 0
                        ? GrassBagPrimaryGlassButton(
                            label: _sessionBusy
                                ? '处理中…'
                                : (_activeSession != null ? '挂断通话' : '开始实时通话'),
                            icon: _activeSession != null
                                ? CupertinoIcons.phone_down_fill
                                : CupertinoIcons.phone_fill,
                            height: 42,
                            tier: slice.glassTier,
                            insideGlass: true,
                            enabled: !_sessionBusy,
                            onTap: () => unawaited(_toggleLiveCall()),
                          )
                        : GrassBagPrimaryGlassButton(
                            label: _sttActive ? '停止流式收音' : '开启流式转写',
                            icon: _sttActive
                                ? CupertinoIcons.stop_fill
                                : CupertinoIcons.mic_fill,
                            height: 42,
                            tier: slice.glassTier,
                            insideGlass: true,
                            onTap: () => unawaited(_toggleStreamingStt()),
                          ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 2,
                    child: GrassBagSecondaryGlassButton(
                      label: '瞬时打断',
                      icon: CupertinoIcons.hand_raised_fill,
                      height: 42,
                      tier: slice.glassTier,
                      insideGlass: true,
                      onTap: _triggerBargeInStop,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // Mode-specific controls
        if (_modeIndex == 0)
          _buildRealtimeEnginesSection(t, slice.glassTier)
        else
          _buildStreamingSttTtsSection(t, slice.glassTier),

        const SizedBox(height: 12),

        // Dedicated Wake Word Card
        _buildWakeWordCard(t, slice.glassTier),
      ],
    );
  }

  Widget _buildRealtimeEnginesSection(
    GrassBagTokens t,
    GrassBagGlassTier tier,
  ) {
    final engines = _liveStatus.engines;
    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '选择实时语音引擎（4 引擎）',
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w700,
              color: t.text,
            ),
          ),
          const SizedBox(height: 10),
          LayoutBuilder(
            builder: (context, constraints) {
              const spacing = 8.0;
              final itemW = (constraints.maxWidth - spacing) / 2;
              return Wrap(
                spacing: spacing,
                runSpacing: spacing,
                children: [
                  for (final eng in engines)
                    SizedBox(
                      width: itemW,
                      child: GrassBagSpringTap(
                        pressedScale: 0.97,
                        borderRadius: 16,
                        haptic: true,
                        onTap: () {
                          setState(() => _selectedEngineId = eng.id);
                          unawaited(_loadEngineOptions(eng.id));
                        },
                        child: GrassBagFresnelGlassSurface(
                          borderRadius: 16,
                          elevated: false,
                          paintTopSheen: false,
                          tintColor: _selectedEngineId == eng.id
                              ? (t.isDark
                                  ? t.primary.withValues(alpha: 0.20)
                                  : Color.lerp(Colors.white, t.primary, 0.10)!
                                      .withValues(alpha: 0.92))
                              : (t.isDark
                                  ? Colors.white.withValues(alpha: 0.05)
                                  : Colors.white.withValues(alpha: 0.78)),
                          padding: const EdgeInsets.all(11),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      eng.displayName,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                        color: _selectedEngineId == eng.id
                                            ? t.primary
                                            : t.text,
                                      ),
                                    ),
                                  ),
                                  GrassBagStatusDot(
                                    color: eng.available ? t.ok : t.text3,
                                    size: 6.5,
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              Text(
                                eng.protocolLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 10.5,
                                  color: t.text3,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                eng.available ? '服务端密钥已就绪' : '待配置服务端密钥',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: eng.available ? t.ok : t.text3,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
          if (_models.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              '模型选择',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: t.text2,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                for (final m in _models)
                  GrassBagFilterChip(
                    label: m.label,
                    selected: _selectedModelId == m.id,
                    onTap: () => setState(() => _selectedModelId = m.id),
                  ),
              ],
            ),
          ],
          if (_voices.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(
              '音色选择',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: t.text2,
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                for (final v in _voices)
                  GrassBagFilterChip(
                    label: v.category.isNotEmpty ? '${v.name} · ${v.category}' : v.name,
                    selected: _selectedVoiceId == v.id,
                    onTap: () => setState(() => _selectedVoiceId = v.id),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStreamingSttTtsSection(
    GrassBagTokens t,
    GrassBagGlassTier tier,
  ) {
    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                '低延迟流式语音合成测试',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: t.text,
                ),
              ),
              const Spacer(),
              GrassBagFeatureStatusPill(
                label: '${_config.sampleRate} Hz PCM',
                tone: GrassBagFeatureStatusTone.primary,
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'STT：${_config.sttProvider} · TTS：${_config.ttsProvider}',
            style: TextStyle(fontSize: 12, color: t.text3),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: GrassBagTextField(
                  controller: _ttsInputCtrl,
                  insideGlass: true,
                  placeholder: '输入试听文本，实时流式推送 TTS…',
                  fontSize: 13,
                ),
              ),
              const SizedBox(width: 8),
              GrassBagPrimaryGlassButton(
                label: _ttsSpeaking ? '播报中' : '试听播报',
                icon: CupertinoIcons.speaker_2_fill,
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                tier: tier,
                insideGlass: true,
                onTap: () => unawaited(_triggerStreamingTts()),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildWakeWordCard(GrassBagTokens t, GrassBagGlassTier tier) {
    final isListening = _wakeStatus.running && !_wakeStatus.paused;
    final statusLabel = isListening
        ? '监听中'
        : (_wakeStatus.paused ? '已暂停' : '未开启');
    final statusTone = isListening
        ? GrassBagFeatureStatusTone.success
        : (_wakeStatus.paused
            ? GrassBagFeatureStatusTone.warning
            : GrassBagFeatureStatusTone.neutral);

    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: CupertinoIcons.ear,
                accent: isListening ? t.ok : t.dusk,
                size: 36,
                borderRadius: 11,
                iconSize: 17,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '唤醒词（Wake Word）',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(width: 7),
                        GrassBagFeatureStatusPill(
                          label: statusLabel,
                          tone: statusTone,
                          showDot: isListening,
                          compact: true,
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '词组：「${_wakeStatus.phrase.isNotEmpty ? _wakeStatus.phrase : 'Hey Agent'}」 · 灵敏度 ${(_wakeStatus.sensitivity * 100).round()}%',
                      style: TextStyle(fontSize: 11.8, color: t.text3),
                    ),
                  ],
                ),
              ),
              GrassBagGlassSwitch(
                value: _wakeStatus.running,
                tier: tier,
                activeColor: t.ok,
                onChanged: (v) => unawaited(_controlWake(v ? 'start' : 'stop')),
              ),
            ],
          ),
          if (_wakeStatus.running) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: _wakeStatus.paused ? '恢复监听' : '静音暂停',
                    icon: _wakeStatus.paused
                        ? CupertinoIcons.play_fill
                        : CupertinoIcons.pause_fill,
                    height: 34,
                    tier: tier,
                    insideGlass: true,
                    enabled: !_wakeBusy,
                    onTap: () => unawaited(
                      _controlWake(_wakeStatus.paused ? 'resume' : 'pause'),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: GrassBagSecondaryGlassButton(
                    label: '关闭唤醒词',
                    icon: CupertinoIcons.stop_fill,
                    height: 34,
                    tier: tier,
                    insideGlass: true,
                    enabled: !_wakeBusy,
                    onTap: () => unawaited(_controlWake('stop')),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _LiquidAcousticWavePainter extends CustomPainter {
  const _LiquidAcousticWavePainter({
    required this.phase,
    required this.active,
    required this.primary,
    required this.secondary,
    required this.accent,
    required this.isDark,
  });

  final double phase;
  final bool active;
  final Color primary;
  final Color secondary;
  final Color accent;
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final cy = size.height * 0.56;
    final ampBase = active ? size.height * 0.22 : size.height * 0.11;

    void drawWave({
      required Color color,
      required double freq,
      required double phaseOffset,
      required double ampScale,
      required double strokeWidth,
    }) {
      final path = Path();
      final paint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round;

      for (double x = 0; x <= size.width; x += 4) {
        final norm = x / size.width;
        final envelope = math.sin(norm * math.pi);
        final angle = norm * freq * 2 * math.pi + (phase + phaseOffset) * 2 * math.pi;
        final y = cy + math.sin(angle) * ampBase * ampScale * envelope;
        if (x == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
      }
      canvas.drawPath(path, paint);
    }

    drawWave(
      color: primary.withValues(alpha: isDark ? 0.55 : 0.42),
      freq: 2.0,
      phaseOffset: 0.0,
      ampScale: 1.0,
      strokeWidth: 2.6,
    );
    drawWave(
      color: secondary.withValues(alpha: isDark ? 0.42 : 0.30),
      freq: 2.8,
      phaseOffset: 0.33,
      ampScale: 0.72,
      strokeWidth: 2.0,
    );
    drawWave(
      color: accent.withValues(alpha: isDark ? 0.36 : 0.25),
      freq: 3.6,
      phaseOffset: 0.66,
      ampScale: 0.48,
      strokeWidth: 1.6,
    );
  }

  @override
  bool shouldRepaint(covariant _LiquidAcousticWavePainter oldDelegate) =>
      oldDelegate.phase != phase ||
      oldDelegate.active != active ||
      oldDelegate.isDark != isDark;
}
