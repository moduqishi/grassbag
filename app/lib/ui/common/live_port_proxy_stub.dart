import 'package:gbridge_client/gbridge_client.dart';

abstract class LivePortLoopbackProxy {
  String get rootUrl;
  int get targetPort;
  Future<void> dispose();
}

Future<LivePortLoopbackProxy?> startLivePortLoopbackProxy({
  required AgentKernelClient client,
  required int targetPort,
  required String inspectorScript,
}) async {
  return null;
}
