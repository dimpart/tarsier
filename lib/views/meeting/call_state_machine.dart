import 'dart:async';

import 'package:dim_flutter/dim_flutter.dart';
import 'package:dim_flutter/fsm.dart';

///  Call states
///  ~~~~~~~~~~
///
///      +--------+  dial    +----------+  accept  +------------+
///      |  idle  | -------> | inviting | -------->| connecting |
///      +--------+          +----------+          +------------+
///        A  A                 |   ^                  |   ^
///        :  : invite          :   : answer          :   : recovered
///        :  :                 V   V                  V   :
///        :  :             +----------+        +--------------+
///        :  :.............| waiting  |        | reconnecting |
///        :                +----------+        +--------------+
///        :                    |     :            |     :
///        V                    V     :...         V     :
///    +--------------------------------------------------+   1s
///    |                      ended                       | ------> idle
///    +--------------------------------------------------+
///
///  Every transient state carries an expiry transition as the last
///  resort, so the machine can never be stuck:
///    inviting/waiting -> ended (45s), connecting -> ended (10s),
///    reconnecting -> ended (36s), ended -> idle (1s).
///
///  The transitions are evaluated by polling conditions on every tick
///  (~100ms) instead of one-shot events: the conditions are backed by
///  persistent facts ([lastReceived], [dataPlaneReady], latched
///  request flags), so a lost callback can never wedge the machine.
enum CallStateOrder {
  idle,          // 0 - default: no call
  inviting,      // 1 - dialing out, waiting for the peer to accept
  waiting,       // 2 - got an invitation, waiting for the local answer
  connecting,    // 3 - accepted, establishing the data plane
  connected,     // 4 - talking
  reconnecting,  // 5 - peer silent, waiting for recovery
  ended,         // 6 - call over, lingering before dismiss
}

///  Deadlines for the transient states (protocol.md section 3.4)
class CallTimeouts {
  /// Single source of truth: the record renderer derives the
  /// no-answer / missed-call text from the same constant.
  static const Duration ringing = CallCommand.ringingTimeout;

  /// Aligned with the SIP Timer B (32s): must stay within the magpie
  /// handshake budget (handshake_retry_limit x handshake_interval),
  /// see MagpieClient's config overrides.
  static const Duration connecting = Duration(seconds: 32);
  static const Duration silent = Duration(seconds: 3);

  /// The last re-dial round of the bridge revival ladder fires 31s after
  /// the link went suspect (gates 7/7/14 stacked on the burst), and the
  /// handshake plus the port-info push take about a second more - 36s is
  /// the smallest window that still covers that round. Longer buys nothing:
  /// a datagram arrives within a second once the path is back.
  ///
  /// Measured from the entry into 'reconnecting' (not from the last media
  /// packet) and extended by every 'update' crossing either way, capped at
  /// twice this value - see CallStateMachine.lostDeadline.
  static const Duration lost = Duration(seconds: 36);
  static const Duration linger = Duration(seconds: 1);
}

///  Internal markers for the machine-driven endings. These are not
///  wire values: the no-answer / missed-call / connect-failed records
///  render from the dial/start timeouts at display time, only the
///  dropped connection broadcasts a signaling ('dropped').
abstract class CallEndReason {
  static const String noAnswer = 'no-answer';
  static const String missedCall = 'missed-call';
  static const String connectFailed = 'connect-failed';
  static const String connectLost = 'connect-lost';
}

typedef CallTransitionEval = bool Function(CallStateMachine ctx, DateTime now);

///  Transition: jumps to the target state when [eval] says so
class CallTransition extends BaseTransition<CallStateMachine> {
  CallTransition(CallStateOrder target, this.eval)
      : super(target.index);

  final CallTransitionEval eval;

  @override
  bool evaluate(CallStateMachine ctx, DateTime now) => eval(ctx, now);
}

///  Call state: remembers when it was entered (drives the expiry checks)
class CallFsmState extends BaseState<CallStateMachine, CallTransition> {
  CallFsmState(CallStateOrder order) : super(order.index) {
    name = order.name;
  }

  late final String name;
  DateTime? _enterTime;

  DateTime? get enterTime => _enterTime;

  @override
  String toString() => name;

  @override
  Future<void> onEnter(State<CallStateMachine, CallTransition>? previous,
      CallStateMachine ctx, DateTime now) async {
    _enterTime = now;
    ctx.onStateEntered(this, now);
  }

