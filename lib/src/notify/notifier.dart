import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:media_kit/media_kit.dart';

/// Desktop and mobile notifications, plus the local chime.
class Notifier {
  Notifier({this.onOpenRequested});

  /// Fired when the user clicks a notification.
  final void Function()? onOpenRequested;

  final _plugin = FlutterLocalNotificationsPlugin();
  Player? _chimePlayer;
  var _initialised = false;

  static const _androidChannel = AndroidNotificationChannel(
    'doorbell_ring',
    'Doorbell',
    description: 'Someone is at the door',
    importance: Importance.max,
    playSound: true,
  );

  Future<void> init() async {
    if (_initialised) return;
    _initialised = true;
    await _plugin.initialize(
      settings: const InitializationSettings(
        linux: LinuxInitializationSettings(defaultActionName: 'Open'),
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        macOS: DarwinInitializationSettings(),
      ),
      onDidReceiveNotificationResponse: (_) => onOpenRequested?.call(),
    );
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    await android?.createNotificationChannel(_androidChannel);
    await android?.requestNotificationsPermission();
  }

  /// [thumbnailPath] shows the door camera frame right inside the notification.
  Future<void> showRing({
    required String title,
    required String body,
    String? thumbnailPath,
    bool urgent = true,
  }) async {
    await init();
    final hasThumb = thumbnailPath != null && File(thumbnailPath).existsSync();
    await _plugin.show(
      id: 0,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        linux: LinuxNotificationDetails(
          urgency: urgent
              ? LinuxNotificationUrgency.critical
              : LinuxNotificationUrgency.normal,
          icon: hasThumb ? FilePathLinuxIcon(thumbnailPath) : null,
          category: LinuxNotificationCategory.presence,
        ),
        android: AndroidNotificationDetails(
          _androidChannel.id,
          _androidChannel.name,
          channelDescription: _androidChannel.description,
          importance: Importance.max,
          priority: Priority.max,
          category: AndroidNotificationCategory.call,
          // Wakes the screen and shows the live view over the lockscreen.
          fullScreenIntent: urgent,
          styleInformation: hasThumb
              ? BigPictureStyleInformation(FilePathAndroidBitmap(thumbnailPath))
              : null,
        ),
        macOS: const DarwinNotificationDetails(),
      ),
    );
  }

  /// Plays the bundled two-note chime through the local speakers.
  Future<void> playChime() async {
    try {
      final player = _chimePlayer ??= Player();
      await player.open(Media('asset:///assets/chime.wav'), play: true);
    } catch (e) {
      debugPrint('chime failed: $e');
    }
  }

  Future<void> dispose() async {
    await _chimePlayer?.dispose();
    _chimePlayer = null;
  }
}
