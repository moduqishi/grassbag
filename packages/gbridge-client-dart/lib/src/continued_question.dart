import 'models.dart';

/// A late reply is acknowledged only by an explicit, matching receipt.
/// False means the question is no longer eligible, not a transport failure.
void requireContinuedAnswerReceipt(Object? result) {
  if (result == true) return;
  if (result == false) {
    throw const GbridgeException(
      status: 404,
      code: 'interactions/not_found',
      message: '该问题已不再等待回答。',
    );
  }
  throw const GbridgeException(
    status: 502,
    code: 'interactions/unconfirmed',
    message: '主机未确认回答，请先核对问题状态。',
  );
}
