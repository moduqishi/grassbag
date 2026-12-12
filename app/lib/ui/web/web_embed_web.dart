import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';

@JS('document')
external JSObject get _document;

@JS('window')
external JSObject get _window;

final Map<String, JSObject> _iframes = <String, JSObject>{};
final Map<String, String> _iframeUrls = <String, String>{};
final Map<String, String> _appliedIframeUrls = <String, String>{};
final Set<String> _registeredViews = <String>{};

bool get supportsWebIframeEmbed => true;

Widget buildWebIframeView({
  required String viewType,
  required String url,
}) {
  _iframeUrls[viewType] = url;
  if (_registeredViews.add(viewType)) {
    ui_web.platformViewRegistry.registerViewFactory(viewType, (int viewId) {
      final iframe = _document.callMethod<JSObject>('createElement'.toJS, 'iframe'.toJS);
      final targetUrl = _iframeUrls[viewType] ?? url;
      iframe.setProperty('src'.toJS, targetUrl.toJS);
      _appliedIframeUrls[viewType] = targetUrl;
      iframe.setProperty('allow'.toJS, 'clipboard-read; clipboard-write; fullscreen'.toJS);
      iframe.setProperty('referrerPolicy'.toJS, 'no-referrer'.toJS);
      final style = iframe.getProperty<JSObject>('style'.toJS);
      style.setProperty('border'.toJS, '0'.toJS);
      style.setProperty('width'.toJS, '100%'.toJS);
      style.setProperty('height'.toJS, '100%'.toJS);
      style.setProperty('display'.toJS, 'block'.toJS);
      style.setProperty('background'.toJS, 'transparent'.toJS);
      _iframes[viewType] = iframe;
      return iframe;
    });
  } else {
    updateWebIframeUrl(viewType, url);
  }
  return HtmlElementView(viewType: viewType);
}

void updateWebIframeUrl(String viewType, String url, {bool forceReload = false}) {
  _iframeUrls[viewType] = url;
  final iframe = _iframes[viewType];
  if (iframe == null) return;
  // Compare against our own last-applied URL string instead of DOM `iframe.src` (which
  // browsers normalize by appending a trailing `/`, previously causing infinite iframe reloads!).
  final lastApplied = _appliedIframeUrls[viewType];
  if (forceReload || lastApplied != url) {
    if (forceReload && lastApplied == url) {
      iframe.setProperty('src'.toJS, 'about:blank'.toJS);
    }
    iframe.setProperty('src'.toJS, url.toJS);
    _appliedIframeUrls[viewType] = url;
  }
}

void disposeWebIframe(String viewType) {
  _iframeUrls.remove(viewType);
  _appliedIframeUrls.remove(viewType);
  final iframe = _iframes.remove(viewType);
  if (iframe != null) {
    try {
      iframe.setProperty('src'.toJS, 'about:blank'.toJS);
    } catch (_) {}
  }
}

bool openUrlInNewTab(String url) {
  try {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    // Do NOT pass 'noopener' in windowFeatures because HTML spec mandates returning `null`
    // even when the popup succeeds; instead clear `win.opener = null` after opening.
    final win = _window.callMethod<JSObject?>('open'.toJS, uri.toString().toJS, '_blank'.toJS);
    if (win != null) {
      try {
        win.setProperty('opener'.toJS, null);
      } catch (_) {}
      return true;
    }
    return false;
  } catch (_) {
    return false;
  }
}

String? readBrowserQueryParam(String key) {
  try {
    final loc = _window.getProperty<JSObject>('location'.toJS);
    final href = loc.getProperty<JSAny?>('href'.toJS)?.dartify()?.toString();
    if (href == null || href.isEmpty) return null;
    final uri = Uri.tryParse(href);
    return uri?.queryParameters[key];
  } catch (_) {
    return null;
  }
}

String? readBrowserOrigin() {
  try {
    final loc = _window.getProperty<JSObject>('location'.toJS);
    return loc.getProperty<JSAny?>('origin'.toJS)?.dartify()?.toString();
  } catch (_) {
    return null;
  }
}

