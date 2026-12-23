import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:audio_session/audio_session.dart';
import 'package:dim_flutter/dim_flutter.dart';


/// The voice call engine: wires the audio pipeline (mic recorder ->
/// payload codec -> magpie sender, magpie receiver -> payload codec ->
/// speaker player) and drives the data-plane transitions.
///
/// The engine starts when both sides enter CONNECTING (after the
/// accept/start exchange) and stops on hang-up; while running it also
/// observes the data plane - the first probe PONG back means reached.
class CallEngine with Logging implements MagpieClientDelegate {
  CallEngine({
    required this.peer,
    required this.localId,
    required this.meetingKey,
    Map<int, Uint8List>? keys,
    Map? media,
  }) : _directionKeys = keys ?? {1: meetingKey, 2: meetingKey}, _media = media;

  final ID peer;

  /// 1 = founder (the caller), 2 = receiver
  final int localId;
  final Uint8List meetingKey;

  /// direction keys per senderId: {1: K_1, 2: K_2} derived via HKDF by
  /// the signaling layer (protocol.md section 5.1)
  final Map<int, Uint8List> _directionKeys;

  /// the negotiated media params {'codec', 'rate', 'channels'}: both
  /// outbound encoders follow it (signaling.md section 3); null lets the
  /// codec decide on its own
  final Map? _media;

  MicRecorder? _mic;
  PcmSpeaker? _speaker;
  PayloadCodec? _codec;
  bool _running = false;
  bool _muted = false;

  // peer liveness is watched by the controller's state machine: this
  // engine only feeds it - every inbound packet refreshes the silence
  // clock (media frames while talking, 1Hz keepalives while muted).
  static const _keepaliveInterval = Duration(seconds: 1);
  Timer? _keepalive;

  /// traffic from the peer (media / keepalive / signaling): the bridge
  /// refreshes the state machine's silence clock here
  void Function()? onTraffic;

  /// Recent downlink loss rate in [0..1]: the codec's waiting room
  /// accounts every in-order arrival and every gap it gives up; 0 while
  /// no engine/codec is mounted.
  double get lossRate => _codec?.lossRate ?? 0;

  // loss report over the 'JSON' command: each side reports its downlink
  // loss to the peer once a second, so the peer can read its own uplink
  // quality as seen from the other end (fire-and-forget, unauthenticated
  // plaintext - treat the content as a hint, never as a command).
  // Content family follows the call signaling (protocol/call.dart):
  // app + mod + act.
  static const _appTelecon = 'chat.dim.telecon';
  static const _modVomp = 'vomp';
  static const _actLoss = 'loss';
  static const _reportInterval = Duration(seconds: 1);
  Timer? _reportTimer;

  /// Uplink loss rate in [0..1] as the peer reports it (the peer's
  /// downlink over the last 100 counters); null = no report received
  /// yet. 1% resolution - the meter's ring has exactly 100 slots.
  double? get uplinkLoss => _uplinkLoss;
  double? _uplinkLoss;

  /// UI switch: muted drops the outbound media frames to 1Hz keepalives
  /// (the peer's watchdog must stay fed while I am muted).
  void setMuted(bool muted) {
    _muted = muted;
    if (muted) {
      _heldCopy = null; // a stale held copy would arrive 'replayed'
    }
    _updateKeepalive();
  }

  bool _duplicate = false;

  /// the previous frame's DUO copy, held for one frame period: it leaves
  /// right before the next fresh frame, so the two copies of one packet
  /// are 20ms apart (temporal diversity against burst loss) and the wire
  /// stays in strict counter order - the waiting room never reorders
  Uint8List? _heldCopy;

  /// UI switch: send every media frame twice - the peer's waiting room
  /// dedupes the copies (same counter), so this trades uplink bandwidth
  /// for a squared arrival rate.
  void setDuplicate(bool on) {
    _duplicate = on;
    if (!on) {
      _heldCopy = null; // drop the pending duplicate
    }
  }

  // [opus] log rate limiting: the first frame logs immediately, then one
  // line every 5s per direction (50 fps would flood otherwise)
  static const _opusLogInterval = Duration(seconds: 5);
  int _upFrames = 0;
  int _downFrames = 0;
  DateTime? _lastUpLog;
  DateTime? _lastDownLog;
  DateTime? _lastMicFrameAt;
  int _silentTicks = 0;