  @override
  Future<void> onExit(State<CallStateMachine, CallTransition>? next,
      CallStateMachine ctx, DateTime now) async {
    _enterTime = null;
  }

  @override
  Future<void> onPause(CallStateMachine ctx, DateTime now) async {}

  @override
  Future<void> onResume(CallStateMachine ctx, DateTime now) async {}
}

///  State builder: wires the transitions of each state.
///  Order within a state matters - the first satisfied transition wins,
///  so the terminal ones (hang-up/lost) are checked before recovery.
class CallStateBuilder {

  CallFsmState idle() {
    CallFsmState state = CallFsmState(CallStateOrder.idle);
    // idle -> inviting: the user dialed a peer
    state.addTransition(CallTransition(CallStateOrder.inviting, (ctx, now) {
      return ctx.dialRequested;
    }));
    // idle -> waiting: an invitation came in
    state.addTransition(CallTransition(CallStateOrder.waiting, (ctx, now) {
      return ctx.invitationReceived;
    }));
    return state;
  }

  CallFsmState inviting() {
    CallFsmState state = CallFsmState(CallStateOrder.inviting);
    // inviting -> connecting: the peer accepted
    state.addTransition(CallTransition(CallStateOrder.connecting, (ctx, now) {
      return ctx.accepted;
    }));
    // inviting -> ended: the peer rejected / canceled / is busy / 'failed'
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.peerBye;
    }));
    // inviting -> ended: the same-account glare lost (my own 'start')
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.standDown;
    }));
    // inviting -> ended: the user canceled
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.hangupRequested;
    }));
    // inviting -> ended: nobody answered (caller record)
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      DateTime? t = ctx.dialTime;
      if (t != null && now.difference(t) >= CallTimeouts.ringing) {
        ctx.endReason = CallEndReason.noAnswer;
        return true;
      }
      return false;
    }));
    return state;
  }

  CallFsmState waiting() {
    CallFsmState state = CallFsmState(CallStateOrder.waiting);
    // waiting -> connecting: the local user accepted
    state.addTransition(CallTransition(CallStateOrder.connecting, (ctx, now) {
      return ctx.accepted;
    }));
    // waiting -> ended: the call was answered on another device of mine
    // (own accept/start), or the peer's 'start' arrived while this device
    // never accepted (multi-device fallback, fsm.md section 4 #7b)
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.standDown;
    }));
    // waiting -> ended: the peer canceled
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.peerBye;
    }));
    // waiting -> ended: the local user rejected
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.hangupRequested;
    }));
    // waiting -> ended: nobody answered (callee record)
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      DateTime? t = ctx.dialTime;
      if (t != null && now.difference(t) >= CallTimeouts.ringing) {
        ctx.endReason = CallEndReason.missedCall;
        return true;
      }
      return false;
    }));
    return state;
  }

  CallFsmState connecting() {
    CallFsmState state = CallFsmState(CallStateOrder.connecting);
    // connecting -> connected: the data plane is established
    state.addTransition(CallTransition(CallStateOrder.connected, (ctx, now) {
      return ctx.dataPlaneReady;
    }));
    // connecting -> ended: the user gave up
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.hangupRequested;
    }));
    // connecting -> ended: the peer hung up (e.g. it canceled while my
    // engine was still coming up - no local record, the signaling layer
    // synthesizes the symmetric text)
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.peerBye;
    }));
    // connecting -> ended: the data plane never came up
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      if (_isExpired(ctx.currentState, now, CallTimeouts.connecting)) {
        ctx.endReason = CallEndReason.connectFailed;
        return true;
      }
      return false;
    }));
    return state;
  }

  CallFsmState connected() {
    CallFsmState state = CallFsmState(CallStateOrder.connected);
    // connected -> ended: the user hung up
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.hangupRequested;
    }));
    // connected -> ended: the peer hung up
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.peerBye;
    }));
    // connected -> reconnecting: no media, no keepalive for a while
    state.addTransition(CallTransition(CallStateOrder.reconnecting, (ctx, now) {
      return ctx.silence(now) >= CallTimeouts.silent;
    }));
    return state;
  }

  CallFsmState reconnecting() {
    CallFsmState state = CallFsmState(CallStateOrder.reconnecting);
    // reconnecting -> ended: the user hung up
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.hangupRequested;
    }));
    // reconnecting -> ended: the peer hung up while silent
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      return ctx.peerBye;
    }));
    // reconnecting -> ended: the peer is gone for good (see lostDeadline:
    // an 'update' crossing either way buys another window for the media)
    state.addTransition(CallTransition(CallStateOrder.ended, (ctx, now) {
      DateTime? deadline = ctx.lostDeadline;
      if (deadline != null && !now.isBefore(deadline)) {
        ctx.endReason = CallEndReason.connectLost;
        return true;
      }
      return false;
    }));
    // reconnecting -> connected: the traffic resumed (poll the condition
    // directly - a lost 'resumed' event can never wedge the machine)
    state.addTransition(CallTransition(CallStateOrder.connected, (ctx, now) {
      return ctx.silence(now) < CallTimeouts.silent;
    }));
    return state;
  }

  CallFsmState ended() {
    CallFsmState state = CallFsmState(CallStateOrder.ended);
    // ended -> idle: lingered long enough, dismiss the window
    state.addTransition(CallTransition(CallStateOrder.idle, (ctx, now) {
      return _isExpired(ctx.currentState, now, CallTimeouts.linger);
    }));
    return state;
  }

  static bool _isExpired(CallFsmState? state, DateTime now, Duration timeout) {
    DateTime? t = state?.enterTime;
    return t != null && now.difference(t) >= timeout;
  }

}

