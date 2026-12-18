import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/declarative_surface.dart';
import '../../ui_adapter/surface_host.dart';
import '../../ui_adapter/surface_tree.dart';
import '../common/grassbag_sheets.dart';
import 'schemastery_form.dart';
import 'sdui_renderer.dart';
import 'sdui_security.dart';

/// One host for the extension viewport. Keep native event IDs local to this
/// host: a slot at the same index in a refreshed remote panel is NOT the
/// previous action. No prompt, payload or endpoint crosses into the Swift VM.
class SduiSurfaceViewport extends StatefulWidget {
  const SduiSurfaceViewport(
      {super.key,
      required this.root,
      required this.padding,
      required this.connected,
      required this.onAction,
      required this.onCopied,
      required this.tabs,
      required this.selected,
      required this.select,
      required this.loading,
      required this.refresh,
      required this.reconnect,
      required this.fallback,
      required this.tier});

  final Map<String, dynamic>? root;
  final EdgeInsets padding;
  final bool connected, loading;
  final SduiActionCallback onAction;
  final ValueChanged<String> onCopied;
  final List<String> tabs;
  final int selected;
  final ValueChanged<int> select;
  final VoidCallback refresh, reconnect;
  final GrassBagGlassTier tier;
  final Widget fallback;

  @override
  State<SduiSurfaceViewport> createState() => _SduiSurfaceViewportState();
}

class _SduiSurfaceViewportState extends State<SduiSurfaceViewport> {
  final _busy = <String>{};
  final _errors = <String, String>{};
  final _actionSeq = <String, int>{};
  int _rootGeneration = 0;

  @override
  void didUpdateWidget(SduiSurfaceViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.root, widget.root)) {
      _rootGeneration++;
      _busy.clear();
      _errors.clear();
      _actionSeq.clear();
    }
  }

  GbElementNode button(String path, Map<String, dynamic> item) {
    final id = (item['id'] ?? item['actionId'])?.toString() ?? 'action';
    final label = item['label']?.toString() ?? id;
    final style = (item['style'] ?? item['variant'])?.toString() ?? 'secondary';
    final confirm = item['confirmText']?.toString().trim();
    final itemMeta = sduiToStringKeyMap(item);
    final payload = item['payload'] is Map
        ? sduiSafeDeepCopy(sduiToStringKeyMap(item['payload']),
            maxDepth: 12, maxNodes: 256) as Map<String, dynamic>
        : null;
    final pending = _busy.contains(path);
    final root = widget.root;
    final gen = _rootGeneration;
    Future<void> trigger() async {
      if (!mounted ||
          gen != _rootGeneration ||
          !identical(root, widget.root) ||
          _busy.contains(path)) {
        return;
      }
      final violation = sduiValidateAction(
        actionId: id,
        item: itemMeta,
        payload: payload,
      );
      if (violation != null) {
        setState(() {
          _errors[path] = violation;
        });
        return;
      }
      final seq = (_actionSeq[path] ?? 0) + 1;
      _actionSeq[path] = seq;
      setState(() {
        _busy.add(path);
        _errors.remove(path);
      });
      String? error;
      try {
        if (confirm != null && confirm.isNotEmpty) {
          final ok = await showGrassBagConfirmDialog(context,
              title: label,
              message: confirm,
              confirmLabel: '确认执行',
              isDestructive: style == 'danger');
          if (!ok ||
              !mounted ||
              gen != _rootGeneration ||
              !identical(widget.root, root) ||
              _actionSeq[path] != seq) {
            return;
          }
        }
        error = await widget.onAction(id, payload);
      } catch (e) {
        error = e.toString();
      } finally {
        if (mounted &&
            gen == _rootGeneration &&
            identical(widget.root, root) &&
            _actionSeq[path] == seq) {
          setState(() {
            _busy.remove(path);
            if (error != null) _errors[path] = error;
          });
        }
      }
    }

    return GbElementNode(
        id: GbNodeId('$path:action'),
        kind: GbElement.column,
        children: [
          GbElementNode(
              id: GbNodeId('$path:press'),
              kind: GbElement.button,
              props: {
                'title': pending ? '执行中…' : label,
                'buttonStyle': style,
                if (style == 'danger') 'role': 'destructive',
                if (pending) 'disabled': true
              },
              handlers: {
                if (!pending) GbInput.press: (_) => unawaited(trigger())
              }),
          if (_errors[path] case final error?)
            GbElementNode(
                id: GbNodeId('$path:error'),
                kind: GbElement.text,
                props: {'title': error, 'tone': 'error', 'font': 'footnote'}),
        ]);
  }

  @override
  Widget build(BuildContext context) {
    final root = widget.root;
    if (root == null ||
        !GrassBagAppleNativeUi.isApplePlatform ||
        widget.tabs.length > 128 ||
        (widget.tabs.isNotEmpty &&
            (widget.selected < 0 || widget.selected >= widget.tabs.length))) {
      return widget.fallback;
    }
    if (root['type'] == 'schema_form' &&
        widget.tabs.length <= 1 &&
        root['schema'] is Map &&
        root.keys.every(
            const {'type', 'schema', 'values', 'submitActionId'}.contains)) {
      return SchemasteryForm(
          viewportPadding: widget.padding,
          readOnly: !widget.connected,
          readOnlyMessage: '主机已断开，重连后才能提交表单。',
          schema: sduiToStringKeyMap(root['schema']),
          ownsViewport: true,
          initialValues: root['values'] is Map
              ? sduiToStringKeyMap(root['values'])
              : const {},
          tier: widget.tier,
          onSubmit: (values) async {
            final submitId = root['submitActionId']?.toString() ?? 'submit';
            final violation = sduiValidateAction(actionId: submitId);
            if (violation != null) return violation;
            return await widget.onAction(submitId, values);
          });
    }
    if (GbPageScope.of(context) == null) return widget.fallback;
    final surface = GbDeclarativeSurface.sdui(
            sduiButton: button,
            copy: (value) {
              unawaited(Clipboard.setData(ClipboardData(text: value)));
              widget.onCopied(value);
            })
        .compile(root, compact: MediaQuery.sizeOf(context).width < 480,
            onRefresh: () {
      if (!widget.loading) widget.refresh();
    }, prefix: [
      if (!widget.connected)
        GbElementNode(
            id: const GbNodeId('offline'),
            kind: GbElement.item,
            props: const {
              'title': '未连接主机 · 重试连接',
              'subtitle': '扩展诊断面板来自已连接的主机，恢复连接后自动加载。',
              'warn': true,
              'icon': 'wifi.exclamationmark'
            },
            handlers: {
              GbInput.press: (_) => widget.reconnect()
            }),
      if (widget.tabs.isNotEmpty)
        GbElementNode(
            id: const GbNodeId('tabs'),
            kind: GbElement.picker,
            props: {
              'title': '扩展面板',
              'options': widget.tabs,
              'value': widget.selected,
              'pickerStyle': widget.tabs.length <= 3 ? 'segmented' : 'menu'
            },
            handlers: {
              GbInput.change: (v) {
                final idx =
                    v is int ? v : (v is num && v.isFinite ? v.toInt() : -1);
                if (idx >= 0 && idx < widget.tabs.length) {
                  widget.select(idx);
                }
              }
            }),
      if (widget.loading)
        GbElementNode(
            id: const GbNodeId('loading'),
            kind: GbElement.progress,
            props: const {'title': '刷新中…'}),
    ]);
    return surface == null
        ? widget.fallback
        : GbSurfaceHost(
            owner: root,
            tree: surface,
            padding: widget.padding,
            fallback: (_) => widget.fallback);
  }
}