  // [opus] drop accounting: inbound frames failing validation, decrypt or
  // decode are invisible otherwise (the wire counters still move)
  final Map<String, int> _dropReasons = {};
  int _dropTotal = 0;
  DateTime? _lastDropLog;

  void _onDrop(String reason) {
    _dropReasons[reason] = (_dropReasons[reason] ?? 0) + 1;
    _dropTotal += 1;
    final now = DateTime.now();
    final last = _lastDropLog;
    if (last == null) {
      _lastDropLog = now;
      logInfo('[opus] drop: $reason');
      return;
    }
    if (now.difference(last) >= _opusLogInterval) {
      _lastDropLog = now;
      logInfo('[opus] drops: total=$_dropTotal, $_dropReasons');
    }
  }

  /// called when the data plane is ready (the first probe PONG came back):
  /// the upper layer flips the state to 'connected'
  void Function()? onDataPlaneReady;

  /// my own port info changed mid-call: the upper layer pushes it to the
  /// peer via the 'update' act (signaling.md section 8)
  void Function()? onPortInfoUpdated;

  /// the peer's loss report updated my uplink loss rate
  void Function(double loss)? onUplinkLoss;

  /// Forces the codec's PCM16 fuse: used when the negotiation ended
  /// without Opus (either side lacks it), so no encoder is built even on
  /// a locally capable device.
  static OpusGateway? _pcm16OpusFactory({required int sampleRate, required int channels}) => null;