/// Real browser file picker (`<input type="file">`) returning actual file bytes.
Future<({String name, String mimeType, Uint8List bytes})?> pickWebFile({
  String accept = '*/*',
}) async {
  final completer = Completer<({String name, String mimeType, Uint8List bytes})?>();
  JSObject? inputEl;
  JSFunction? onWindowFocus;
  void cleanup() {
    try {
      if (onWindowFocus != null) {
        _window.callMethod<JSAny?>('removeEventListener'.toJS, 'focus'.toJS, onWindowFocus);
        onWindowFocus = null;
      }
      if (inputEl != null) {
        inputEl!.callMethod<JSAny?>('remove'.toJS);
        inputEl = null;
      }
    } catch (_) {}
  }

  try {
    final input = _document.callMethod<JSObject>('createElement'.toJS, 'input'.toJS);
    inputEl = input;
    input.setProperty('type'.toJS, 'file'.toJS);
    input.setProperty('accept'.toJS, accept.toJS);
    final style = input.getProperty<JSObject>('style'.toJS);
    style.setProperty('display'.toJS, 'none'.toJS);
    final body = _document.getProperty<JSObject?>('body'.toJS);
    body?.callMethod<JSAny?>('appendChild'.toJS, input);

    final onChange = ((JSAny? _) {
      final files = input.getProperty<JSObject?>('files'.toJS);
      final len = (files?.getProperty<JSNumber?>('length'.toJS)?.toDartInt) ?? 0;
      if (files == null || len <= 0) {
        cleanup();
        if (!completer.isCompleted) completer.complete(null);
        return;
      }
      final file = files.callMethod<JSObject>('item'.toJS, 0.toJS);
      final name = file.getProperty<JSAny?>('name'.toJS)?.dartify()?.toString() ?? 'file';
      final mime = file.getProperty<JSAny?>('type'.toJS)?.dartify()?.toString() ??
          'application/octet-stream';
      final reader = _window.getProperty<JSFunction>('FileReader'.toJS).callAsConstructor<JSObject>();
      reader.setProperty(
        'onload'.toJS,
        ((JSAny? _) {
          cleanup();
          try {
            final res = reader.getProperty<JSArrayBuffer?>('result'.toJS);
            final bytes = res != null ? res.toDart.asUint8List() : Uint8List(0);
            if (!completer.isCompleted) {
              completer.complete((
                name: name,
                mimeType: mime.isEmpty ? 'application/octet-stream' : mime,
                bytes: bytes,
              ));
            }
          } catch (_) {
            if (!completer.isCompleted) completer.complete(null);
          }
        }).toJS,
      );
      reader.setProperty(
        'onerror'.toJS,
        ((JSAny? _) {
          cleanup();
          if (!completer.isCompleted) completer.complete(null);
        }).toJS,
      );
      reader.callMethod<JSAny?>('readAsArrayBuffer'.toJS, file);
    }).toJS;

    final onCancel = ((JSAny? _) {
      cleanup();
      if (!completer.isCompleted) completer.complete(null);
    }).toJS;

    onWindowFocus = ((JSAny? _) {
      // Safari fallback: if user dismissed file picker without firing `cancel`.
      Timer(const Duration(milliseconds: 350), () {
        final files = inputEl?.getProperty<JSObject?>('files'.toJS);
        final len = (files?.getProperty<JSNumber?>('length'.toJS)?.toDartInt) ?? 0;
        if (len <= 0 && !completer.isCompleted) {
          cleanup();
          completer.complete(null);
        }
      });
    }).toJS;

    input.callMethod<JSAny?>('addEventListener'.toJS, 'change'.toJS, onChange);
    input.callMethod<JSAny?>('addEventListener'.toJS, 'cancel'.toJS, onCancel);
    _window.callMethod<JSAny?>('addEventListener'.toJS, 'focus'.toJS, onWindowFocus!);
    input.callMethod<JSAny?>('click'.toJS);
  } catch (_) {
    cleanup();
    if (!completer.isCompleted) completer.complete(null);
  }
  return completer.future;
}

/// Real browser file download for Markdown/JSON exports.
bool downloadWebTextFile(String filename, String content) {
  try {
    final blobCtor = _window.getProperty<JSFunction>('Blob'.toJS);
    final parts = <JSAny>[content.toJS].toJS;
    final opts = JSObject()..setProperty('type'.toJS, 'text/markdown;charset=utf-8'.toJS);
    final blob = blobCtor.callAsConstructor<JSObject>(parts, opts);
    final urlApi = _window.getProperty<JSObject>('URL'.toJS);
    final href = urlApi.callMethod<JSString>('createObjectURL'.toJS, blob);
    final a = _document.callMethod<JSObject>('createElement'.toJS, 'a'.toJS);
    a.setProperty('href'.toJS, href);
    a.setProperty('download'.toJS, filename.toJS);
    a.callMethod<JSAny?>('click'.toJS);
    Timer(const Duration(seconds: 5), () {
      try {
        urlApi.callMethod<JSAny?>('revokeObjectURL'.toJS, href);
      } catch (_) {}
    });
    return true;
  } catch (_) {
    return false;
  }
}

