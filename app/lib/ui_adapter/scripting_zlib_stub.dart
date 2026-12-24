import 'dart:typed_data';

Uint8List scriptingGzipSync(Uint8List data, {required int maxOutputBytes}) {
  throw UnsupportedError('node:zlib gzipSync is not supported on this platform');
}

Uint8List scriptingGunzipSync(Uint8List data, {required int maxOutputBytes}) {
  throw UnsupportedError('node:zlib gunzipSync is not supported on this platform');
}

Uint8List scriptingDeflateSync(Uint8List data, {required int maxOutputBytes}) {
  throw UnsupportedError('node:zlib deflateSync is not supported on this platform');
}

Uint8List scriptingInflateSync(Uint8List data, {required int maxOutputBytes}) {
  throw UnsupportedError('node:zlib inflateSync is not supported on this platform');
}
