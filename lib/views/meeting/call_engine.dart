import 'dart:async';
import 'dart:typed_data';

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

  /// 1 = initiator, 2 = receiver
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

  // peer-liveness watchdog: the media frames are the heartbeat while
  // talking; muted (or RX-only) drops to 1Hz keepalives. Silence for
  // _peerSilentAfter degrades the call to 'reconnecting', for
  // _peerLostAfter it ends the call - an abnormal peer exit (crash,
  // network drop, process killed) is detected within seconds.
  static const _keepaliveInterval = Duration(seconds: 1);
  static const _peerSilentAfter = Duration(seconds: 3);
  static const _peerLostAfter = Duration(seconds: 30);
  DateTime _lastReceived = DateTime.now();
  Timer? _keepalive;
  Timer? _watchdog;
  bool _silentReported = false;
  bool _lostReported = false;

  /// the peer went silent (no media, no keepalive)
  void Function()? onPeerSilent;

  /// traffic resumed after a silent period
  void Function()? onPeerBack;

  /// the peer has been silent too long - the call is dead
  void Function()? onPeerLost;

  /// UI switch: muted drops the outbound media frames to 1Hz keepalives
  /// (the peer's watchdog must stay fed while I am muted).
  void setMuted(bool muted) {
    _muted = muted;
    _updateKeepalive();
  }

  // [opus] log rate limiting: the first frame logs immediately, then one
  // line every 5s per direction (50 fps would flood otherwise)
  static const _opusLogInterval = Duration(seconds: 5);
  int _upFrames = 0;
  int _downFrames = 0;
  DateTime? _lastUpLog;
  DateTime? _lastDownLog;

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

  /// Forces the codec's PCM16 fuse: used when the negotiation ended
  /// without Opus (either side lacks it), so no encoder is built even on
  /// a locally capable device.
  static OpusGateway? _pcm16OpusFactory({required int sampleRate, required int channels}) => null;

  Future<void> start() async {
    if (_running) {
      return;
    }
    _running = true;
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
    // peer-liveness watchdog: the mic frames (or the keepalives while
    // muted / RX-only) are the heartbeat
    _lastReceived = DateTime.now();
    _silentReported = false;
    _lostReported = false;
    _watchdog = Timer.periodic(_keepaliveInterval, (_) => _checkPeer());
    _updateKeepalive();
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
    _watchdog?.cancel();
    _watchdog = null;
    await _mic?.stop();
    _mic = null;
    await _speaker?.stop();
    _speaker = null;
    _codec?.destroy();
    _codec = null;
    _running = false;
  }

  void _onMicFrame(Uint8List pcm) {
    if (_muted) {
      return; // muted: the keepalive timer feeds the peer instead
    }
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

  /// 1s watchdog tick: compare the silence against the two deadlines.
  void _checkPeer() {
    final silence = DateTime.now().difference(_lastReceived);
    if (silence >= _peerLostAfter) {
      if (!_lostReported) {
        _lostReported = true;
        logWarning('[opus] peer lost: silent for ${silence.inSeconds}s');
        onPeerLost?.call();
      }
      return;
    }
    if (silence >= _peerSilentAfter) {
      if (!_silentReported) {
        _silentReported = true;
        logWarning('[opus] peer silent for ${silence.inSeconds}s');
        onPeerSilent?.call();
      }
    } else if (_silentReported) {
      _silentReported = false;
      logInfo('[opus] peer traffic resumed');
      onPeerBack?.call();
    }
  }

  /// the keepalive runs while muted or RX-only: both sides must send
  /// something on a fixed pace, silence would mean 'offline'
  void _updateKeepalive() {
    final needed = _muted || !(_mic?.recording ?? false);
    if (needed && _keepalive == null) {
      _keepalive = Timer.periodic(_keepaliveInterval, (_) => _sendKeepalive());
    } else if (!needed && _keepalive != null) {
      _keepalive!.cancel();
      _keepalive = null;
    }
  }

  /// mute / RX-only: an authenticated empty frame (32B payload on the
  /// wire) - it refreshes the peer's watchdog and its replay watermark
  void _sendKeepalive() {
    final codec = _codec;
    if (codec == null) {
      return;
    }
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

  // MagpieClientDelegate

  @override
  void onPacketReceived(Packet packet, MagPipe? pipe, MagLink link, {required ID sender}) {
    if (!sender.isSameAs(peer)) {
      return; // signaling of another meeting
    }
    _lastReceived = DateTime.now();
    // NOTE: do NOT reset _silentReported/_lostReported here - the flags
    // are owned by the watchdog transitions; wiping them on packet
    // arrival would suppress onPeerBack and the UI would stay in the
    // 'reconnecting' state while the traffic has already resumed
    if (packet.command != MagpieClient.commandVoMP) {
      return; // plain DATA: not a media frame
    }
    final codec = _codec;
    if (codec == null) {
      return;
    }
    VoiceFrame? frame = codec.decodeFrame(packet.payload);
    if (frame == null) {
      return; // KEEPALIVE or malformed
    }
    _logDownFrame(packet.payload);
    _speaker?.push(frame.pcm);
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