///  Call state machine
///  ~~~~~~~~~~~~~~~~~~
///
///  Poll-based FSM on top of the stargate AutoMachine: the metronome
///  ticks every ~100ms and evaluates the transitions of the current
///  state; the controller feeds the machine with facts and mirrors the
///  state changes to the UI (see the MachineDelegate below).
///
///  Fact sources:
///    * request methods   - latched one-shot flags, consumed when the
///                          target state is entered;
///    * [lastReceived]    - refreshed by the engine on EVERY inbound
///                          packet (media or keepalive), it drives the
///                          connected/reconnecting/ended conditions;
///    * [dataPlaneReady]  - whether the pipelines to the peer are up.
class CallStateMachine extends AutoMachine<CallStateMachine, CallTransition, CallFsmState>
    implements MachineContext {

  CallStateMachine() {
    CallStateBuilder builder = CallStateBuilder();
    addState(builder.idle());
    addState(builder.inviting());
    addState(builder.waiting());
    addState(builder.connecting());
    addState(builder.connected());
    addState(builder.reconnecting());
    addState(builder.ended());
  }

  // ---- persistent facts (kept up to date by the controller/engine) ----

  /// refreshed by the engine on every inbound packet from the peer;
  /// also (re-)armed when the engine starts
  DateTime? lastReceived;

  /// the last 'update' signaling sent or received in this call: the peer's
  /// port info moved, so the media path is being re-negotiated. It drives
  /// the reconnect window only (see [lostDeadline]), never [silence].
  DateTime? lastUpdate;

  /// whether the data plane pipelines to the peer are up
  bool dataPlaneReady = false;

  /// when the invitation was sent (caller) or received (callee)
  DateTime? dialTime;

  /// why the call ended by a machine-synthesized judgment (one of the
  /// [CallCommand.REASON_*] keys, translated at display time) - read by
  /// the controller when the 'ended' state is entered; user-action
  /// endings keep it null (their records are written by the bridge code)
  String? endReason;

  // ---- latched one-shot requests ----

  bool _dialRequested = false;
  DateTime? _invitationAt;    // dial envelope time carried by the invitation
  bool _accepted = false;
  bool _hangupRequested = false;
  bool _peerBye = false;
  bool _standDown = false;

  // ---- read-only views for the transition evaluators ----

  bool get dialRequested => _dialRequested;
  bool get invitationReceived => _invitationAt != null;
  bool get accepted => _accepted;
  bool get hangupRequested => _hangupRequested;
  bool get peerBye => _peerBye;
  bool get standDown => _standDown;

  // ---- requests (called by the controller) ----

  void requestDial() {
    _dialRequested = true;
    lastReceived ??= DateTime.now();
    _fire();
  }

  /// [dialTime] - when the dial envelope was sent (it drives the 45s
  /// ringing deadline, not the local receive time)
  void invitationArrived(DateTime? dialTime) {
    _invitationAt = dialTime;
    lastReceived ??= DateTime.now();
    _fire();
  }

  /// the peer accepted (caller view) / the local user answered (callee view)
  void requestAccept() {
    _accepted = true;
    _fire();
  }

  /// the caller's 'start' command arrived (the callee may still be waiting)
  /// - the FSM transition is gone (multi-device: a start on an unaccepted
  /// device means the call was answered elsewhere, see requestStandDown),
  /// the controller injects the engine key in connecting directly.

  /// the local user hangs up / rejects / cancels - the record is saved by
  /// the initiating bridge code, endReason stays null
  void requestHangup() {
    _hangupRequested = true;
    _fire();
  }

  /// the peer rejected / canceled / is busy / hung up (no local record)
  void peerByeArrived() {
    _peerBye = true;
    _fire();
  }

  /// another device of my account answered (own accept/start), the
  /// same-account glare lost, or the peer's 'start' arrived while this
  /// device never accepted - my window closes silently (no record)
  void requestStandDown() {
    _standDown = true;
    _fire();
  }

  /// silence duration since the last packet from the peer
  Duration silence(DateTime now) {
    DateTime? last = lastReceived;
    if (last == null) {
      return Duration.zero;
    }
    return now.difference(last);
  }

  /// Reconnect failure deadline, or null when the machine is not in
  /// 'reconnecting':
  ///
  ///     max(entered reconnecting, lastUpdate) + lost
  ///     capped at entered reconnecting + lost * 2
  ///
  /// The base gives the media path at least [CallTimeouts.lost] from the
  /// moment the link went silent; an 'update' crossing either way (mine
  /// pushed after the DIMP session recovered, or the peer's pushed after
  /// its own) proves the signaling path is back and buys another window.
  /// The cap keeps a re-dial loop that keeps re-pushing 'update' from
  /// holding the window open forever.
  DateTime? get lostDeadline {
    CallFsmState? state = currentState;
    if (state == null || state.index != CallStateOrder.reconnecting.index) {
      return null;
    }
    DateTime? entered = state.enterTime;
    if (entered == null) {
      return null;
    }
    DateTime base = entered;
    DateTime? update = lastUpdate;
    if (update != null && update.isAfter(base)) {
      base = update;
    }
    DateTime deadline = base.add(CallTimeouts.lost);
    DateTime cap = entered.add(CallTimeouts.lost * 2);
    return deadline.isAfter(cap) ? cap : deadline;
  }

  /// reset the latched facts when the machine is back home
  void onStateEntered(CallFsmState state, DateTime now) {
    int index = state.index;
    if (index == CallStateOrder.inviting.index) {
      _dialRequested = false;
      dialTime = now;
    } else if (index == CallStateOrder.waiting.index) {
      // the ringing deadline counts from the dial envelope time
      dialTime = _invitationAt ?? now;
      _invitationAt = null;
    } else if (index == CallStateOrder.connecting.index) {
      _accepted = false;
      // NOTE: lastReceived is NOT armed here - the engine (and with it
      // the first packets) starts later on the callee side; the bridge
      // re-arms it when starting the engine
    } else if (index == CallStateOrder.connected.index) {
      // wipe stale latches: signaling acts arriving during connecting
      // (reject/cancel/busy/bye/failed) are ignored by the current
      // implementation and must not fire right after the connection is
      // established
      _accepted = false;
      _peerBye = false;
    } else if (index == CallStateOrder.idle.index) {
      // back home - clear everything for the next call
      _dialRequested = false;
      _invitationAt = null;
      _accepted = false;
      _hangupRequested = false;
      _peerBye = false;
      _standDown = false;
      dialTime = null;
      endReason = null;
      dataPlaneReady = false;
      lastReceived = null;
      lastUpdate = null;
    }
  }

  /// evaluate immediately - user actions must not wait for the metronome
  void _fire() {
    unawaited(tick(DateTime.now(), Duration.zero));
  }

  /// all ticks are serialized: a user-action tick waits for the
  /// in-flight metronome tick (and vice versa) - none is dropped, so
  /// every latched fact gets exactly one evaluation
  Future<void> _ticking = Future.value();

  @override
  Future<void> tick(DateTime now, Duration elapsed) {
    _ticking = _ticking.then((_) async {
      await super.tick(now, elapsed);
    });
    return _ticking;
  }

  String get stateName => currentState?.name ?? 'none';

  @override
  CallStateMachine get context => this;

}
