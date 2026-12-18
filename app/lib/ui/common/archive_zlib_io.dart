import 'dart:io';
import 'dart:typed_data';

class _BoundedByteSink implements Sink<List<int>> {
  _BoundedByteSink(this.maxBytes);

  final int maxBytes;
  final BytesBuilder _builder = BytesBuilder(copy: false);
  bool overflowed = false;

  @override
  void add(List<int> data) {
    if (overflowed) return;
    if (_builder.length + data.length > maxBytes) {
      overflowed = true;
      return;
    }
    _builder.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

/// Inflates raw DEFLATE bytes (`method == 8` in ZIP) with a strict output byte cap
/// to protect against zip bombs.
Uint8List? inflateRawBytes(Uint8List data, {int maxBytes = 8 * 1024 * 1024}) {
  if (maxBytes < 0) return null;
  final sink = _BoundedByteSink(maxBytes);
  Sink<List<int>>? conv;
  var closed = false;
  try {
    conv = ZLibDecoder(raw: true).startChunkedConversion(sink);
    const chunkSize = 64 * 1024;
    for (var offset = 0; offset < data.length; offset += chunkSize) {
      final end = (offset + chunkSize < data.length) ? offset + chunkSize : data.length;
      conv.add(Uint8List.sublistView(data, offset, end));
      if (sink.overflowed) return null;
    }
    closed = true;
    conv.close();
    if (sink.overflowed) return null;
    return sink.takeBytes();
  } catch (_) {
    return null;
  } finally {
    if (!closed && conv != null) {
      try {
        conv.close();
      } catch (_) {}
    }
  }
}

/// Decompresses a GZIP stream with a strict output byte cap.
Uint8List? gunzipBytes(Uint8List data, {int maxBytes = 8 * 1024 * 1024}) {
  if (maxBytes < 0) return null;
  final sink = _BoundedByteSink(maxBytes);
  Sink<List<int>>? conv;
  var closed = false;
  try {
    conv = GZipCodec().decoder.startChunkedConversion(sink);
    const chunkSize = 64 * 1024;
    for (var offset = 0; offset < data.length; offset += chunkSize) {
      final end = (offset + chunkSize < data.length) ? offset + chunkSize : data.length;
      conv.add(Uint8List.sublistView(data, offset, end));
      if (sink.overflowed) return null;
    }
    closed = true;
    conv.close();
    if (sink.overflowed) return null;
    return sink.takeBytes();
  } catch (_) {
    return null;
  } finally {
    if (!closed && conv != null) {
      try {
        conv.close();
      } catch (_) {}
    }
  }
}
