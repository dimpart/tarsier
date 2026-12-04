import 'package:dim_flutter/dim_flutter.dart';

/// Call record writer: synthesizes the chat records of a voice call.
///
/// Every record belongs to the call's founder ([founder]), so both
/// sides see the same attribution: on the founder's device it shows as
/// an outgoing message, on the peer's as incoming (A dialed, B rejected
/// => 'Call rejected by B.' is A's message on both sides).
class CallRecorder with Logging {
  CallRecorder({required this.peer, required this.founder});

  /// chat box of the call (bare user ID)
  final ID peer;

  /// who dialed out: the meeting's founder (the meeting ID is derived
  /// from the founder's meta) - the records' sender. Tracked from the
  /// call direction, NOT queryable via getFounder(): a Polylogue keeps
  /// no bulletin, unlike a registered group.
  final ID founder;

  /// plain-text record: machine-driven endings (REASON_* keys, the
  /// language packs translate them at display time)
  Future<void> saveVompReason(String text) {
    return _write(CallRecordContent.fromText(text: text));
  }

  /// Writes the chat record of a vomp signaling: the text follows the
  /// act, attributed to the call's founder. [sent] - whether the
  /// signaling is the local user's action (otherwise it's the peer's:
  /// the display template names the actor, 'Call rejected by B.').
  Future<void> saveVompContent(VompContent vomp, {required bool sent}) async {
    switch (vomp.action) {
      case VompContent.ACT_CANCEL:
        if (sent) {
          return saveVompReason(VompContent.REASON_CALL_CANCELLED);
        }
        return _saveWithTemplate(
            VompContent.REASON_CALL_CANCELLED, VompContent.TEMPLATE_CANCELLED_BY);
      case VompContent.ACT_REJECT:
        if (sent) {
          return saveVompReason(VompContent.REASON_CALL_REJECTED);
        }
        return _saveWithTemplate(
            VompContent.REASON_CALL_REJECTED, VompContent.TEMPLATE_REJECTED_BY);
      case VompContent.ACT_BUSY:
        if (sent) {
          return saveVompReason(VompContent.REASON_BUSY);
        }
        return _saveWithTemplate(
            VompContent.REASON_BUSY, VompContent.TEMPLATE_BUSY);
      case VompContent.ACT_BYE:
        // neutral: the sender-measured duration reads the same on both sides
        return _saveWithTemplate(
            VompContent.REASON_CALL_ENDED, VompContent.TEMPLATE_CALL_ENDED, {
          'duration': _formatDuration(vomp.duration)
        });
        // return saveVompReason('Call ended (${_formatDuration(vomp.duration)}).');
      default:
        // dial/accept/start/update drive the UI only, no chat record
        assert(false, 'no chat record for: ${vomp.action}');
        return;
    }
  }

  /// far-side action: the display template names the actor
  Future<void> _saveWithTemplate(String text, String template, [Map? replacements]) {
    CallRecordContent body = CallRecordContent.fromText(text: text);
    body['template'] = template;
    body['replacements'] = replacements ?? {'did': peer.toString()};
    return _write(body);
  }

  Future<bool> _write(Content body) async {
    GlobalVariable shared = GlobalVariable();
    User? me = await shared.facebook.currentUser;
    if (me == null) {
      logError('failed to get current user');
      return false;
    }
    ID receiver = founder.isSameAs(me.identifier) ? peer : me.identifier;
    final head = Envelope.create(sender: founder, receiver: receiver);
    final iMsg = InstantMessage.create(head, body);
    Amanuensis clerk = Amanuensis();
    return await clerk.saveInstantMessage(iMsg);
  }

}

/// format talk seconds: '45s' / '1m 3s' / '1h 2m'
String _formatDuration(double? seconds) {
  if (seconds == null) {
    return '?';
  }
  final total = seconds.round();
  if (total < 60) {
    return '${total}s';
  }
  final minutes = total ~/ 60;
  if (minutes < 60) {
    final sec = total % 60;
    return sec == 0 ? '${minutes}m' : '${minutes}m ${sec}s';
  }
  final hours = minutes ~/ 60;
  final min = minutes % 60;
  return min == 0 ? '${hours}h' : '${hours}h ${min}m';
}
