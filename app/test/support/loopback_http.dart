import 'dart:io';

/// A test may own an HTTP fixture on loopback, but it must not probe a LAN
/// address, follow a redirect off-device, or send fixture secrets to a proxy.
class LoopbackHttpOverrides extends HttpOverrides {
  static InternetAddress destination(Uri uri) {
    switch (uri.host) {
      case 'localhost':
      case '127.0.0.1':
        return InternetAddress.loopbackIPv4;
      case '::1':
        return InternetAddress.loopbackIPv6;
      default:
        // Reject before DNS, and never echo a URL, token or cookie.
        throw const SocketException('Only local test fixtures are allowed');
    }
  }

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = (uri, proxyHost, proxyPort) async {
        if (proxyHost != null || proxyPort != null) {
          throw const SocketException('Test HTTP proxy refused');
        }
        return Socket.startConnect(destination(uri), uri.port);
      };
  }
}
