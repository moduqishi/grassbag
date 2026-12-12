import 'dart:typed_data';

import 'package:flutter/widgets.dart';

/// Platform stub for non-Web builds (Android / iOS / macOS / VM tests).
bool get supportsWebIframeEmbed => false;

Widget buildWebIframeView({
  required String viewType,
  required String url,
}) {
  return const SizedBox.shrink();
}

void updateWebIframeUrl(String viewType, String url, {bool forceReload = false}) {}

void disposeWebIframe(String viewType) {}

bool openUrlInNewTab(String url) => false;

String? readBrowserQueryParam(String key) => null;

String? readBrowserOrigin() => null;

Future<({String name, String mimeType, Uint8List bytes})?> pickWebFile({
  String accept = '*/*',
}) async =>
    null;

bool downloadWebTextFile(String filename, String content) => false;

bool downloadWebBytes(
  String filename,
  Uint8List bytes, {
  String mimeType = 'application/octet-stream',
}) =>
    false;

Future<Uint8List?> fetchRemoteBytes(
  String url, {
  int maxBytes = 24 * 1024 * 1024,
  Duration timeout = const Duration(seconds: 15),
}) async =>
    null;

bool webAudioPlay(String source, {double volume = 1.0}) => false;
bool webAudioPause() => false;
bool webAudioResume() => false;
void webAudioStop() {}
void webAudioSetVolume(double volume) {}
bool webSpeakTts(String text) => false;
void webStopTts() {}
Future<Map<String, Object?>> webGetCurrentLocation() async => const <String, Object?>{
      'available': false,
      'latitude': 0.0,
      'longitude': 0.0,
      'accuracy': 0.0,
    };
String? readBrowserScriptingImportUrl() => null;
Widget buildWebHtmlIframeView({required String viewType, required String html}) =>
    const SizedBox.shrink();
