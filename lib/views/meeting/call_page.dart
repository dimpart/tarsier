import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'package:dim_flutter/dim_flutter.dart';

import 'call_controller.dart';


/// Voice call window.
///
/// Swipe gestures & back button are blocked by the [PopScope]; this
/// window can only be left by the cancel / reject / hang-up buttons,
/// and it closes itself 1 second after the call is ended (controlled
/// by [CallController], which is also the single source of the states).
class CallPage extends StatefulWidget {
  const CallPage({super.key});

  @override
  State<StatefulWidget> createState() => _CallPageState();
}

class _CallPageState extends State<CallPage> {
  final CallController _controller = CallController();

  CallState? _previous;
  DateTime? _connectedTime;
  Timer? _timer;

  // up/down bandwidth: previous cumulative counters + formatted speeds
  int? _lastUp;
  int? _lastDown;
  String _upSpeed = '';
  String _downSpeed = '';

  CallState get _state => _controller.state;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onStateChanged);
    _syncState();
  }

  @override
  void dispose() {
    _controller.removeListener(_onStateChanged);
    _timer?.cancel();
    super.dispose();
  }

  void _onStateChanged() {
    if (mounted) {
      setState(() {
        _syncState();
      });
    }
  }

  void _syncState() {
    CallState current = _state;
    if (current == CallState.connected) {
      if (_previous == CallState.connecting) {
        // connection established (first time), start timing
        _connectedTime = DateTime.now();
      }
    }
    // the 1s poller drives the talking duration, the speeds, the
    // candidate-path list (connecting/reconnecting included) and my
    // own bridge readiness while waiting (inviting/waiting included)
    bool polling = current == CallState.connected
        || current == CallState.inviting
        || current == CallState.waiting
        || current == CallState.connecting
        || current == CallState.reconnecting;
    if (polling && _timer == null) {
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) {
          setState(() {
            // refresh the talking duration + the up/down bandwidth
            _pollSpeed();
          });
        }
      });
    } else if (!polling && _timer != null) {
      _timer?.cancel();
      _timer = null;
    }
    _previous = current;
  }

  String get _duration {
    DateTime? since = _connectedTime;
    if (since == null) {
      return '00:00';
    }
    int seconds = DateTime.now().difference(since).inSeconds;
    String mm = (seconds ~/ 60).toString().padLeft(2, '0');
    String ss = (seconds % 60).toString().padLeft(2, '0');
    return '$mm:$ss';
  }

  String get _statusText {
    switch (_state) {
      case CallState.inviting:
        return '${'Calling'.tr}...';
      case CallState.waiting:
        return 'Incoming Voice Call'.tr;
      case CallState.connecting:
        return '${'Connecting'.tr}...';
      case CallState.connected:
        return _duration;
      case CallState.reconnecting:
        return '${'Reconnecting'.tr}...';
      case CallState.ended:
        // a talked call keeps its duration on the ending screen
        if (_connectedTime == null) {
          return 'Call Ended'.tr;
        }
        return '${'Call Ended'.tr} ($_duration)';
      default:
        return '';
    }
  }

  /// Path display while talking, one line per direction (the two ends
  /// rank their pipes independently, so they may differ), with the
  /// 'Encrypted' badge highlighted. A positive loss replaces the
  /// 'Bandwidth usage' label with the bare speed and a loss tail:
  ///   '↓ Direct · Encrypted · 12.5 KB/s · 2% lost'
  ///   '↓ Direct · Encrypted · Bandwidth usage 12.5 KB/s'   (no loss)
  /// The uplink loss is the peer's own report (what I sent reached it
  /// with this loss); null = nothing received yet.
  /// Polled every second, so a mid-call path change shows up here.
  TextSpan? get _connectionSpan {
    ID? peer = _controller.peer;
    if (peer == null) {
      return null;
    }
    bool? outbound = MagpieClient.instance.isDirect(peer.withoutTerminal());
    bool? inbound = MagpieClient.instance.inboundDirect;
    if (outbound == null && inbound == null) {
      return null;
    }
    TextSpan line(String arrow, bool direct, String speed, double? loss) {
      final percent = loss == null ? 0 : (loss * 100).round();
      final hasLoss = percent > 0;
      return TextSpan(children: [
        TextSpan(text: '$arrow${direct ? 'Direct'.tr : 'Bridged'.tr}'),
        const TextSpan(text: ' · '),
        TextSpan(text: 'Encrypted'.tr, style: const TextStyle(color: _kEncryptedColor)),
        if (hasLoss) ...[
          if (speed.isNotEmpty) TextSpan(text: ' · $speed'),
          TextSpan(text: ' \u00b7 $percent${'% lost'.tr}'),
        ] else if (speed.isNotEmpty)
          TextSpan(text: ' · ${'Bandwidth usage'.tr} $speed'),
      ]);
    }
    final lines = <InlineSpan>[];
    if (inbound != null) {
      // the loss meter watches the downlink: what I receive from the peer
      lines.add(line('↓ ', inbound, _downSpeed, _controller.lossRate));
    }
    if (outbound != null) {
      if (lines.isNotEmpty) {
        lines.add(const TextSpan(text: '\n'));
      }
      // the uplink loss is the peer's own report
      lines.add(line('↑ ', outbound, _upSpeed, _controller.uplinkLoss));
    }
    // the DUO/SOLO mode switch trails the status lines
    lines.add(const TextSpan(text: '\n'));
    lines.add(WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: _modeButton(),
    ));
    return TextSpan(children: lines);
  }

  /// The DUO/SOLO switch: DUO sends every media packet twice (the peer's
  /// waiting room dedupes the copies) - double uplink bandwidth for a
  /// squared arrival rate. SOLO is the plain single-send mode.
  Widget _modeButton() {
    final duo = _controller.duplicate;
    return GestureDetector(
      onTap: () => _controller.setDuplicate(!duo),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          color: duo
              ? _kEncryptedColor.withValues(alpha: 0.25)
              : CupertinoColors.white.withValues(alpha: 0.08),
          border: Border.all(color: CupertinoColors.white.withValues(alpha: duo ? 0.6 : 0.25)),
        ),
        child: Text(
          duo ? 'DUO' : 'SOLO',
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.5,
            color: duo ? _kEncryptedColor : CupertinoColors.white.withValues(alpha: 0.55),
          ),
        ),
      ),
    );
  }

  /// Fixed-height slot at the top of the window: keeps the layout
  /// stable while the label is not ready yet.
  Widget _connectionLabel() {
    String text;
    switch (_state) {
      case CallState.connected:
        final span = _connectionSpan;
        if (span == null) {
          return const SizedBox.shrink();
        }
        return _label(span);
      case CallState.inviting:
      case CallState.waiting:
        // my own bridge registrations: visible during the whole
        // dialing/ringing phase, not only while handshaking
        text = _bridgeStatusText;
        break;
      case CallState.connecting:
      case CallState.reconnecting:
        text = _candidatesText;
        break;
      default:
        text = '';
    }
    if (text.isEmpty) {
      return const SizedBox.shrink();
    }
    return _label(TextSpan(text: text));
  }

  /// The label container: the [span] tree inherits the dim base style,
  /// child spans may override it (the 'Encrypted' badge).
  Widget _label(InlineSpan span) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(32, 16, 32, 8),
      child: Text.rich(span,
        textAlign: TextAlign.left,
        style: TextStyle(
          fontSize: 12,
          color: CupertinoColors.white.withValues(alpha: 0.55),
        ),
      ),
    );
  }

  /// Candidate paths being tried while the data plane is coming up: one
  /// line per registered endpoint with its live link state.
  String get _candidatesText {
    final lines = <String>[];
    for (var s in _controller.pipelineStatus()) {
      final type = s.bridge ? 'Bridged'.tr : 'Direct'.tr;
      final addr = s.remote.host.address;
      if (s.ready) {
        final rtt = s.rtt == null ? '' : ' · ${s.rtt!.round()}ms';
        lines.add('✓ $type $addr$rtt');
      } else {
        lines.add('⋯ $type $addr');
      }
    }
    return lines.join('\n');
  }

  /// My own bridge servers (connected at app startup, call-independent)
  /// during the calling phase: one line per configured endpoint with
  /// its live link state ('✓' ready / '⋯' handshaking). Empty only when
  /// no bridge is configured; polled every second, so a handshake
  /// coming back shows up here.
  String get _bridgeStatusText {
    final list = MagpieClient.instance.myBridgeStatus();
    if (list.isEmpty) {
      return '';
    }
    final lines = <String>[];
    for (var s in list) {
      final addr = s.remote.host.address;
      if (s.ready) {
        lines.add('✓ ${'Bridged'.tr} $addr');
      } else {
        lines.add('⋯ ${'Bridged'.tr} $addr');
      }
    }
    return lines.join('\n');
  }

  /// Snapshot the cumulative wire counters and turn the deltas into
  /// formatted speeds (bytes/s over the last second).
  void _pollSpeed() {
    int up = MagpieClient.instance.uplinkBytes;
    int down = MagpieClient.instance.downlinkBytes;
    int? prevUp = _lastUp;
    int? prevDown = _lastDown;
    _lastUp = up;
    _lastDown = down;
    if (prevUp != null && up >= prevUp) {
      _upSpeed = _formatSpeed(up - prevUp);
    }
    if (prevDown != null && down >= prevDown) {
      _downSpeed = _formatSpeed(down - prevDown);
    }
  }

  static String _formatSpeed(int bytes) {
    if (bytes >= 1024) {
      return '${(bytes / 1024.0).toStringAsFixed(1)} KB/s';
    }
    return '$bytes B/s';
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: Scaffold(
        body: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFF3A3A3C), Color(0xFF1C1C1E)],
            ),
          ),
          child: SafeArea(
            child: Stack(children: [
              Column(children: [
                const Spacer(),
                _avatar(),
                const SizedBox(height: 24),
                _title(),
                const SizedBox(height: 12),
                Text(_statusText,
                  style: const TextStyle(
                    fontSize: 15,
                    color: CupertinoColors.white,
                  ),
                ),
                const Spacer(),
                _tray(),
              ]),
              // the label floats above the call layout: it must never
              // push the avatar/title around - when the status grows
              // (candidates, losses, ...) it overlays them instead; the
              // DUO/SOLO switch inside stays tappable
              Positioned(
                left: 0,
                top: 0,
                right: 0,
                child: _connectionLabel(),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _title() {
    ID? peer = _controller.peer;
    Conversation? info = peer == null ? null : Conversation.fromID(peer);
    const style = TextStyle(
      fontSize: 24,
      fontWeight: FontWeight.w600,
      color: CupertinoColors.white,
    );
    if (info == null) {
      return Text(peer?.toString() ?? '',
        style: style,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );
    }
    return NameLabel(info, style: style, maxLines: 1, overflow: TextOverflow.ellipsis);
  }

  Widget _avatar() {
    ID? peer = _controller.peer;
    if (peer == null) {
      return const SizedBox.shrink();
    }
    const double size = 128;
    Widget avatar = Container(
      width: size,
      height: size,
      color: const Color(0xFF48484A),
      child: AvatarFactory().getAvatarView(peer, width: size, height: size, fit: BoxFit.cover),
    );
    avatar = ClipOval(child: avatar);
    // breathing halo while the call is not talking yet: dialing, ringing,
    // connecting and reconnecting
    bool connecting = _state == CallState.inviting
        || _state == CallState.waiting
        || _state == CallState.connecting
        || _state == CallState.reconnecting;
    if (connecting) {
      return _HaloView(size: size, child: avatar);
    }
    return avatar;
  }

  Widget _tray() {
    Widget buttons;
    switch (_state) {
      case CallState.waiting:
        buttons = Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          _circleAction(
            icon: Icons.call_end,
            background: _kCriticalColor,
            title: 'Reject'.tr,
            onTap: _controller.reject,
          ),
          _circleAction(
            icon: Icons.call,
            background: _kNormalColor,
            title: 'Accept'.tr,
            onTap: _controller.accept,
          ),
        ]);
        break;
      case CallState.connected:
        buttons = Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
          _circleAction(
            icon: _controller.muted ? Icons.mic_off : Icons.mic,
            background: _controller.muted ? _kNormalActionColor : _kToggledColor,
            iconColor: _controller.muted ? CupertinoColors.white : CupertinoColors.black,
            title: 'Microphone'.tr,
            onTap: () => _controller.setMuted(!_controller.muted),
          ),
          _circleAction(
            icon: Icons.call_end,
            background: _kCriticalColor,
            title: 'Hang Up'.tr,
            onTap: _controller.hangUp,
          ),
          _circleAction(
            icon: _controller.speakerOn ? Icons.volume_up : Icons.volume_off,
            background: _controller.speakerOn ? _kToggledColor : _kNormalActionColor,
            iconColor: _controller.speakerOn ? CupertinoColors.black : CupertinoColors.white,
            title: 'Speaker'.tr,
            onTap: () => _controller.setSpeakerOn(!_controller.speakerOn),
          ),
        ]);
        break;
      case CallState.inviting:
      case CallState.connecting:
      case CallState.reconnecting:
        buttons = _circleAction(
          icon: Icons.call_end,
          background: _kCriticalColor,
          title: 'Cancel'.tr,
          onTap: _controller.cancel,
        );
        break;
      default: // ended: no button, auto closing
        buttons = const SizedBox.shrink();
        break;
    }
    // fixed height to keep the layout stable on every state
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
      child: SizedBox(height: 110, child: Center(child: buttons)),
    );
  }

  Widget _circleAction({
    required IconData icon,
    required Color background,
    required String title,
    VoidCallback? onTap,
    Color iconColor = CupertinoColors.white,
  }) {
    const double size = 72;
    return Semantics(
      button: true,
      label: title,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(color: background, shape: BoxShape.circle),
          child: IconButton(
            icon: Icon(icon, size: 30, color: iconColor),
            onPressed: onTap,
          ),
        ),
        const SizedBox(height: 6),
        Text(title,
          style: const TextStyle(
            fontSize: 13,
            color: CupertinoColors.white,
          ),
        ),
      ]),
    );
  }

}

const Color _kCriticalColor = Color(0xFFFF3B30);
const Color _kNormalColor = Color(0xFF34C759);
const Color _kNormalActionColor = Color(0xFF48484A);
const Color _kToggledColor = Color(0xFFE8E8E8);

/// Same green as the accept button: the 'Encrypted' badge in the
/// top-left label pops against the dim base style.
const Color _kEncryptedColor = Color(0xFF34C759);


/// Breathing halo around the avatar while waiting for the peer.
class _HaloView extends StatefulWidget {
  const _HaloView({required this.child, required this.size});

  final Widget child;
  final double size;

  @override
  State<StatefulWidget> createState() => _HaloViewState();
}

class _HaloViewState extends State<_HaloView> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 800),
  );

  @override
  void initState() {
    super.initState();
    _controller.repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, child) {
      double t = _controller.value;
      double size = widget.size * (1 + 0.2 * t);
      return Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: CupertinoColors.white.withValues(alpha: 0.2 * (1 - t)),
            ),
          ),
          widget.child,
        ],
      );
    },
  );

}
