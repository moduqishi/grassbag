import 'transport_common.dart';
import 'ws_connector_common.dart';

Future<HermesRawWebSocket> connectHermesWebSocket(
  Uri uri, {
  Iterable<String>? protocols,
  Map<String, dynamic>? headers,
  HermesHttpTransport? transport,
  Duration timeout = const Duration(seconds: 15),
}) {
  throw UnsupportedError('WebSocket connector is not available on this platform');
}
