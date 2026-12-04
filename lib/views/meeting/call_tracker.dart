/* license: https://mit-license.org
 *
 *  Multi-device voice call flow: the terminal records of a call must
 *  exist on every device of both accounts, not only on the two devices
 *  owning the call window (protocol.md §3.5/§3.6.3). Every device
 *  receives all signaling (Station fan-out + sync_message), so a
 *  passive tracker can derive the same records the active devices
 *  write: one terminal record per call per device, first-wins.
 */
import 'dart:async';

import 'package:dim_flutter/dim_flutter.dart';

import 'call_recorder.dart';

/// Bystander call tracker: keeps the terminal call records on devices
/// that do not own the call window.
class CallTracker with Logging {
  factory CallTracker() => _instance;
  static final CallTracker _instance = CallTracker._internal();
  CallTracker._internal();

  /// the no-answer derivation fires a bit after the FSM's own 45s
  /// ringing deadline, so the FSM path always wins the race on the
  /// receiver side
  static const Duration _noAnswerDelay = Duration(seconds: 50);

  final Map<ID, _TrackedCall> _calls = {};

  /// 'dial' seen - (re)set the tracked call: the same meeting ID is
  /// reused by same-direction redials, so a newer envelope resets the
  /// state (protocol.md §3.6.3). A no-answer derivation is armed a bit
  /// after the FSM's own ringing deadline, covering the case where the
  /// originating device crashes before any terminal signaling.
  void onDial(VompContent vomp, ID me) {
    ID? meeting = vomp.meeting;
    List<ID>? members = vomp.members;
    if (meeting == null || members == null || members.length < 2) {
      return;
    }
    _calls[meeting] =
        _TrackedCall(founder: members[0], other: members[1], me: me);
    _TrackedCall? call = _find(meeting);
    call?.noAnswerTimer = Timer(_noAnswerDelay, () => _recordNoAnswer(meeting));
  }

  /// late 'dial' seen on a windowless device: same derivation, the
  /// timeout fires from the receipt moment.
  void onLateDial(VompContent vomp, ID me) => onDial(vomp, me);

  /// accept/start seen: the call was answered - withdraw the pending
  /// no-answer derivation of the dial.
  void onAnswerEvidence(ID? meeting) {
    _TrackedCall? call = _find(meeting);
    if (call != null) {
      call.answered = true;
      call.noAnswerTimer?.cancel();
      call.noAnswerTimer = null;
    }
  }

  /// the window's recorder wrote the terminal record of this meeting:
  /// the tracker must not write a second one (first-wins).
  void markRecorded(ID? meeting) {
    _TrackedCall? call = _find(meeting);
    if (call == null) {
      return;
    }
    call.noAnswerTimer?.cancel();
    // drop the entry: its absence latches the same first-wins state, so
    // the map holds only the calls that are still being tracked
    _calls.remove(meeting);
  }

  /// terminal act seen (reject / cancel / busy / bye / failed): write
  /// the record unless the meeting already has one (first-wins).
  /// [own] - the signaling came from my own account (sync path), so the
  /// record renders with the own-side text; otherwise the display
  /// template names the actor ('Call rejected by B.').
  Future<void> onTerminal(String act, VompContent vomp,
      {required bool own}) async {
    _TrackedCall? call = _find(vomp.meeting);
    if (call == null) {
      return; // unknown meeting, or the record exists already
    }
    call.noAnswerTimer?.cancel();
    _calls.remove(vomp.meeting);
    CallRecorder recorder = CallRecorder(peer: call.other, founder: call.founder);
    if (act == VompContent.ACT_FAILED) {
      // role-dependent text: the sender side waited in vain, the
      // receiver side missed the call (signaling.md §9)
      if (own) {
        return await recorder.saveVompReason(VompContent.REASON_NO_ANSWER);
      }
      return await recorder.saveVompReason(VompContent.REASON_MISSED_CALL);
    }
    await recorder.saveVompContent(vomp, sent: own);
  }

  // private

  /// the no-answer derivation: the originating device crashed before any
  /// terminal signaling - keep a terminal record (role-dependent text).
  Future<void> _recordNoAnswer(ID meeting) async {
    _TrackedCall? call = _find(meeting);
    if (call == null || call.answered) {
      return;
    }
    call.noAnswerTimer?.cancel();
    _calls.remove(meeting);
    bool callerSide = call.founder.isSameAs(call.me);
    CallRecorder recorder = CallRecorder(peer: call.other, founder: call.founder);
    await recorder.saveVompReason(callerSide
        ? VompContent.REASON_NO_ANSWER : VompContent.REASON_MISSED_CALL);
  }

  _TrackedCall? _find(ID? meeting) {
    if (meeting == null) return null;
    return _calls[meeting];
  }
}

/// per-meeting facts of a tracked call (protocol.md §3.6.3).
class _TrackedCall {
  _TrackedCall(
      {required this.founder, required this.other, required this.me});

  /// who dialed out (bare ID) - the record's sender
  final ID founder;

  /// the other participant (bare ID) - the record's chat box
  final ID other;

  /// this device's account (for the role-dependent record text)
  final ID me;

  /// the call was answered (accept/start evidence seen)
  bool answered = false;

  /// pending no-answer derivation of the dial
  Timer? noAnswerTimer;
}