/// Real browser binary download for images, attachments, and source files.
bool downloadWebBytes(
  String filename,
  Uint8List bytes, {
  String mimeType = 'application/octet-stream',
}) {
  if (bytes.isEmpty) return false;
  try {
    final blobCtor = _window.getProperty<JSFunction>('Blob'.toJS);
    final parts = <JSAny>[bytes.toJS].toJS;
    final opts = JSObject()..setProperty('type'.toJS, mimeType.toJS);
    final blob = blobCtor.callAsConstructor<JSObject>(parts, opts);
    final urlApi = _window.getProperty<JSObject>('URL'.toJS);
    final href = urlApi.callMethod<JSString>('createObjectURL'.toJS, blob);
    final a = _document.callMethod<JSObject>('createElement'.toJS, 'a'.toJS);
    a.setProperty('href'.toJS, href);
    a.setProperty('download'.toJS, filename.toJS);
    a.callMethod<JSAny?>('click'.toJS);
    Timer(const Duration(seconds: 5), () {
      try {
        urlApi.callMethod<JSAny?>('revokeObjectURL'.toJS, href);
      } catch (_) {}
    });
    return true;
  } catch (_) {
    return false;
  }
}

/// Fetches remote URL bytes on web via `window.fetch` when CORS permits.
Future<Uint8List?> fetchRemoteBytes(
  String url, {
  int maxBytes = 24 * 1024 * 1024,
  Duration timeout = const Duration(seconds: 15),
}) async {
  try {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) return null;
    final respPromise = _window.callMethod<JSPromise<JSObject>>('fetch'.toJS, uri.toString().toJS);
    final resp = await respPromise.toDart.timeout(timeout);
    final ok = resp.getProperty<JSBoolean?>('ok'.toJS)?.toDart ?? false;
    if (!ok) return null;
    final bufPromise = resp.callMethod<JSPromise<JSArrayBuffer>>('arrayBuffer'.toJS);
    final buf = await bufPromise.toDart.timeout(timeout);
    final bytes = buf.toDart.asUint8List();
    if (bytes.length > maxBytes) return null;
    return bytes;
  } catch (_) {
    return null;
  }
}

JSObject? _webAudioEl;

/// Real browser HTML5 Audio playback for Web Mini-Apps (`AudioPlayer`).
bool webAudioPlay(String source, {double volume = 1.0}) {
  final clean = source.trim();
  if (clean.isEmpty) return false;
  try {
    webAudioStop();
    final audioCtor = _window.getProperty<JSFunction>('Audio'.toJS);
    final el = audioCtor.callAsConstructor<JSObject>(clean.toJS);
    el.setProperty('volume'.toJS, volume.clamp(0.0, 1.0).toJS);
    el.callMethod<JSAny?>('play'.toJS);
    _webAudioEl = el;
    return true;
  } catch (_) {
    return false;
  }
}

bool webAudioPause() {
  final el = _webAudioEl;
  if (el == null) return false;
  try {
    el.callMethod<JSAny?>('pause'.toJS);
    return true;
  } catch (_) {
    return false;
  }
}

bool webAudioResume() {
  final el = _webAudioEl;
  if (el == null) return false;
  try {
    el.callMethod<JSAny?>('play'.toJS);
    return true;
  } catch (_) {
    return false;
  }
}

void webAudioStop() {
  final el = _webAudioEl;
  if (el == null) return;
  _webAudioEl = null;
  try {
    el.callMethod<JSAny?>('pause'.toJS);
    el.setProperty('currentTime'.toJS, 0.toJS);
  } catch (_) {}
}

void webAudioSetVolume(double volume) {
  final el = _webAudioEl;
  if (el == null) return;
  try {
    el.setProperty('volume'.toJS, volume.clamp(0.0, 1.0).toJS);
  } catch (_) {}
}

/// Real browser Web Speech Synthesis (`window.speechSynthesis`) for Web TTS.
bool webSpeakTts(String text) {
  final clean = text.trim();
  if (clean.isEmpty) return false;
  try {
    final synth = _window.getProperty<JSObject?>('speechSynthesis'.toJS);
    final uttCtor = _window.getProperty<JSFunction?>('SpeechSynthesisUtterance'.toJS);
    if (synth == null || uttCtor == null) return false;
    synth.callMethod<JSAny?>('cancel'.toJS);
    final utt = uttCtor.callAsConstructor<JSObject>(clean.toJS);
    synth.callMethod<JSAny?>('speak'.toJS, utt);
    return true;
  } catch (_) {
    return false;
  }
}

void webStopTts() {
  try {
    final synth = _window.getProperty<JSObject?>('speechSynthesis'.toJS);
    synth?.callMethod<JSAny?>('cancel'.toJS);
  } catch (_) {}
}

