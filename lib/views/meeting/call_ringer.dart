import 'dart:io' show Platform;

import 'package:audioplayers/audioplayers.dart';
import 'package:dim_flutter/dim_flutter.dart';
import 'package:vibration/vibration.dart';

/// Incoming call ringer: loops the ringtone asset while the call window is
/// waiting for the local answer, paired with a vibration pattern on mobile.
///
/// Android plays through the notification-ringtone usage (STREAM_RING), so
/// the sound follows the system ring volume and the silent / vibrate ringer
/// modes; iOS uses the 'soloAmbient' category, which follows the physical
/// Ring/Silent switch.
///
/// The ringer must be stopped before the call engine configures the voice
/// audio session: audioplayers deactivates the AVAudioSession when its last
/// player stops, which would tear down a session that is already in use.
class CallRinger with Logging {
  static const String _ringtoneAsset = 'sounds/ringtone.wav';

  // one phone-ring cycle (two bursts), repeated from index 0
  static const List<int> _vibrationPattern = [0, 320, 120, 320, 1640];

  final AudioPlayer _player = AudioPlayer(playerId: 'call_ringtone');

  bool _ringing = false;

  bool get isRinging => _ringing;

  static bool get _mobile => Platform.isAndroid || Platform.isIOS;

  /// Start looping the ringtone and the vibration pattern (idempotent).
  Future<void> start() async {
    if (_ringing) {
      return;
    }
    _ringing = true;
    try {
      await _player.setReleaseMode(ReleaseMode.loop);
      if (!_ringing) {
        return; // stopped while the release mode was being applied
      }
      await _player.play(
        AssetSource(_ringtoneAsset),
        ctx: _mobile ? _audioContext : null,
      );
    } catch (error, st) {
      logWarning('failed to play ringtone: $error, $st');
    }
    if (!_ringing) {
      // stop() raced with the async play above: undo it here
      await _halt();
      return;
    }
    if (_mobile) {
      try {
        await Vibration.vibrate(pattern: _vibrationPattern, repeat: 0);
      } catch (error) {
        logWarning('failed to start vibration: $error');
      }
    }
  }

  /// Stop both the ringtone and the vibration (idempotent).
  Future<void> stop() async {
    if (!_ringing) {
      return;
    }
    _ringing = false;
    await _halt();
  }

  Future<void> _halt() async {
    try {
      await _player.stop();
      // ReleaseMode.loop keeps the buffered resources after stop()
      await _player.release();
    } catch (error, st) {
      logWarning('failed to stop ringtone: $error, $st');
    }
    if (_mobile) {
      try {
        await Vibration.cancel();
      } catch (error) {
        logWarning('failed to stop vibration: $error');
      }
    }
  }

  static AudioContext get _audioContext => AudioContext(
        android: const AudioContextAndroid(
          contentType: AndroidContentType.sonification,
          usageType: AndroidUsageType.notificationRingtone,
          audioFocus: AndroidAudioFocus.gainTransient,
          audioMode: AndroidAudioMode.normal,
        ),
        iOS: AudioContextIOS(
          category: AVAudioSessionCategory.soloAmbient,
          options: const {},
        ),
      );
}