  /// Configures the platform audio session for a call (or back to the
  /// defaults when [callActive] is false). In communication mode the system
  /// routes the call audio through the Bluetooth headset (SCO), falling
  /// back to the built-in devices when no headset is around.
  Future<void> _configureAudioSession(bool callActive) async {
    try {
      if (Platform.isAndroid) {
        final android = AndroidAudioManager();
        await android.setMode(callActive
            ? AndroidAudioHardwareMode.inCommunication
            : AndroidAudioHardwareMode.normal);
        // bring the SCO link up explicitly; a no-op without a headset
        await android.setBluetoothScoOn(callActive);
      } else if (Platform.isIOS) {
        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playAndRecord,
          // allowBluetooth keeps the SCO headset working; do NOT set
          // defaultToSpeaker here - it makes the loudspeaker the default
          // route, so the earpiece becomes unreachable and the speaker
          // switch in the controller looks dead. The loudspeaker override
          // is owned by CallController._applyAudioRoute
          avAudioSessionCategoryOptions:
              AVAudioSessionCategoryOptions.allowBluetooth,
          // the voice-chat profile: engages the system echo cancellation
          avAudioSessionMode: AVAudioSessionMode.voiceChat,
        ));
      }
    } catch (error) {
      // the call must never hang on an audio configuration failure
      logWarning('failed to configure the audio session: $error');
    }
  }

  Future<void> start() async {
    if (_running) {
      return;
    }
    _running = true;
    // route the call audio to the Bluetooth headset (if any) before the
    // audio pipeline opens
    await _configureAudioSession(true);
    // keep the process foreground while the call is running: Android
    // silently cuts the mic access once the app goes background
    if (Platform.isAndroid) {
      await ChannelManager().audioChannel.startCallService();
    }
    // observe the data plane before the audio pipeline is up: the first
    // probe PONG may arrive earlier than the mic permission resolves,
    // and the 'pipelines ready' transition is one-shot
    MagpieClient.instance.delegate = this;
    _codec = PayloadCodec(
      localId: localId,
      keys: _directionKeys,
      // negotiation ended without Opus: force the PCM16 pass-through
      opusFactory: _media?['codec'] == 'pcm16' ? _pcm16OpusFactory : null,
    );
    _codec!.onDrop = _onDrop;
    // bring the Opus path up (idempotent; on failure the codec falls
    // back to the PCM16 pass-through by itself)
    await _codec!.init();
    logInfo('[opus] init: opusReady=${_codec!.opusReady}, negotiated=${_media?['codec']}');
    // speaker: decode inbound frames and play them out
    _speaker = PcmSpeaker();
    bool playing = await _speaker!.start();
    logInfo('[opus] speaker: $playing');
    // mic: capture -> encode -> send (RX only without the permission)
    _mic = MicRecorder();
    _mic!.onFrame = _onMicFrame;
    bool permitted = await _mic!.start();
    logInfo('[opus] mic: $permitted');
    if (!permitted) {
      logWarning('no microphone permission, RX only');
    }
    // peer-liveness: the mic frames (or the keepalives while muted /
    // RX-only / with a silently dead mic) are the heartbeat, the
    // controller's machine polls it
    _updateKeepalive();
    // report my downlink loss to the peer once a second: there it reads
    // as the uplink quality
    _reportTimer = Timer.periodic(_reportInterval, (_) => _sendLossReport());
    // the manager's 'pipelines ready' notification is edge-triggered: it
    // may have fired while the signaling was still in flight (the callee
    // starts its engine after the data plane came up) - re-check now
    if (MagpieClient.instance.isReady(peer)) {
      logInfo('[voice call] data plane already connected: $peer');
      onDataPlaneReady?.call();
    }
  }

  Future<void> stop() async {
    if (identical(MagpieClient.instance.delegate, this)) {
      MagpieClient.instance.delegate = null;
    }
    _keepalive?.cancel();
    _keepalive = null;
    _reportTimer?.cancel();
    _reportTimer = null;
    await _mic?.stop();
    _mic = null;
    await _speaker?.stop();
    _speaker = null;
    _codec?.destroy();
    _codec = null;
    // release the audio session back to the default routing
    await _configureAudioSession(false);
    // the call is over: drop the foreground service (Android)
    if (Platform.isAndroid) {
      await ChannelManager().audioChannel.stopCallService();
    }
    _running = false;
  }

  void _onMicFrame(Uint8List pcm) {
    if (_muted) {
      return; // muted: the keepalive timer feeds the peer instead
    }
    _lastMicFrameAt = DateTime.now();
    final codec = _codec;
    if (codec == null) {
      return;
    }
    VoiceFrame frame = VoiceFrame(
      pcm: pcm,
      sampleRate: PayloadFormat.defaultSampleRate,
      channels: PayloadFormat.defaultChannels,
      senderId: localId,
      time: DateTime.now(),
    );
    Uint8List? payload = codec.encodeFrame(frame);
    if (payload == null) {
      logWarning('failed to encode voice frame');
      return;
    }
    // DUO delay line: flush the previous frame's copy, then send the
    // fresh frame - the two copies of one packet end up 20ms apart
    // (temporal diversity: a burst event is unlikely to swallow both),
    // and the wire stays in strict counter order
    final held = _heldCopy;
    if (held != null) {
      MagpieClient.instance.sendFrame(held, receiver: peer);
    }
    _heldCopy = _duplicate ? payload : null;

    _logUpFrame(payload, codec);
    MagpieClient.instance.sendFrame(payload, receiver: peer);
  }

  void _logUpFrame(Uint8List payload, PayloadCodec codec) {
    _upFrames += 1;
    final now = DateTime.now();
    final last = _lastUpLog;
    if (last != null && now.difference(last) < _opusLogInterval) {
      return;
    }
    _lastUpLog = now;
    logInfo('[opus] up #$_upFrames: pcm=640B -> payload=${payload.length}B, opus=${codec.sendingOpus}');
  }

  void _logDownFrame(Uint8List payload) {
    _downFrames += 1;
    final now = DateTime.now();
    final last = _lastDownLog;
    if (last != null && now.difference(last) < _opusLogInterval) {
      return;
    }
    _lastDownLog = now;
    // AAD codec byte: 'O' = Opus, 'P' = PCM16
    String codecByte = String.fromCharCode(payload[1]);
    logInfo('[opus] down #$_downFrames: payload=${payload.length}B, codec=$codecByte');
  }

  /// the keepalive timer always runs at a fixed pace: it sends an
  /// authenticated empty frame whenever the mic frames are not flowing
  /// (muted, RX-only, or a capture stream the OS silently broke on an
  /// audio-route switch) - both sides must send something on a fixed
  /// pace, silence would mean 'offline'
  void _updateKeepalive() {
    _keepalive ??= Timer.periodic(_keepaliveInterval, (_) => _sendKeepalive());
  }

  /// mute / RX-only / a silently dead mic: an authenticated empty frame
  /// (32B payload on the wire) - it refreshes the peer's watchdog and its
  /// replay watermark. Skipped while the mic frames are flowing (they
  /// are the heartbeat themselves).
  void _sendKeepalive() {
    final recording = _mic?.recording ?? false;
    final last = _lastMicFrameAt;
    final micAlive = recording &&
        last != null &&
        DateTime.now().difference(last).inMilliseconds < _keepaliveInterval.inMilliseconds * 2;

    if (micAlive) {
      _silentTicks = 0;
      return; // the mic frames are flowing: they are the heartbeat
    }

    // feed the peer's watchdog: muted, RX-only, or a silently dead capture
    final codec = _codec;
    if (codec != null) {
      final payload = codec.encodeFrame(VoiceFrame(
        pcm: Uint8List(0),
        sampleRate: PayloadFormat.defaultSampleRate,
        channels: PayloadFormat.defaultChannels,
        senderId: localId,
        time: DateTime.now(),
      ));
      if (payload != null) {
        MagpieClient.instance.sendFrame(payload, receiver: peer);
      }
    }

    // recover a silently dead capture: a route switch (a BT headset
    // taken off/put on) kills the running stream without any callback -
    // restart it to re-bind the current route (rate limited: one
    // restart per 3 ticks; muted calls live on the keepalives alone)
    if (recording && !_muted) {
      _silentTicks += 1;
      if (_silentTicks >= 3) {
        _silentTicks = 0;
        logWarning('[opus] capture silent while recording: restarting the mic');
        unawaited(_mic!.restart());
      }
    }
  }

  // MagpieClientDelegate

  @override
  void onPacketReceived(Packet packet, MagPipe? pipe, MagLink link, {required ID sender}) {
    if (!sender.isSameAs(peer)) {
      return; // signaling of another meeting
    }
    // feed the controller's state machine: media frames, keepalives and
    // signaling all count as liveness
    onTraffic?.call();
    if (packet.command == MagpieClient.commandJSON) {
      _onJsonInfo(packet);
      return;
    }
    if (packet.command != MagpieClient.commandVoMP) {
      return; // plain DATA: not a media frame
    }
    final codec = _codec;
    if (codec == null) {
      return;
    }
    VoiceFrame? frame = codec.decodeFrame(packet.payload);
    while (frame != null) {
      _speaker?.push(frame.pcm);
      frame = codec.dequeueFrame();
    }
    _logDownFrame(packet.payload);
  }

  /// Report my downlink loss to the peer (its uplink): the rate rides
  /// the 'JSON' command as a plain integer percent (the meter's ring
  /// has 100 slots, so nothing is lost by the rounding).
  void _sendLossReport() {
    final rate = (lossRate * 100).round();
    MagpieClient.instance.sendJson({
      'app': _appTelecon,
      'mod': _modVomp,
      'act': _actLoss,
      'rate': rate,
    }, receiver: peer);
  }

  /// App-level JSON info from the peer: untrusted plaintext - validate
  /// every field, never throw.
  void _onJsonInfo(Packet packet) {
    final text = UTF8.decode(packet.payload);
    final info = text == null ? null : JSONMap.decode(text);
    if (info == null) {
      return; // malformed: drop silently
    }
    if (info['app'] == _appTelecon && info['mod'] == _modVomp && info['act'] == _actLoss) {
      final rate = info['rate'];
      if (rate is num && rate >= 0 && rate <= 100) {
        _uplinkLoss = rate / 100;
        onUplinkLoss?.call(_uplinkLoss!);
      }
    }
  }

  @override
  void onSelfUpdated() {
    onPortInfoUpdated?.call();
  }

  @override
  void onPipelinesReady(ID did) {
    if (did.isSameAs(peer)) {
      logInfo('[voice call] data plane connected: $peer');
      onDataPlaneReady?.call();
    }
  }

}
