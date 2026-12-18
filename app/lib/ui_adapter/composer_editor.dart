import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_theme.dart';
import 'surface_host.dart';

const gbEditorChannel = '$gbSurfaceChannel/editor';

/// The focused editor is a document, not a declarative one-line field. It
/// owns its marked range, undo stack, selection and inner scrolling natively.
/// The app retains the controller, focus node, scope and all action policy.
class GbComposerEditor extends StatefulWidget {
  const GbComposerEditor({
    required super.key,
    required this.controller,
    required this.focusNode,
    required this.maxLines,
    required this.placeholder,
    required this.enterToSend,
    required this.hardwareSend,
    required this.private,
    required this.inScope,
    required this.plainText,
    required this.onCommand,
    required this.fallback,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final int maxLines;
  final String placeholder;
  final bool enterToSend, hardwareSend, private;
  final bool Function() inScope;
  final bool Function(String) plainText;
  final ValueChanged<String> onCommand;
  final Widget fallback;

  @override
  State<GbComposerEditor> createState() => _GbComposerEditorState();
}

/// Only valid UTF-16 boundaries can be used by TextEditingController. The
/// native side reports NSRange offsets, including the actual marked range.
TextEditingValue? gbEditorValue(Map<dynamic, dynamic> event) {
  final text = event['text'];
  if (text is! String) return null;
  bool valid(Object? n) =>
      n is int &&
      n >= 0 &&
      n <= text.length &&
      (n == 0 ||
          n == text.length ||
          text.codeUnitAt(n) & 0xfc00 != 0xdc00 ||
          text.codeUnitAt(n - 1) & 0xfc00 != 0xd800);
  final a = event['start'], b = event['end'];
  final c = event['mark'], d = event['limit'];
  if (!valid(a) || !valid(b) || a > b) return null;
  if (!(c == -1 && d == -1) && (!valid(c) || !valid(d) || c >= d)) {
    return null;
  }
  return TextEditingValue(
    text: text,
    selection: TextSelection(baseOffset: a, extentOffset: b),
    composing: TextRange(start: c, end: d),
  );
}

class _GbComposerEditorState extends State<GbComposerEditor> {
  static int _serial = 0;
  int _token = 0, _seq = 0, _epoch = 0;
  bool _native = false, _failed = false, _sticky = false;
  bool _compatMounted = false;
  bool _active = true, _scheduled = false, _receiving = false;
  bool? _focus;
  Timer? _timeout;
  MethodChannel? _channel;
  TextEditingValue? _known;
  Map<String, Object> _style = const {};
  Map<String, Object>? _sentStyle;
  int? _sentEpoch;
  double? _measured;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    widget.focusNode.addListener(_focusChanged);
  }

  @override
  void didUpdateWidget(GbComposerEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
      _known = null;
    }
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_focusChanged);
      widget.focusNode.addListener(_focusChanged);
      _focus = null;
    }
  }

  bool get _valid => mounted && _native && widget.inScope();

  bool _supported(TextEditingValue value) =>
      value.text.length <= 65536 && widget.plainText(value.text);

  void _changed() {
    if (_receiving || !mounted || !widget.inScope()) return;
    final value = widget.controller.value;
    if (!_native) {
      if (_sticky && !widget.focusNode.hasFocus && value.text.isEmpty) {
        setState(() => _sticky = false);
      }
      return;
    }
    if (_known == value) return;
    // An external write (send/clear, restoration, attachment or selection)
    // invalidates in-flight edits immediately, before the next frame.
    _known = value;
    _epoch++;
    if (!_supported(value) || value.isComposingRangeValid) {
      setState(() => _sticky = true);
    } else {
      _schedule();
    }
  }

  void _focusChanged() {
    if (!mounted || !widget.inScope()) return;
    if (!_native &&
        _sticky &&
        !widget.focusNode.hasFocus &&
        _supported(widget.controller.value)) {
      setState(() => _sticky = false);
    }
    if (_native) _schedule();
  }

  void _schedule() {
    if (_scheduled || _channel == null) return;
    _scheduled = true;
    scheduleMicrotask(() {
      _scheduled = false;
      if (_valid && !_sticky && _channel != null) _sync();
    });
  }

  void _created(int id, int token) {
    if (!_valid || token != _token) return;
    final channel = MethodChannel('$gbEditorChannel/$id');
    _channel = channel;
    channel.setMethodCallHandler((call) async {
      if (call.method != 'event') throw MissingPluginException();
      if (!_valid || _channel != channel || _sticky) return false;
      final e = call.arguments;
      if (e is! Map ||
          e['token'] != token ||
          e['epoch'] != _epoch ||
          e['seq'] is! int ||
          e['seq'] <= _seq) {
        return false;
      }
      _seq = e['seq'];
      if (e['kind'] == 'height') {
        final h = e['height'];
        if (h is! num || !h.isFinite || h < 1 || h > 4096) return false;
        if (_measured != h) setState(() => _measured = h.toDouble());
        return true;
      }
      if (!_active || ModalRoute.isCurrentOf(context) == false) return false;
      switch (e['kind']) {
        case 'focus':
          final focused = e['focused'];
          if (focused is! bool) return false;
          _focus = focused;
          if (focused && !widget.focusNode.hasFocus) {
            widget.focusNode.requestFocus();
          } else if (!focused && widget.focusNode.hasFocus) {
            widget.focusNode.unfocus();
          }
        case 'edit':
          final value = gbEditorValue(e);
          if (value == null) return false;
          _known = value;
          _receiving = true;
          try {
            widget.controller.value = value;
          } finally {
            _receiving = false;
          }
          // Paste hydration may have synchronously replaced text with an
          // opaque reference token. Never echo that token to a native view.
          if (_known != widget.controller.value) {
            _changed();
          } else if (!value.isComposingRangeValid && !_supported(value)) {
            setState(() => _sticky = true);
          }
        case 'command':
          final command = e['command'];
          if (!const {'send', 'steer', 'paste', 'up', 'escape'}
                  .contains(command) ||
              widget.controller.value.isComposingRangeValid) {
            return false;
          }
          widget.onCommand(command as String);
        default:
          return false;
      }
      return true;
    });
    _sync();
  }

  void _sync() {
    final channel = _channel;
    if (channel == null || !_valid || _sticky) return;
    final focus = widget.focusNode.hasFocus && _active;
    final reset = _sentEpoch != _epoch;
    if (!reset && _focus == focus && mapEquals(_sentStyle, _style)) return;
    final value = widget.controller.value;
    if (reset && (!_supported(value) || value.isComposingRangeValid)) {
      setState(() => _sticky = true);
      return;
    }
    final sel = value.selection;
    _known = value;
    final frame = <String, Object>{
      'version': 1,
      'token': _token,
      'epoch': _epoch,
      'style': _style,
      if (_focus != focus || _sentEpoch == null) 'focus': focus,
      if (reset) ...{
        'text': value.text,
        'start': sel.isValid ? sel.start : value.text.length,
        'end': sel.isValid ? sel.end : value.text.length,
      }
    };
    _sentStyle = _style;
    _focus = focus;
    _sentEpoch = _epoch;
    unawaited(() async {
      try {
        final ok = await channel
            .invokeMethod<bool>('apply', frame)
            .timeout(const Duration(seconds: 3));
        if (_channel != channel) return;
        if (ok != true) {
          _fail();
        } else {
          _timeout?.cancel();
        }
      } on Object {
        if (_channel == channel) _fail();
      }
    }());
  }

  void _fail() {
    if (!mounted || !_native || _failed) return;
    setState(() => _failed = true);
  }

  void _detach() {
    _native = false;
    _timeout?.cancel();
    final c = _channel;
    _channel = null;
    c?.setMethodCallHandler(null);
    c?.invokeMethod<void>('dispose').ignore();
    _sentStyle = null;
    _known = null;
    _focus = null;
    _sentEpoch = null;
    _measured = null;
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    widget.focusNode.removeListener(_focusChanged);
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final backend = GbPageScope.of(context);
    final allowed = backend is GbSwiftBackend &&
        backend.editorVersion == 1 &&
        const bool.fromEnvironment('GRASSBAG_APPLE_COMPOSER',
            defaultValue: true);
    if (allowed && !_failed && !_native && !_sticky) {
      final value = widget.controller.value;
      // Never steal an already-active Flutter IME during late negotiation.
      if (value.isComposingRangeValid ||
          (_compatMounted && widget.focusNode.hasFocus) ||
          !_supported(value)) {
        _sticky = true;
      } else {
        _native = true;
        _token = ++_serial;
        _seq = 0;
        _epoch = 1;
        _timeout = Timer(const Duration(seconds: 4), _fail);
      }
    }
    if (!allowed || _failed || _sticky) {
      if (!allowed) {
        // Explicit user toggle-off clears sticky/failed latches so re-enabling
        // Apple Native UI later cleanly re-engages the native editor.
        _sticky = false;
        _failed = false;
      }
      if (_native) {
        final restoreFocus = widget.focusNode.hasFocus;
        _detach();
        if (restoreFocus) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                widget.inScope() &&
                ModalRoute.isCurrentOf(context) != false) {
              widget.focusNode.requestFocus();
            }
          });
        }
      }
      _compatMounted = true;
      return widget.fallback;
    }
    _compatMounted = false;
    final colors = GrassBagTokens.of(context);
    _active = ModalRoute.isCurrentOf(context) != false;
    final font =
        MediaQuery.textScalerOf(context).scale(15).clamp(8.0, 96.0).toDouble();
    _style = {
      'placeholder': widget.placeholder,
      'lines': widget.maxLines,
      'private': widget.private,
      'send': widget.enterToSend,
      'hardwareSend': widget.hardwareSend,
      'font': font,
      'dark': colors.isDark,
      'textColor': colors.text.toARGB32(),
      'hintColor':
          (MediaQuery.highContrastOf(context) ? colors.text : colors.text2)
              .toARGB32(),
      'accent': colors.primary.toARGB32(),
      'active': _active,
    };
    _schedule();
    final token = _token;
    final minHeight = (font * 1.4).ceilToDouble() + 8;
    final maxHeight = (font * 1.6 * widget.maxLines).ceilToDouble() + 8;
    return SizedBox(
      height: (_measured ?? minHeight).clamp(minHeight, maxHeight),
      width: double.infinity,
      child: Focus(
        focusNode: widget.focusNode,
        includeSemantics: false,
        child: defaultTargetPlatform == TargetPlatform.macOS
            ? AppKitView(
                viewType: gbEditorChannel,
                onPlatformViewCreated: (id) => _created(id, token))
            : UiKitView(
                viewType: gbEditorChannel,
                onPlatformViewCreated: (id) => _created(id, token),
                gestureRecognizers: {
                  Factory<OneSequenceGestureRecognizer>(
                      () => EagerGestureRecognizer()),
                },
              ),
      ),
    );
  }
}
