import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class _ZlibOutputLimitExceeded implements Exception {
  const _ZlibOutputLimitExceeded();
}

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
      throw const _ZlibOutputLimitExceeded();
    }
    _builder.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _builder.takeBytes();
}

Uint8List _runBoundedZlibConverter(
  Converter<List<int>, List<int>> converter,
  Uint8List data, {
  required int maxOutputBytes,
  required String opName,
}) {
  if (maxOutputBytes < 0) {
    throw RangeError('$opName: invalid maxOutputBytes ($maxOutputBytes)');
  }
  final sink = _BoundedByteSink(maxOutputBytes);
  Sink<List<int>>? conv;
  var closed = false;
  try {
    conv = converter.startChunkedConversion(sink);
    const chunkSize = 16 * 1024;
    for (var offset = 0; offset < data.length; offset += chunkSize) {
      final end = (offset + chunkSize < data.length) ? offset + chunkSize : data.length;
      conv.add(Uint8List.sublistView(data, offset, end));
      if (sink.overflowed) {
        throw RangeError(
          '$opName: output length exceeds maximum buffer limit ($maxOutputBytes bytes)',
        );
      }
    }
    closed = true;
    conv.close();
    if (sink.overflowed) {
      throw RangeError(
        '$opName: output length exceeds maximum buffer limit ($maxOutputBytes bytes)',
      );
    }
    return sink.takeBytes();
  } on _ZlibOutputLimitExceeded {
    throw RangeError(
      '$opName: output length exceeds maximum buffer limit ($maxOutputBytes bytes)',
    );
  } finally {
    if (!closed && conv != null) {
      try {
        conv.close();
      } catch (_) {}
    }
  }
}

Uint8List scriptingGzipSync(Uint8List data, {required int maxOutputBytes}) {
  return _runBoundedZlibConverter(
    GZipCodec().encoder,
    data,
    maxOutputBytes: maxOutputBytes,
    opName: 'zlib.gzipSync',
  );
}

Uint8List scriptingGunzipSync(Uint8List data, {required int maxOutputBytes}) {
  if (data.isEmpty) {
    throw const FormatException('zlib.gunzipSync: unexpected end of gzip stream');
  }
  return _runBoundedZlibConverter(
    GZipCodec().decoder,
    data,
    maxOutputBytes: maxOutputBytes,
    opName: 'zlib.gunzipSync',
  );
}

Uint8List scriptingDeflateSync(Uint8List data, {required int maxOutputBytes}) {
  return _runBoundedZlibConverter(
    ZLibCodec().encoder,
    data,
    maxOutputBytes: maxOutputBytes,
    opName: 'zlib.deflateSync',
  );
}

Uint8List scriptingInflateSync(Uint8List data, {required int maxOutputBytes}) {
  if (data.isEmpty) {
    throw const FormatException('zlib.inflateSync: unexpected end of zlib stream');
  }
  return _runBoundedZlibConverter(
    ZLibCodec().decoder,
    data,
    maxOutputBytes: maxOutputBytes,
    opName: 'zlib.inflateSync',
  );
}
