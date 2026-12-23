import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:math';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';

import 'package:dim_flutter/dim_flutter.dart';
import 'package:dim_flutter/fsm.dart';
import 'package:dim_flutter/lnc.dart' as lnc;

import 'call_engine.dart';
import 'call_page.dart';
import 'call_ringer.dart';
import 'call_state_machine.dart';


/// Calling states:
///
/// 1. inviting      - dial out, waiting for the peer to accept
/// 2. waiting       - got an invitation, waiting for answering
/// 3. connecting    - accepted, trying to establish connection
/// 4. connected     - connection OK, talking
/// 5. reconnecting  - network broken, trying to reconnect
/// 6. ended         - call over, stay 1 second before auto close
enum CallState { idle, inviting, waiting, connecting, connected, reconnecting, ended }


/// Singleton controller of the voice call window.
///
/// Only one instance of the window is allowed at the same time: while
/// the current window is not closed (i.e. while a meeting ID exists),
/// new popup requests are ignored. The window cannot be closed by swipe
/// gestures nor back button; it closes itself 1 second after entering
/// the 'ended' state, which can only be triggered by the cancel /
/// reject / hang-up buttons.
///
/// The states are driven by two notifications:
/// * kMeetingDialClicked - the user dials a peer from the chat box;
/// * kVompCommandArrived - inbound VoMP signaling (dial/accept/start/
///   reject/cancel/bye/busy/failed), transitions guarded by the current
///   state and the meeting ID (fsm.md §4). Multi-device: the signaling
///   from my own other terminals (sync path) never drives the state, it
///   only closes phantom windows and feeds the tracker (protocol.md
///   §3.6.2).
class CallController extends ChangeNotifier
    with Logging
    implements lnc.Observer, MachineDelegate<CallStateMachine, CallTransition, CallFsmState> {
  factory CallController() => _instance;
  static final CallController _instance = CallController._internal();
  CallController._internal() {
    var nc = lnc.NotificationCenter();
    nc.addObserver(this, NotificationNames.kMeetingDialClicked);
    nc.addObserver(this, NotificationNames.kVompCommandArrived);
    // the DIMP session state: a port-info push dropped during an outage
    // is rebuilt and sent again once the session is running
    nc.addObserver(this, NotificationNames.kServerStateChanged);
    // the machine runs for the whole app lifetime: 'idle' is its home
    _machine.delegate = this;
    unawaited(_machine.start());
  }

  @override
  void dispose() {
    var nc = lnc.NotificationCenter();
    nc.removeObserver(this, NotificationNames.kVompCommandArrived);
    nc.removeObserver(this, NotificationNames.kMeetingDialClicked);
    nc.removeObserver(this, NotificationNames.kServerStateChanged);
    super.dispose();
  }

  /// Ringing timeout: 45 seconds without accept/reject -> the call ends
  /// with a local terminal record; the caller side also broadcasts
  /// 'failed'(no-answer) (vomp/protocol.md §3.3, signaling.md §9). Also
  /// filters the late dials.
  static const Duration _ringingTimeout = Duration(seconds: 45);

  /// the state authority: all transitions live in the machine, the
  /// controller mirrors the current state for the UI (see the delegate
  /// hooks at the bottom)
  final CallStateMachine _machine = CallStateMachine();

  /// read-only access for the demos / tests that drive the call facts
  /// (e.g. simulating the peer's traffic to keep the silence clock fresh)
  CallStateMachine get machine => _machine;

  CallState _state = CallState.idle;
  CallState get state => _state;

  /// 1s magpie keepAlive pacer while connecting (driven by the delegate)
  Timer? _boost;

  /// current meeting ID: non-null while the window is showing. It also
  /// gates the inbound signaling - commands of other meetings are ignored.
  ID? _meeting;
  ID? get meeting => _meeting;

  /// Meeting serial number: the 'sn' of the dial signaling (recorded by
  /// the caller when dialing out, by the callee when the dial arrives).
  /// Every following signaling of this meeting overrides its 'sn' with
  /// this value, so DIMP treats them as updates of one message and the
  /// chat box keeps only the latest record visible (one call, one record).
  int? _msn;

  /// Meeting members (founder first, snapshotted from the dial's
  /// 'members'): every signaling of this meeting carries them
  /// (protocol.md §3.5), and the record is attributed to the founder
  /// (members[0]) at render time.
  List<ID>? _members;

  /// the dressed sender of the inbound dial ('name@address/terminal'):
  /// the accept signaling is addressed back to this device, so only the
  /// answering caller device enters the start flow (protocol.md §3.6.4)
  ID? _replyTo;

  /// the caller's port info parsed from the inbound dial: the peer
  /// pipelines are built when the start command arrives (start-driven,
  /// protocol.md §3.4)
  List<BridgeEntry> _dialBridges = const [];
  List<SocketEntry> _dialSockets = const [];

  ID? _peer;
  ID? get peer => _peer;

  /// meeting key (32 bytes, generated by the caller on accept) and my
  /// senderId in the media nonces: 1 = founder (the caller), 2 = receiver
  Uint8List? _meetingKey;
  int _localId = 0;

  /// sync latch against double taps on the call button: the dial flow
  /// awaits several times before the meeting is armed
  bool _dialing = false;

  /// my port info could not be pushed: the VoMP signaling is a Command,
  /// and the messenger DROPS commands (never queues them) while the DIMP
  /// session is not ready - the update sent during an outage is lost. The
  /// latch makes the controller rebuild it from the current snapshot and
  /// send it again once the session reaches 'running'.
  bool _portInfoPending = false;

  /// Recovery watchdog: while the FSM sits in 'reconnecting' it prints a
  /// status line (bid/address/frame counters) every [_recoverInterval] and
  /// re-pushes my port info every third tick. The re-push is the point: the
  /// 'update' is a Command, so the DIMP session DROPS it (never queues)
  /// while it reconnects - and the peer cannot send me a single packet until
  /// it knows my new bid. One lost signaling must not cost the whole call.
  Timer? _recoverTimer;
  int _recoverTicks = 0;
  static const _recoverInterval = Duration(seconds: 2);

  DateTime? _talkSince;

  /// audio params proposed by the dial (the caller's capability probe
  /// result, signaling.md section 1)
  Map? _proposedMedia;

  /// audio params confirmed by the accept: the dial proposal intersected
  /// with the local capability (signaling.md section 2)
  Map? _confirmedMedia;

  CallEngine? _engine;

  /// ringtone + vibration while the call window waits for the local answer
  final CallRinger _ringer = CallRinger();

  /// Recent downlink loss rate in [0..1] from the running engine, if any
  double get lossRate => _engine?.lossRate ?? 0;

  /// Uplink loss rate in [0..1] as the peer reports it; null = no report
  /// received yet
  double? get uplinkLoss => _engine?.uplinkLoss;

  /// my own mute switch: survives engine restarts, applied to the next
  /// engine as soon as it starts
  bool _muted = false;
  bool get muted => _muted;

  /// UI switch: mute my own mic - the engine drops to 1Hz keepalives so
  /// the peer's watchdog stays fed (silence would mean 'offline').
  void setMuted(bool muted) {
    _muted = muted;
    _engine?.setMuted(muted);
    notifyListeners();
  }

  /// my own DUO switch: survives engine restarts, applied to the next
  /// engine as soon as it starts. Auto mode drives it from the uplink
  /// loss: DUO at 15%, SOLO at 1% (DUO squares the independent loss,
  /// and 1% <= 15%^2, so the two thresholds cannot oscillate); a manual
  /// tap pins the mode for the rest of the call.
  bool _duplicate = false;
  bool get duplicate => _duplicate;
  bool _duoAuto = true;
  static const double _duoEnterLoss = 0.15;
  static const double _duoExitLoss = 0.01;

  /// UI switch: send every media packet twice (the peer's waiting room
  /// dedupes the copies - double uplink bandwidth for a squared arrival
  /// rate)
  void setDuplicate(bool on) {
    _duoAuto = false;
    _applyDuplicate(on);
  }

  void _applyDuplicate(bool on) {
    _duplicate = on;
    _engine?.setDuplicate(on);
    notifyListeners();
  }

  /// Auto DUO/SOLO switch on the peer-reported uplink loss.
  void _onUplinkLoss(double loss) {
    if (!_duoAuto) {
      return;
    }
    if (!_duplicate && loss >= _duoEnterLoss) {
      logInfo('[call] auto DUO: uplink loss ${(loss * 100).round()}%');
      _applyDuplicate(true);
    } else if (_duplicate && loss <= _duoExitLoss) {
      logInfo('[call] auto SOLO: uplink loss ${(loss * 100).round()}%');
      _applyDuplicate(false);
    }
  }

  /// loudspeaker vs earpiece (device routing)
  bool _speakerOn = false;
  bool get speakerOn => _speakerOn;

  /// UI switch: route the call audio to the loudspeaker (false = the
  /// earpiece, the default for voice chat).
  void setSpeakerOn(bool on) {
    _speakerOn = on;
    notifyListeners();
    unawaited(_applyAudioRoute());
  }

  /// Speaker/earpiece routing: the call session is configured once per
  /// call (voice-chat profile - the output goes to the earpiece unless
  /// the speaker switch overrides it). iOS uses the AVAudioSession
  /// output-port override; Android the communication-device selection
  /// (the playback track carries USAGE_VOICE_COMMUNICATION - local
  /// patch to the flutter_pcm_sound copy in the pub cache).
  Future<void> _applyAudioRoute() async {
    try {
      if (Platform.isIOS) {
        final av = AVAudioSession();
        await av.setCategory(
          AVAudioSessionCategory.playAndRecord,
          // keep the SCO headset working; the loudspeaker is engaged via
          // the port override below, so no defaultToSpeaker here (it
          // would make the earpiece unreachable)
          AVAudioSessionCategoryOptions.allowBluetooth,
          AVAudioSessionMode.voiceChat,
        );
        await av.overrideOutputAudioPort(_speakerOn
            ? AVAudioSessionPortOverride.speaker
            : AVAudioSessionPortOverride.none);
      } else if (Platform.isAndroid) {
        final manager = AndroidAudioManager();
        await manager.setMode(AndroidAudioHardwareMode.inCommunication);
        // API 31+: the legacy setSpeakerphoneOn is unreliable, select the
        // communication device explicitly; older versions keep the legacy
        // toggle (getAvailableCommunicationDevices throws below API 31)
        try {
          final devices = await manager.getAvailableCommunicationDevices();
          AndroidAudioDeviceInfo? speaker;
          for (final device in devices) {
            if (device.type == AndroidAudioDeviceType.builtInSpeaker) {
              speaker = device;
              break;
            }
          }
          if (speaker == null) {
            await manager.setSpeakerphoneOn(_speakerOn);
          } else if (_speakerOn) {
            await manager.setCommunicationDevice(speaker);
          } else {
            // no speaker override: keep the Bluetooth headset when one is
            // connected (the mic follows the same route), the earpiece
            // otherwise
            AndroidAudioDeviceInfo? headset;
            AndroidAudioDeviceInfo? earpiece;
            for (final device in devices) {
              if (device.type == AndroidAudioDeviceType.bluetoothSco) {
                headset = device;
                break;
              }
              if (device.type == AndroidAudioDeviceType.builtInEarpiece) {
                earpiece = device;
              }
            }
            if (headset != null) {
              await manager.setCommunicationDevice(headset);
            } else if (earpiece != null) {
              // Huawei/EMUI: clearCommunicationDevice() often leaves the
              // audio on the loudspeaker instead of falling back to the
              // earpiece - select the earpiece explicitly
              await manager.setCommunicationDevice(earpiece);
            } else {
              await manager.clearCommunicationDevice();
            }
          }
        } catch (error) {
          await manager.setSpeakerphoneOn(_speakerOn);
          if (!_speakerOn) {
            // Huawei/EMUI (legacy toggle): turning the speakerphone off
            // alone does not restore the earpiece - force the router to
            // re-evaluate the communication route
            await manager.setMode(AndroidAudioHardwareMode.normal);
            await manager.setMode(AndroidAudioHardwareMode.inCommunication);
          }
        }
        // read back: the system may reject/override the speakerphone state
        final on = await manager.isSpeakerphoneOn();
        logInfo('[opus] speakerphone requested=$_speakerOn, system=$on');
      }
    } catch (error, st) {
      logWarning('audio route failed: $error, $st');
    }
  }

  /// Candidate paths being tried for the current call (the connecting
  /// UI renders this while the data plane is coming up).
  List<PipeStatus> pipelineStatus() {
    ID? peer = _peer?.withoutTerminal();
    if (peer == null) {
      return const [];
    }
    return MagpieClient.instance.pipelineStatus(peer);
  }

  //
  //  Popup control
  //

  /// State 1: dial out to the peer, waiting for it to accept.
  Future<void> call(ID peer) async {
    if (_meeting != null || _dialing) {
      assert(false, 'call window is showing for: $_peer');
      return;
    }
    _dialing = true; // sync latch: double taps must not double-dial
    GlobalVariable shared = GlobalVariable();
    User? me = await shared.facebook.currentUser;
    if (me == null) {
      logError('failed to get current user');
      _dialing = false;
      return;
    }
    // local audio capability: probe the native Opus coder pair; the
    // result is the media proposed by the dial (signaling.md section 1)
    Map media = await _probeMedia();
    _proposedMedia = media;
    // new meeting ID: a temporary Polylogue ID derived from my meta with
    // seed = 'call-{peer.address}' (vomp/protocol.md section 3.0) -
    // deterministic, so calls in the same direction reuse the meeting
    ID? meeting = await _newMeetingID(me, peer);
    if (meeting == null) {
      logError('failed to generate meeting ID');
      _dialing = false;
      return;
    }
    _meeting = meeting;
    _dialing = false; // from here on the meeting itself guards re-entry
    _peer = peer;
    _localId = 1;
    // 45s ringing deadline is armed by the machine (see CallTimeouts)
    _machine.requestDial();
    unawaited(_popup());
    // my own port info: the bridge sessions may still be re-handshaking
    // after the app returns from background - resume() re-dials the stale
    // bridges (or rebinds the dead socket), then wait briefly below - an
    // empty port info makes the media setup fail ('Connection failed')
    MagpieClient.instance.resume();
    await _waitForBridges();
    // the user may have canceled during the wait above: do not send a
    // dial for an already-aborted call. NOTE: check the machine's
    // latches, NOT the _state mirror - the FSM's ticks are serialized
    // (a user-action tick waits for the in-flight metronome tick), so
    // the mirror lags the synchronous event methods
    if (_machine.hangupRequested || _machine.peerBye) {
      _dialing = false;
      return;
    }
    List<BridgeEntry> myBridges = MagpieClient.instance.myBridges;
    List<SocketEntry> mySockets = MagpieClient.instance.mySockets;
    if (myBridges.isEmpty) {
      logWarning('no ready bridge before dialing: $peer');
    }
    // send act='dial' with members, port info and proposed media
    List<ID> members = [me.identifier, peer];
    final dial = sharedMessageExtensions.voiceCallFactory.dial(meeting, members,
      bridges: _packBridges(myBridges),
      sockets: _packSockets(mySockets),
      media: media);
    _msn = dial.sn; // the following signaling overrides 'sn' with it
    _members = members;
    unawaited(_sendSignaling(dial, receiver: peer));
  }

  /// State 2: got an invitation from the peer, waiting for answering.
  /// The timeout counts from the dial envelope time, not local receive time.
  /// [media] is the audio params proposed by the dial (signaling.md section 1).
  /// [replyTo] is the dial sender's dressed device ID - the accept
  /// signaling is addressed back to it (protocol.md §3.6.4).
  /// [sn] is the dial's serial number - the meeting serial number: every
  /// following signaling of this call overrides its 'sn' with it.
  Future<void> invited(ID peer, {ID? meeting, int? sn, DateTime? dialTime, Map? media, ID? replyTo}) async {
    if (_meeting != null) {
      assert(false, 'call window is showing for: $_peer');
      return;
    }
    _meeting = meeting;
    _msn = sn;
    _peer = peer;
    _replyTo = replyTo;
    _localId = 2;
    _proposedMedia = media;
    // the 45s ringing deadline counts from the dial envelope time
    _machine.invitationArrived(dialTime);
    unawaited(_popup());
  }

  //
  //  Button events (fired by the call window)
  //

  /// State 2 -> 3: accepted by the local user.
  Future<void> accept() async {
    if (_state != CallState.waiting) {
      assert(false, 'accepting while state = $_state');
      return;
    }
    ID? meeting = _meeting;
    if (meeting == null) {
      logError('failed to get meeting ID');
      return;
    }
    _machine.requestAccept();
    // reply act='accept' with my port info and the confirmed media: the
    // dial proposal intersected with the local capability (either side
    // without Opus => 'pcm16', signaling.md section 2)
    Map local = await _probeMedia();
    await _waitForBridges();
    // the local user may have canceled while the probes were running
    // (the machine's latch is set synchronously by cancel())
    if (_machine.hangupRequested) {
      return;
    }
    Map media = _negotiateMedia(_proposedMedia ?? local, local);
    _confirmedMedia = media;
    List<BridgeEntry> myBridges = MagpieClient.instance.myBridges;
    List<SocketEntry> mySockets = MagpieClient.instance.mySockets;
    // the accept goes to the dialing device only (targeted reply-to),
    // other devices of my account resolve their phantom windows via the
    // accept sync (stand-down)
    ID? receiver = _replyTo ?? peer;
    if (receiver != null) {
      await _sendSignaling(sharedMessageExtensions.voiceCallFactory.accept(meeting, _members!,
        bridges: _packBridges(myBridges),
        sockets: _packSockets(mySockets),
        media: media), receiver: receiver);
    }
  }

  /// State 1/3/5 -> 6: canceled by the local user - CALLING/CONNECTING
  /// send 'cancel', RECONNECTING sends 'bye' (records per fsm.md §4).
  Future<void> cancel() async {
    if (_state != CallState.inviting && _state != CallState.connecting
        && _state != CallState.reconnecting) {
      assert(false, 'canceling while state = $_state');
      return;
    }
    ID? meeting = _meeting;
    if (meeting == null) {
      logError('failed to get meeting ID');
      return;
    }
    if (_state == CallState.inviting) {
      // still ringing: abort with act='cancel'
      await _sendSignaling(sharedMessageExtensions.voiceCallFactory.cancel(meeting, _members!));
      _machine.requestHangup();
      return;
    }
    // the call was accepted already (connecting/reconnecting): a hangup
    // from here is a 'bye' - the peer only honors 'cancel' while still
    // waiting, anything else would leave it talking to thin air
    double seconds = _talkSince == null
        ? 0 : DateTime.now().difference(_talkSince!).inMilliseconds / 1000;
    await _sendSignaling(sharedMessageExtensions.voiceCallFactory.bye(meeting, _members!, duration: seconds));
    _machine.requestHangup();
  }

  /// State 2 -> 6: rejected by the local user.
  Future<void> reject() async {
    if (_state != CallState.waiting) {
      assert(false, 'rejecting while state = $_state');
      return;
    }
    ID? meeting = _meeting;
    if (meeting == null) {
      logError('failed to get meeting ID');
      return;
    }
    // send act='reject' to decline the invitation
    await _sendSignaling(sharedMessageExtensions.voiceCallFactory.reject(meeting, _members!));
    _machine.requestHangup();
  }

  /// State 4 -> 6: hung up by the local user.
  Future<void> hangUp() async {
    if (_state != CallState.connected) {
      assert(false, 'hanging up while state = $_state');
      return;
    }
    ID? meeting = _meeting;
    if (meeting == null) {
      logError('failed to get meeting ID');
      return;
    }
    // send act='bye' with the sender-measured talk seconds
    double seconds = _talkSince == null
        ? 0 : DateTime.now().difference(_talkSince!).inMilliseconds / 1000;
    await _sendSignaling(sharedMessageExtensions.voiceCallFactory.bye(meeting, _members!, duration: seconds));
    _machine.requestHangup();
  }

  //
  //  Engine callbacks
  //
  //  (the state machine watches the peer liveness by polling
  //  _machine.lastReceived - the engine only feeds it via onTraffic;
  //  the machine-driven endings carry their endReason into the
  //  delegate hooks below)
  //

  //
  //  Notification events
  //

  @override
  Future<void> onReceiveNotification(lnc.Notification notification) async {
    String name = notification.name;
    Map? userInfo = notification.userInfo;
    if (name == NotificationNames.kMeetingDialClicked) {
      ID? chat = userInfo?['ID'];
      if (chat == null) {
        assert(false, 'failed to get chat ID: $userInfo');
        return;
      }
      await call(chat);
    } else if (name == NotificationNames.kVompCommandArrived) {
      await _handleVompCommand(userInfo);
    } else if (name == NotificationNames.kServerStateChanged) {
      // the DIMP session flipped: once it is running again, flush the port
      // info that could not be pushed while it was down (the push itself
      // was dropped as a command, never queued)
      Object? previous = userInfo?['previous'];
      Object? current = userInfo?['current'];
      // the media recovery depends on this session: tell the operator
      // whether it noticed the network change at all (no flip here means the
      // client sat on a black-holed TCP, which no amount of retrying fixes)
      logWarning('[call] server state: $previous => $current');
      if (current is SessionState
          && current.index == SessionStateOrder.running.index) {
        await _flushPortInfo();
      }
    }
  }

  //
  //  Internals
  //

  /// Drive the calling states with the inbound VoMP signaling: every act
  /// checks the current state, the sender and the meeting ID before
  /// transitioning, as specified in vomp/protocol.md section 3.3
  /// (the state machine).
  Future<void> _handleVompCommand(Map? userInfo) async {
    ID? sender = userInfo?['sender'];
    String? act = userInfo?['action'];
    CallCommand? vomp = userInfo?['content'];
    if (sender == null || act == null || vomp == null) {
      assert(false, 'vomp command error: $userInfo');
      return;
    }
    GlobalVariable shared = GlobalVariable();
    User? me = await shared.facebook.currentUser;
    if (me == null) {
      logError('failed to get current user');
      return;
    }
    // multi-device: the signaling from my own other terminals arrives via
    // the sync_message path, the peer's via the Station fan-out - classify
    // by sender first (protocol.md §3.6.0)
    if (sender.isSameAs(me.identifier)) {
      await _handleOwnSignal(act, vomp);
      return;
    }
    // peer signaling below: it drives my call window's state machine
    if (_meeting != null) {
      if (act == CallCommand.ACT_DIAL) {
        // a new call arrives while I am calling/talking: auto-reply
        // 'busy' instead of dropping it (protocol.md section 3.3)
        await _dialArrived(sender, vomp, me: me.identifier);
        return;
      }
      bool sameMeeting = _meeting!.isSameAs(vomp.meeting);
      bool samePeer = sender.isSameAs(_peer);
      if (!sameMeeting || !samePeer) {
        logWarning('drop foreign command: $act, meeting: ${vomp.meeting}, sender: $sender');
        return;
      }
    } else if (act != CallCommand.ACT_DIAL) {
      // no call window: the wire command itself is the terminal record
      // (saved with the dial's 'sn' by the messaging pipeline)
      return;
    }
    switch (act) {
      case CallCommand.ACT_DIAL:
        await _dialArrived(sender, vomp, me: me.identifier);
        break;

      case CallCommand.ACT_ACCEPT:
        await _acceptArrived(sender, vomp);
        break;

      case CallCommand.ACT_START:
        _startArrived(sender, vomp);
        break;

      case CallCommand.ACT_REJECT:
        _rejectArrived(sender, vomp);
        break;

      case CallCommand.ACT_CANCEL:
        _cancelArrived(sender, vomp);
        break;

      case CallCommand.ACT_BYE:
        _byeArrived(sender, vomp);
        break;

      case CallCommand.ACT_BUSY:
        _busyArrived(sender, vomp);
        break;

      case CallCommand.ACT_STRANGER:
        _strangerArrived(sender, vomp);
        break;

      case CallCommand.ACT_DROPPED:
        await _droppedArrived(sender, vomp);
        break;

      case CallCommand.ACT_UPDATE:
        // engine-level: refresh port info (updatePipelines), no UI
        // transition; skip when I'm no active participant (e.g. my other
        // terminal is still ringing): without an engine there is no
        // media path of mine to refresh, and registering the peer would
        // only burn a permit slot on my own bridge record
        if (_engine == null) {
          break;
        }
        MagpieClient.instance.updatePipelines(sender.withoutTerminal(),
            _parseBridges(vomp.magpieBridges), _parseSockets(vomp.magpieSockets));
        // the peer is alive on the signaling path and has fresh candidates
        // for me: extend my reconnect window (CallStateMachine.lostDeadline)
        _machine.lastUpdate = DateTime.now();
        break;

      default:
        assert(false, 'unknown vomp action: $act');
        break;
    }
  }

  /// signaling from my own other terminals (sync_message path): it never
  /// drives this device's call window state, it only closes a phantom
  /// window (the call was resolved elsewhere); the sync signaling itself
  /// is the record (protocol.md §3.6.2)
  Future<void> _handleOwnSignal(String act, CallCommand vomp) async {
    bool sameMeeting = _meeting != null && _meeting!.isSameAs(vomp.meeting);
    switch (act) {
      case CallCommand.ACT_DIAL:
        return;
      case CallCommand.ACT_ACCEPT:
      case CallCommand.ACT_START:
        // the call was answered (on another terminal of mine): the sync
        // signaling itself is the record - silently stand down my window
        if (sameMeeting) {
          _machine.requestStandDown();
        }
        return;
      case CallCommand.ACT_REJECT:
      case CallCommand.ACT_BUSY:
      case CallCommand.ACT_STRANGER:
      case CallCommand.ACT_CANCEL:
      case CallCommand.ACT_BYE:
      case CallCommand.ACT_DROPPED:
        if (sameMeeting && (_state == CallState.waiting || _state == CallState.inviting)) {
          // my ringing/calling window: the call was resolved on another
          // device of mine - the sync signaling itself is the record,
          // close the window silently
          _machine.peerByeArrived();
        }
        return;
      default:
        return; // update & unknown acts: nothing to do here
    }
  }

  /// 'dial': ring when idle, auto-reply 'busy' while calling/talking.
  Future<void> _dialArrived(ID sender, CallCommand vomp, {required ID me}) async {
    GlobalVariable shared = GlobalVariable();
    // non-friend: reject the call request at once - strangers are not
    // allowed to ring me, no matter whether I am busy or not
    List<ID> contacts = await shared.facebook.getContacts(me);
    if (!sender.isContainedIn(contacts)) {
      ID? meeting = vomp.meeting;
      if (meeting != null) {
        // the stranger act tells the caller's devices to render the
        // non-friend record instead of a manual reject; the reply
        // carries the dial's 'sn', so it updates the caller's record
        // message instead of adding a new one
        final content = sharedMessageExtensions.voiceCallFactory
            .stranger(meeting, vomp.members);
        await _sendSignaling(content, receiver: sender, sn: vomp.sn);
      }
      return;
    }
    if (_meeting != null) {
      ID? meeting = vomp.meeting;
      if (meeting != null && meeting.isSameAs(_meeting)) {
        // duplicated/retransmitted dial of the current meeting (the
        // deterministic meeting ID makes these identical): replying
        // 'busy' would kill the call being set up
        return;
      }
      if (meeting != null) {
        // auto-reply 'busy' while waiting (ringing) or talking: the
        // reply goes to the DIALER, not to the peer of the current call;
        // the record belongs to that dialer - it's their call; the reply
        // carries the dial's 'sn', so it updates the dialer's record
        // message instead of adding a new one
        final content = sharedMessageExtensions.voiceCallFactory
            .busy(meeting, vomp.members);
        await _sendSignaling(content, receiver: sender, sn: vomp.sn);
      }
      return;
    }
    // late dial: the callee checks the envelope time, a signaling older
    // than the ringing timeout is dropped (only a chat record remains);
    // the record goes to the caller's chat box, attributed to the caller
    DateTime sent = DateTime.now();
    num? time = vomp['time'];
    if (time != null) {
      sent = DateTime.fromMillisecondsSinceEpoch((time * 1000).toInt());
      if (DateTime.now().difference(sent) > _ringingTimeout) {
        logWarning('late dial ignored: $vomp');
        return;
      }
    }
    // pre-build the bridge MagLinks carried in the dial (dedup, no peer
    // pipelines yet - those come with the start command), snapshot the
    // caller's port info for the start-driven establishment, then popup
    // the incoming window
    _dialBridges = _parseBridges(vomp.magpieBridges);
    _dialSockets = _parseSockets(vomp.magpieSockets);
    // snapshot the meeting's members (founder first): every signaling of
    // this meeting carries them (protocol.md §3.5)
    _members = vomp.members;
    // resume right away: the recovery (re-dial / socket rebind) overlaps
    // with the ringing time, so the bridges are ready when the user
    // answers - not after
    MagpieClient.instance.resume();
    // a bridge host may be a domain name: the resolution is asynchronous
    unawaited(MagpieClient.instance.connectBridges(vomp.magpieBridges ?? const []));
    await invited(sender.withoutTerminal(),
      meeting: vomp.meeting, sn: vomp.sn, dialTime: sent, media: vomp.media, replyTo: sender);
  }

  /// 'accept': I am the caller, flip to connecting.
  Future<void> _acceptArrived(ID sender, CallCommand vomp) async {
    ID? meeting = _meeting;
    if (_state != CallState.inviting || meeting == null) {
      assert(false, 'unexpected accept: state = $_state, sender = $sender');
      return;
    }

    // register the peer's port info carried in the accept content
    List<BridgeEntry> bridges = _parseBridges(vomp.magpieBridges);
    List<SocketEntry> sockets = _parseSockets(vomp.magpieSockets);
    MagpieClient.instance.updatePipelines(sender.withoutTerminal(), bridges, sockets);
    // generate the meeting key (32 bytes), then reply act='start'
    final random = Random.secure();
    _meetingKey = Uint8List.fromList(
      List.generate(32, (_) => random.nextInt(256)));
    GlobalVariable shared = GlobalVariable();
    User? current = await shared.facebook.currentUser;
    if (current == null) {
      // cannot proceed: end locally and unblock the caller, or both
      // sides hang (the caller in 'inviting', myself in 'connecting')
      logError('failed to get current user');
      await _sendSignaling(sharedMessageExtensions.voiceCallFactory.cancel(meeting, _members!));
      _machine.requestHangup();
      return;
    }
    // the start media is the accept-confirmed one (signaling.md section 3):
    // the callee's confirmation is the single source of truth for both sides
    Map media = vomp.media ?? _proposedMedia ?? await _probeMedia();
    _confirmedMedia = media;
    // numbered participants: which device holds which senderId - dressed
    // IDs (the station stamps the sending device's terminal in the
    // message's 'from' field; my own terminal comes from the SysEnv)
    String terminal = SysEnv().terminal;
    Map participants = {
      '1': terminal.isEmpty
          ? current.identifier.toString()
          : current.identifier.withTerminal(terminal).toString(),
      '2': sender.toString(),
    };
    _machine.requestAccept();
    await _sendSignaling(sharedMessageExtensions.voiceCallFactory.start(meeting, _members!,
      participants: participants,
      meetingKey: TransportableData.create(_meetingKey!),
      media: media));
    // both sides entered CONNECTING: bring up the audio pipeline
    _startEngine();
  }

  /// 'start': I am the callee, flip to connecting when still calling.
  void _startArrived(ID sender, CallCommand vomp) {
    if (!sender.isSameAs(_peer)) {
      assert(false, 'unexpected start: state = $_state, sender = $sender');
      return;
    }
    if (_state == CallState.waiting && !_machine.accepted) {
      // 'start' arrived while this device never accepted: the call was
      // answered on another device of mine (or its accept sync was
      // lost) - stand down silently (no phantom call, no chat record,
      // no pipelines)
      _machine.requestStandDown();
      return;
    }
    // probe the data plane right away: the internal tick (10 s) may
    // be too late for the CONNECTING deadline; resume() also re-dials
    // the stale bridges (or rebinds the socket when all went silent).
    // NOTE: run it BEFORE updatePipelines below - a rebind here wipes
    // the manager's state (close() clears the peers), so pipelines
    // registered first would be lost
    MagpieClient.instance.resume();
    // the caller's port info arrived with the dial: build the peer
    // pipelines now (start-driven establishment, protocol.md §3.4)
    MagpieClient.instance.updatePipelines(sender.withoutTerminal(),
        _dialBridges, _dialSockets);
    if (_state == CallState.connecting || _state == CallState.waiting) {
      // CONNECTING on receiving 'start'; when the local user accepted
      // already, the state is CONNECTING here, but the meeting key comes
      // only with this command, so the pipeline still goes up.
      // Duplicated 'start' (server retransmit) is idempotent: the engine
      // is already up with the key, restarting it would blip the audio.
      if (_meetingKey != null) {
        return;
      }
      // the meeting key comes with the 'start' command (protocol.md section 5)
      TransportableData? key = vomp.meetingKey;
      if (key != null) {
        Uint8List? bytes = key.bytes;
        if (bytes != null) {
          _meetingKey = bytes;
        }
      }
      // the confirmed media comes with the 'start' command too
      _confirmedMedia = vomp.media ?? _confirmedMedia;
      _startEngine();
    }
  }

  /// 'reject': I am the caller, the peer declines the call.
  void _rejectArrived(ID sender, CallCommand vomp) {
    if (_state != CallState.inviting || !sender.isSameAs(_peer)) {
      assert(false, 'unexpected reject: state = $_state, sender = $sender');
      return;
    }
    // the wire reject itself is the record (saved with the dial's 'sn'
    // by the messaging pipeline, rendered from the act/reason)
    _machine.peerByeArrived();
  }

  /// 'cancel': I am the callee, the caller gives up while ringing.
  void _cancelArrived(ID sender, CallCommand vomp) {
    if ((_state != CallState.waiting && _state != CallState.connecting)
        || !sender.isSameAs(_peer)) {
      assert(false, 'unexpected cancel: state = $_state, sender = $sender');
      return;
    }
    _machine.peerByeArrived();
  }

  /// 'bye': the peer hung up.
  void _byeArrived(ID sender, CallCommand vomp) {
    // the bye also arrives while I am 'connecting' (the peer canceled
    // while my engine was still coming up) or 'reconnecting' (the peer
    // hung up while my downlink was silent): waiting for the watchdogs
    // (10s/30s) there would be pointless
    if ((_state != CallState.connected
        && _state != CallState.connecting
        && _state != CallState.reconnecting)
        || !sender.isSameAs(_peer)) {
      assert(false, 'unexpected bye: state = $_state, sender = $sender');
      return;
    }
    // the wire bye itself is the record (saved with the dial's 'sn' by
    // the messaging pipeline, rendered from the act/duration)
    _machine.peerByeArrived();
  }

  /// 'dropped': the machine-decided terminal broadcast - end the FSM;
  /// the broadcast itself is the record on every device (saved with the
  /// dial's 'sn', rendered from the act with the role resolved at
  /// display time). The endReason stays null here, so enterState will
  /// not re-save.
  Future<void> _droppedArrived(ID sender, CallCommand vomp) async {
    if (machine.endReason != null) {
      _machine.peerByeArrived();
      return;
    }
    _machine.peerByeArrived();
  }

  /// 'busy': I am the caller, the peer is ringing or talking elsewhere.
  void _busyArrived(ID sender, CallCommand vomp) {
    if (_state != CallState.inviting || !sender.isSameAs(_peer)) {
      assert(false, 'unexpected busy: state = $_state, sender = $sender');
      return;
    }
    _machine.peerByeArrived();
  }

  /// 'stranger': I dialed a non-friend - the peer declines automatically.
  void _strangerArrived(ID sender, CallCommand vomp) {
    if (_state != CallState.inviting || !sender.isSameAs(_peer)) {
      assert(false, 'unexpected stranger: state = $_state, sender = $sender');
      return;
    }
    _machine.peerByeArrived();
  }

  /// Send the signaling to the current peer.
  /// [receiver] - override the default (bare) peer: the accept goes to
  /// the dialing device's terminal (targeted reply-to, §3.6.4).
  /// [sn] - override the meeting 'sn': the stranger/busy replies to a
  /// foreign dial carry that dial's 'sn' to update the caller's record;
  /// by default the meeting 'sn' (the dial's) is stamped onto all
  /// signaling but the 'update' (a transport refresh, it keeps its own).
  ///
  /// The routing params ('app'/'mod'/'act') and 'meeting' are copied onto
  /// the envelope in plaintext (the packer exposes the 'type' the same
  /// way) - the station cannot decrypt the content, it needs these to
  /// recognize a VoMP signaling and associate the offline push with the
  /// call: an offline notice like '{A} is calling ...' is pushed for the
  /// 'dial' act only, the other acts must not be pushed as regular messages.
  Future<void> _sendSignaling(VoiceCallCommand? content, {ID? receiver, int? sn}) async {
    ID? peer = receiver ?? _peer;
    if (content == null || peer == null) {
      logError('failed to send signaling: $content, peer: $peer');
      return;
    }
    // all signaling of this meeting share the dial's sn, so DIMP updates
    // the same message and the chat box shows only the latest record
    if (sn != null) {
      content['sn'] = sn;
    } else if (content.action != CallCommand.ACT_UPDATE) {
      int? msn = _msn;
      if (msn != null) {
        content['sn'] = msn;
      }
    }
    GlobalVariable shared = GlobalVariable();
    User? me = await shared.facebook.currentUser;
    if (me == null) {
      logError('failed to get current user');
      return;
    }
    // pack message
    Envelope envelope = Envelope.create(sender: me.identifier, receiver: peer);
    InstantMessage iMsg = InstantMessage.create(envelope, content);
    // expose the routing params and meeting to the station
    iMsg['app'] = content.application;
    iMsg['mod'] = content.module;
    iMsg['act'] = content.action;
    ID? meeting = content.meeting;
    if (meeting != null) {
      iMsg['meeting'] = meeting.toString();
    }
    // send message
    ReliableMessage? rMsg = await shared.emitter.sendInstantMessage(iMsg);
    if (rMsg == null) {
      logWarning('not send yet (act=${content.action}): $peer');
      if (content.action == CallCommand.ACT_UPDATE) {
        // commands are dropped, not queued, while the session is not
        // ready: latch the port info, it is rebuilt and sent again once
        // the session comes back (see the kServerStateChanged observer)
        _portInfoPending = true;
      }
    } else if (content.action == CallCommand.ACT_UPDATE) {
      _portInfoPending = false;
      // 'sent' only means the local session took it: a TCP that died with the
      // old NAT mapping still accepts writes, so log every push - the call
      // watchdog lines tell whether anything came back after it
      logWarning('[call] update sent: sn=${rMsg.getInt('sn')}');
      // my fresh candidates are on their way, the peer can start re-dialing:
      // extend my reconnect window (CallStateMachine.lostDeadline)
      _machine.lastUpdate = DateTime.now();
    }
  }

  /// Push my port info again after the DIMP session came back: the content
  /// is rebuilt from the CURRENT snapshot - the dropped one may carry the
  /// bid from before the last re-handshake, which the peer must not learn.
  Future<void> _flushPortInfo() async {
    if (!_portInfoPending) {
      return;
    }
    ID? meeting = _meeting;
    List<ID>? members = _members;
    if (meeting == null || members == null) {
      _portInfoPending = false; // no call: nothing to refresh
      return;
    }
    // clear first: a failing re-send latches it again below
    _portInfoPending = false;
    // still re-handshaking: the snapshot is empty only because the bid is
    // zeroed mid-handshake - such an 'update' tells the peer nothing, wait
    // for the push that follows the fresh bid (the latch stays on)
    if (_portInfoIncomplete) {
      _portInfoPending = true;
      return;
    }
    MagpieClient client = MagpieClient.instance;
    List<BridgeEntry> bridges = client.myBridges;
    List<SocketEntry> sockets = client.mySockets;
    await _sendSignaling(sharedMessageExtensions.voiceCallFactory.update(meeting, members,
      bridges: _packBridges(bridges),
      sockets: _packSockets(sockets)));
  }

  /// Whether my port info carries no information yet: bridges are configured
  /// but none has completed its handshake, so the snapshot is empty only
  /// because the bids are zeroed while (re)handshaking. Such an 'update' is a
  /// no-op for the peer (see PipeManager.updatePipelines: it merges, never
  /// deletes) - skip it and let the push after the fresh bid do the work.
  /// False when no bridge is configured at all: an empty list is then the
  /// honest answer and there is nothing to wait for.
  bool get _portInfoIncomplete {
    MagpieClient client = MagpieClient.instance;
    return client.bridgeEndpointCount > 0 && client.myBridges.isEmpty;
  }

  /// Push my port info to the peer from the CURRENT snapshot ('update'
  /// signaling, signaling.md section 8): the bids and the observed address
  /// the peer needs before it can send me anything. Skipped while the
  /// handshakes are still in flight - the push that follows the fresh bid
  /// carries the real thing.
  void _pushPortInfo() {
    ID? meeting = _meeting;
    List<ID>? members = _members;
    if (meeting == null || members == null || _portInfoIncomplete) {
      return;
    }
    MagpieClient client = MagpieClient.instance;
    List<BridgeEntry> bridges = client.myBridges;
    List<SocketEntry> sockets = client.mySockets;
    unawaited(_sendSignaling(sharedMessageExtensions.voiceCallFactory.update(meeting, members,
      bridges: _packBridges(bridges),
      sockets: _packSockets(sockets))));
  }

  /// While 'reconnecting', print one status line every [_recoverInterval] and
  /// re-push my port info every third tick.
  ///
  /// The re-push is the point, not the logging: the peer cannot send me a
  /// single packet until it knows my (possibly fresh) bid, and it only learns
  /// it from this Command - which the DIMP session DROPS, never queues, while
  /// it reconnects. One lost signaling must not cost the whole call; merging
  /// is idempotent on the peer side, so retransmitting is free.
  void _startRecoveryWatch() {
    _recoverTimer?.cancel();
    _recoverTicks = 0;
    _recoverTimer = Timer.periodic(_recoverInterval, (_) {
      _recoverTicks += 1;
      MagpieClient client = MagpieClient.instance;
      DateTime? heard = _machine.lastReceived;
      logWarning('[call] recon ${_recoverTicks * 2}s:'
          ' bridges=${client.myBridges.length}/${client.bridgeEndpointCount}'
          ' sockets=${client.mySockets.length}'
          ' tx=${client.framesSent}(-${client.framesDropped})'
          ' rx=${client.framesReceived}'
          ' heard=${heard == null ? '?' : DateTime.now().difference(heard).inSeconds}s');
      if (_recoverTicks % 3 == 0) {
        _pushPortInfo();
      }
    });
  }

  /// Bridge sessions die while the app is backgrounded (no traffic, the
  /// NAT mappings and the server records expire); the resume hook starts
  /// the re-handshake - give it a moment, or the dial/accept signaling
  /// goes out with empty port info and the media setup fails
  /// ('Connection failed'). Bounded: after the engine starts, the port
  /// info is pushed to the peer via the 'update' signaling as soon as
  /// the bridges are ready again (onPortInfoUpdated sync point).
  Future<void> _waitForBridges() async {
    final client = MagpieClient.instance;
    if (client.bridgeEndpointCount == 0 || client.myBridges.isNotEmpty) {
      return; // nothing configured, or already ready
    }
    const step = Duration(milliseconds: 250);
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (client.myBridges.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future.delayed(step);
    }
    logInfo('bridges ready after the wait: ${client.myBridges}');
  }

  /// Local audio capability: try to create the native Opus coder pair,
  /// fall back to PCM16 pass-through when the lib is unavailable
  /// (vomp/codec.md: Opus init failure => PCM16 pass-through).
  Future<Map> _probeMedia() async {
    // the FFI bindings must be initialized before any coder can be
    // created: without this the probe failed silently on every device,
    // so every call negotiated down to the PCM16 pass-through
    bool opus = await loadOpusLibrary();
    if (opus) {
      final gateway = createNativeOpusGateway(
        sampleRate: PayloadFormat.defaultSampleRate,
        channels: PayloadFormat.defaultChannels);
      opus = gateway != null;
      // the gateway is only for the capability check: release it at once
      gateway?.destroy();
    }
    return {
      'codec': opus ? 'opus' : 'pcm16',
      'rate': PayloadFormat.defaultSampleRate,
      'channels': PayloadFormat.defaultChannels,
    };
  }

  /// Intersect the dial's proposed media with the local capability:
  /// Opus only when both sides support it, otherwise the PCM16
  /// pass-through (signaling.md section 2).
  Map _negotiateMedia(Map proposed, Map local) {
    bool opus = proposed['codec'] == 'opus' && local['codec'] == 'opus';
    return {
      'codec': opus ? 'opus' : 'pcm16',
      'rate': PayloadFormat.defaultSampleRate,
      'channels': PayloadFormat.defaultChannels,
    };
  }

  /// Derive the direction keys from the meeting key (protocol.md
  /// section 5.1): K_1 = HKDF-SHA256(ikm=K, salt=utf8(meeting),
  /// info='vomp-1:sender=1'), K_2 likewise with 'vomp-1:sender=2'.
  Map<int, Uint8List> _deriveDirectionKeys(Uint8List key, ID meeting) {
    final salt = Uint8List.fromList(utf8.encode(meeting.toString()));
    Uint8List k1 = HkdfSha256.derive(key,
        salt: salt, info: Uint8List.fromList(utf8.encode('vomp-1:sender=1')));
    Uint8List k2 = HkdfSha256.derive(key,
        salt: salt, info: Uint8List.fromList(utf8.encode('vomp-1:sender=2')));
    return {1: k1, 2: k2};
  }

  /// New meeting ID: a temporary Polylogue ID derived from my
  /// meta with seed = 'call-{peer.address}' — deterministic, so calls
  /// in the same direction reuse the same meeting
  /// (vomp/protocol.md section 3.0).
  Future<ID?> _newMeetingID(User me, ID peer) async {
    GlobalVariable shared = GlobalVariable();
    SignKey? sKey = await shared.database.getPrivateKeyForVisaSignature(me.identifier);
    if (sKey == null) {
      logError('failed to get private key of: ${me.identifier}');
      return null;
    }
    // seed carries the peer's address: my founder identity is verifiable
    // via the meta (the ID address derives from my key), the peer's
    // member identity via the seed itself - and the derivation is
    // deterministic, so calls in the same direction always map to the
    // same meeting (a reverse B->A call derives its own meeting with B
    // as the founder: 'call-${me.address}' seeded with B's key)
    final seed = 'call-${peer.address}';
    Meta meta = Meta.generate(MetaType.MKM, sKey, seed: seed);
    return meta.generateID(callMeetingNetwork);
  }

  /// Application customized group type (EntityType: APP_GROUP,
  /// 0100 0001): the call meeting is a 1-to-1 container with the
  /// founder/members semantics, but in its own address namespace -
  /// distinct from regular users (EntityType.USER) and groups
  /// (EntityType.GROUP).
  static const int callMeetingNetwork = 0x41;

  /// Pack my bridges for the outbound signaling: deduped by bid+endpoint
  /// (signaling.md section 0: both sides must dedup).
  List<Map> _packBridges(List<BridgeEntry> bridges) {
    final seen = <String>{};
    final result = <Map>[];
    for (final entry in bridges) {
      final key = '${entry.host.address}:${entry.port}:${entry.bid}';
      if (!seen.add(key)) {
        continue; // duplicated entry
      }
      result.add({'host': entry.host.address, 'port': entry.port, 'bid': entry.bid});
    }
    return result;
  }

  /// Pack my sockets for the outbound signaling: deduped by endpoint.
  List<Map> _packSockets(List<SocketEntry> sockets) {
    final seen = <String>{};
    final result = <Map>[];
    for (final entry in sockets) {
      final key = '${entry.host.address}:${entry.port}';
      if (!seen.add(key)) {
        continue; // duplicated entry
      }
      result.add({'host': entry.host.address, 'port': entry.port});
    }
    return result;
  }

  /// Parse the raw 'magpie-bridges' list from inbound signaling
  /// (the lists come from untrusted signaling, malformed entries dropped)
  /// and dedup by bid+endpoint.
  List<BridgeEntry> _parseBridges(List? raw) {
    final seen = <String>{};
    final result = <BridgeEntry>[];
    for (final obj in raw ?? const []) {
      final entry = BridgeEntry.parse(obj);
      if (entry == null) {
        continue; // malformed entry
      }
      final key = '${entry.host.address}:${entry.port}:${entry.bid}';
      if (!seen.add(key)) {
        continue; // duplicated entry
      }
      result.add(entry);
    }
    return result;
  }

  /// Parse the raw 'magpie-sockets' list from inbound signaling
  /// and dedup by endpoint.
  List<SocketEntry> _parseSockets(List? raw) {
    final seen = <String>{};
    final result = <SocketEntry>[];
    for (final obj in raw ?? const []) {
      final entry = SocketEntry.parse(obj);
      if (entry == null) {
        continue; // malformed entry
      }
      final key = '${entry.host.address}:${entry.port}';
      if (!seen.add(key)) {
        continue; // duplicated entry
      }
      result.add(entry);
    }
    return result;
  }

  //
  //  Machine delegate: the machine is the state authority, the
  //  controller mirrors it to the UI and mounts the side effects
  //

  /// The data plane's probe PINGs and handshake retransmits only run on
  /// the library's 10s tick - within the 10s connecting deadline there
  /// is usually a single probe attempt, and one lost packet meant
  /// 'Connection failed'. A 1s tick during CONNECTING gives the
  /// handshake 3s-cadence retries and a probe right after it completes.
  static const _boostInterval = Duration(seconds: 1);

  @override
  Future<void> enterState(CallFsmState? next, CallStateMachine ctx, DateTime now) async {
    if (next == null) {
      return;
    }
    int index = next.index;
    if (index == CallStateOrder.waiting.index) {
      // incoming call: ring as soon as the window shows
      unawaited(_ringer.start());
    } else {
      // any other state means the ringing is over (accepted / rejected /
      // canceled / timed out / answered on another device)
      unawaited(_ringer.stop());
    }
    if (index != CallStateOrder.reconnecting.index) {
      // leave the recovery watchdog behind on every exit from the state
      _recoverTimer?.cancel();
      _recoverTimer = null;
      if (index == CallStateOrder.connected.index && _recoverTicks > 0) {
        DateTime? heard = _machine.lastReceived;
        logWarning('[call] recovered after ${_recoverTicks * 2}s of '
            'reconnecting, heard ${heard == null ? '?' : DateTime.now().difference(heard).inSeconds}s ago');
      }
      _recoverTicks = 0;
    }
    if (index == CallStateOrder.connecting.index) {
      // drive the data plane at 1s while connecting (see _boostInterval)
      _boost ??= Timer.periodic(_boostInterval, (_) => MagpieClient.instance.keepAlive());
    } else if (index == CallStateOrder.connected.index) {
      // talk seconds count from the first moment the media path is up:
      // the on-screen timer and the 'bye' duration measure the same
      // span now; a later recovery (reconnecting -> connected) keeps
      // the original start, so both sides' records stay symmetric
      _talkSince ??= DateTime.now();
    } else if (index == CallStateOrder.reconnecting.index) {
      // the media path went silent: my bridge sessions may still look
      // ready while their NAT mappings/server records are dead (a network
      // switch keeps the socket, only the observed address changes).
      // Re-handshake right away - the fresh bid must be ready before the
      // 36s 'lost' deadline - instead of waiting for the record to age
      // out (record_active_timeout = 60s). Edge action, once per entry.
      DateTime? heard = _machine.lastReceived;
      logWarning('[call] reconnecting: no media for '
          '${heard == null ? '?' : now.difference(heard).inSeconds}s,'
          ' suspecting the bridges');
      MagpieClient.instance.suspectBridges();
      _startRecoveryWatch();
    } else if (index == CallStateOrder.ended.index) {
      // tear the audio pipeline down on every ending path
      unawaited(_stopEngine());
      String? reason = ctx.endReason;
      // no-answer / missed-call / connect-failed need no broadcast: their
      // records derive from the dial/start itself at display time (see
      // getCallRecordText); only the lost connection broadcasts a 'dropped',
      // with the locally measured talk duration so that every device of
      // both accounts renders the same record
      if (reason == CallEndReason.connectLost && _meeting != null) {
        double talkSeconds = _talkSince == null
            ? 0 : DateTime.now().difference(_talkSince!).inMilliseconds / 1000;
        unawaited(_sendSignaling(sharedMessageExtensions.voiceCallFactory.dropped(_meeting!, _members!, duration: talkSeconds)));
      }
      if (reason == CallEndReason.connectFailed) {
        // diagnostic: the candidate paths at the deadline
        final lines = <String>[];
        for (var s in pipelineStatus()) {
          lines.add('${s.bridge ? 'Bridge' : 'Direct'} ${s.remote.host}'
              '${s.ready ? ' ready' : ' down'}');
        }
        logError('[magpie] connecting timeout: '
            '${lines.isEmpty ? 'no candidate paths registered' : lines.join(';')}');
      }
    }
  }

  @override
  Future<void> exitState(CallFsmState? previous, CallStateMachine ctx, DateTime now) async {
    if (previous != null) {
      // the boost only drives the probes while connecting
      if (previous.index == CallStateOrder.connecting.index) {
        _boost?.cancel();
        _boost = null;
      }
      // the 'ended' state lingered 1s: close the window and reset
      if (previous.index == CallStateOrder.ended.index) {
        await _dismiss();
      }
    }
    CallState? current = ctx.currentState == null
        ? null : CallState.values[ctx.currentState!.index];
    if (current != null) {
      _state = current;
    }
    notifyListeners();
  }

  @override
  Future<void> pauseState(CallFsmState? current, CallStateMachine ctx, DateTime now) async {}

  @override
  Future<void> resumeState(CallFsmState? current, CallStateMachine ctx, DateTime now) async {}

  /// Bring up the audio pipeline when both sides entered CONNECTING.
  Future<void> _startEngine() async {
    // silence the ringer before the voice audio session is configured:
    // audioplayers deactivates the AVAudioSession when its player stops,
    // which would tear down the session the engine is about to use
    await _ringer.stop();
    Uint8List? key = _meetingKey;
    ID? peer = _peer;
    ID? meeting = _meeting;
    if (key == null || peer == null || meeting == null) {
      logError('failed to start engine: $key, $peer');
      return;
    }
    CallEngine? engine = _engine;
    if (engine != null) {
      await engine.stop();
    }
    engine = CallEngine(peer: peer, localId: _localId, meetingKey: key,
      keys: _deriveDirectionKeys(key, meeting), media: _confirmedMedia);
    _engine = engine;
    // the state machine polls these two facts (liveness + data plane)
    engine.onDataPlaneReady = () => _machine.dataPlaneReady = true;
    engine.onTraffic = () {
      DateTime now = DateTime.now();
      DateTime? heard = _machine.lastReceived;
      if (heard != null && now.difference(heard).inSeconds >= 3) {
        // media came back: the point where a recovery succeeds or stalls
        // (a bridge re-handshake alone does not move media by itself)
        logInfo('[call] media resumed after '
            '${now.difference(heard).inSeconds}s of silence');
      }
      _machine.lastReceived = now;
    };
    engine.onPortInfoUpdated = _pushPortInfo;
    engine.onUplinkLoss = _onUplinkLoss;
    // sync point: a port-info change while no engine was mounted (e.g.
    // my bridge re-handshake completed while ringing) updated _lastSelf
    // already, so _checkSelf stays silent from here on - without this
    // push the peer keeps probing the stale candidates of the dial
    engine.onPortInfoUpdated!();
    await engine.start();
    // re-arm the silence clock from the engine start: the pre-armed
    // lastReceived (from the dial) would otherwise be older than the
    // 3s silence threshold already, flashing 'Reconnecting' on every
    // connect (fsm.md section 3/6)
    _machine.lastReceived = DateTime.now();
    // re-apply the mute switch (the engine is rebuilt on reconnects)
    engine.setMuted(_muted);
    engine.setDuplicate(_duplicate);
    // route the call audio (voice-chat profile + the speaker switch)
    await _applyAudioRoute();
  }

  /// Tear the audio pipeline down on hang-up: stop the engine and drop
  /// the transport pipelines to the peer.
  Future<void> _stopEngine() async {
    CallEngine? engine = _engine;
    _engine = null;
    ID? peer = _peer;
    _machine.dataPlaneReady = false;
    await engine?.stop();
    if (peer != null) {
      MagpieClient.instance.removePipelines(peer.withoutTerminal());
    }
  }

  Future<void> _popup() async {
    await Get.generalDialog(
      barrierDismissible: false,
      barrierColor: const Color(0xFF1C1C1E),
      transitionDuration: const Duration(milliseconds: 200),
      pageBuilder: (context, animation, secondaryAnimation) => const CallPage(),
      transitionBuilder: (context, animation, secondaryAnimation, child) =>
          FadeTransition(opacity: animation, child: child),
    );
  }

  /// Close the window and reset (the machine is back to 'idle').
  Future<void> _dismiss() async {
    unawaited(_ringer.stop());
    Get.back();
    _peer = null;
    _replyTo = null;
    _meeting = null;
    _msn = null;
    _members = null;
    _meetingKey = null;
    _localId = 0;
    _talkSince = null;
    _portInfoPending = false;
    _proposedMedia = null;
    _confirmedMedia = null;
    _dialBridges = const [];
    _dialSockets = const [];
    _muted = false;
    _speakerOn = false;
    _duplicate = false;
    _duoAuto = true;
  }

}