/// Real browser Geolocation API (`navigator.geolocation.getCurrentPosition`).
Future<Map<String, Object?>> webGetCurrentLocation() {
  final completer = Completer<Map<String, Object?>>();
  try {
    final nav = _window.getProperty<JSObject?>('navigator'.toJS);
    final geo = nav?.getProperty<JSObject?>('geolocation'.toJS);
    if (geo == null) {
      return Future.value(<String, Object?>{
        'available': false,
        'latitude': 0.0,
        'longitude': 0.0,
        'accuracy': 0.0,
        'message': '当前浏览器不支持 Geolocation 定位接口',
      });
    }
    final onSuccess = ((JSObject pos) {
      if (completer.isCompleted) return;
      final coords = pos.getProperty<JSObject?>('coords'.toJS);
      final lat = coords?.getProperty<JSNumber?>('latitude'.toJS)?.toDartDouble ?? 0.0;
      final lng = coords?.getProperty<JSNumber?>('longitude'.toJS)?.toDartDouble ?? 0.0;
      final alt = coords?.getProperty<JSNumber?>('altitude'.toJS)?.toDartDouble ?? 0.0;
      final acc = coords?.getProperty<JSNumber?>('accuracy'.toJS)?.toDartDouble ?? 0.0;
      final spd = coords?.getProperty<JSNumber?>('speed'.toJS)?.toDartDouble ?? 0.0;
      final ts = pos.getProperty<JSNumber?>('timestamp'.toJS)?.toDartInt ??
          DateTime.now().millisecondsSinceEpoch;
      completer.complete(<String, Object?>{
        'available': true,
        'latitude': lat,
        'longitude': lng,
        'altitude': alt,
        'accuracy': acc,
        'speed': spd,
        'timestamp': ts,
      });
    }).toJS;
    final onErr = ((JSObject err) {
      if (completer.isCompleted) return;
      final code = err.getProperty<JSNumber?>('code'.toJS)?.toDartInt ?? 0;
      final msg = err.getProperty<JSAny?>('message'.toJS)?.dartify()?.toString() ?? '浏览器定位失败';
      completer.complete(<String, Object?>{
        'available': false,
        'permissionDenied': code == 1,
        'latitude': 0.0,
        'longitude': 0.0,
        'accuracy': 0.0,
        'message': msg,
      });
    }).toJS;
    final opts = JSObject()
      ..setProperty('enableHighAccuracy'.toJS, false.toJS)
      ..setProperty('timeout'.toJS, 8000.toJS);
    geo.callMethod<JSAny?>('getCurrentPosition'.toJS, onSuccess, onErr, opts);
  } catch (e) {
    if (!completer.isCompleted) {
      completer.complete(<String, Object?>{
        'available': false,
        'latitude': 0.0,
        'longitude': 0.0,
        'accuracy': 0.0,
        'message': e.toString(),
      });
    }
  }
  return completer.future;
}

/// Checks if the Web page URL carries `?scripting=...` or `?import_scripts=...` deep-import link.
String? readBrowserScriptingImportUrl() {
  final direct = readBrowserQueryParam('scripting') ?? readBrowserQueryParam('import_scripts');
  if (direct != null && direct.trim().isNotEmpty) return direct.trim();
  final urls = readBrowserQueryParam('urls');
  if (urls != null && urls.trim().isNotEmpty) {
    return 'scripting://import_scripts?urls=${Uri.encodeQueryComponent(urls.trim())}';
  }
  return null;
}

/// Renders raw HTML inside a real browser `<iframe>` via `srcdoc` on Flutter Web.
Widget buildWebHtmlIframeView({
  required String viewType,
  required String html,
}) {
  if (_registeredViews.add(viewType)) {
    ui_web.platformViewRegistry.registerViewFactory(viewType, (int viewId) {
      final iframe = _document.callMethod<JSObject>('createElement'.toJS, 'iframe'.toJS);
      iframe.setProperty('srcdoc'.toJS, html.toJS);
      iframe.setProperty('sandbox'.toJS, 'allow-scripts allow-same-origin allow-forms allow-popups'.toJS);
      final style = iframe.getProperty<JSObject>('style'.toJS);
      style.setProperty('border'.toJS, '0'.toJS);
      style.setProperty('width'.toJS, '100%'.toJS);
      style.setProperty('height'.toJS, '100%'.toJS);
      style.setProperty('display'.toJS, 'block'.toJS);
      style.setProperty('background'.toJS, 'transparent'.toJS);
      _iframes[viewType] = iframe;
      return iframe;
    });
  } else {
    final iframe = _iframes[viewType];
    iframe?.setProperty('srcdoc'.toJS, html.toJS);
  }
  return HtmlElementView(viewType: viewType);
}
