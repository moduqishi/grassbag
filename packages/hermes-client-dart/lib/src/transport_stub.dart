import 'models.dart';
import 'transport_common.dart';

/// Fallback factory when neither `dart:io` nor `dart:js_interop` is available.
HermesHttpTransport createHermesHttpTransport(
  HermesEndpoint endpoint, {
  Duration timeout = const Duration(seconds: 25),
  HermesEtagCache? etagCache,
}) {
  throw UnsupportedError(
    'HermesHttpTransport requires dart:io or dart:js_interop.',
  );
}
