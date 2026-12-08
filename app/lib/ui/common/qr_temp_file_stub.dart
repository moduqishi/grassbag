import 'dart:typed_data';

Future<String?> writeTempQrImageFile(Uint8List bytes, String fileName) async => null;

Future<void> deleteTempQrImageFile(String? path) async {}

Future<({String dirPath, String htmlPath})?> writeTempPreviewMediaBundle({
  required Uint8List bytes,
  required String fileName,
  required String mimeType,
  required bool isVideo,
  required bool isDark,
  required String escapedTitle,
}) async =>
    null;

Future<void> deleteTempPreviewMediaDir(String? dirPath) async {}
