import 'dart:io';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:medito/utils/logger.dart';
import 'package:medito/services/notifications/local_notifications.dart';

final reminderProvider = Provider<ReminderProvider>((ref) {
  return ReminderProvider();
});

class ReminderProvider {
  final FlutterLocalNotificationsPlugin _flutterLocalNotificationsPlugin =
      LocalNotifications.plugin;
  // Share initialization so scheduling preserves the notification tap handler.
  final Future<void> _initFuture = LocalNotifications.ensureInitialized();

  Future<void> clearBadge() async {
    await _initFuture;
    if (Platform.isIOS) {
      const iOSPlatformChannelSpecifics = DarwinNotificationDetails(
        badgeNumber: 0,
        presentAlert: false,
        presentBadge: false,
        presentSound: false,
      );
      await _flutterLocalNotificationsPlugin.show(
        id: 0,
        title: null,
        body: null,
        notificationDetails: const NotificationDetails(
          iOS: iOSPlatformChannelSpecifics,
        ),
      );
    }
  }

  Future<void> cancelDailyNotification() async {
    await _initFuture;
    try {
      await _flutterLocalNotificationsPlugin.cancel(id: dailyNotificationId);
      AppLogger.d(
        'REMINDER',
        'Cancelled daily notification (id: $dailyNotificationId)',
      );
    } catch (e, s) {
      AppLogger.e('REMINDER', 'Error cancelling daily notification: $e', s);
    }
    try {
      await clearBadge();
    } catch (e, s) {
      AppLogger.e(
        'REMINDER',
        'Error clearing badge after cancelling daily notification: $e',
        s,
      );
    }
  }

  // The scheduler already awaited initialization in cancelDailyNotification.
  // Send immediately in the same turn as its per-ID enabled check.
  Future<void> scheduleReminder(ScheduledReminder item) {
    return _flutterLocalNotificationsPlugin.zonedSchedule(
      id: item.id,
      title: item.title,
      body: item.body,
      androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
      scheduledDate: item.scheduledDate,
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          androidNotificationChannelId,
          androidNotificationChannelName,
          channelDescription: androidNotificationChannelDescription,
          icon: androidNotificationIcon,
          importance: Importance.max,
          priority: Priority.high,
        ),
      ),
      payload: item.payload,
    );
  }

  Future<void> cancelReminderSeries() async {
    await _initFuture;
    try {
      var cancelledCount = 0;
      for (var i = 0; i < reminderSeriesCount; i++) {
        try {
          await _flutterLocalNotificationsPlugin.cancel(
            id: reminderSeriesBaseId + i,
          );
          cancelledCount++;
        } catch (e, s) {
          AppLogger.e(
            'REMINDER',
            'Error cancelling daily reminder ${reminderSeriesBaseId + i}: $e',
            s,
          );
        }
      }
      try {
        await _flutterLocalNotificationsPlugin.cancel(
          id: reminderSeriesBaseId + 15,
        );
        cancelledCount++;
      } catch (e, s) {
        AppLogger.e(
          'REMINDER',
          'Error cancelling day 30 reminder ${reminderSeriesBaseId + 15}: $e',
          s,
        );
      }
      AppLogger.d(
        'REMINDER',
        'Cancelled $cancelledCount daily reminders (including day 30)',
      );
    } catch (e, s) {
      AppLogger.e('REMINDER', 'Error cancelling daily reminder series: $e', s);
    }
    try {
      await clearBadge();
    } catch (e, s) {
      AppLogger.e(
        'REMINDER',
        'Error clearing badge after cancelling daily reminders: $e',
        s,
      );
    }
  }

  Future<List<PendingNotificationRequest>> getPendingNotifications() async {
    await _initFuture;
    AppLogger.d('REMINDER', 'Getting pending notifications...');
    try {
      final pendingNotifications = await _flutterLocalNotificationsPlugin
          .pendingNotificationRequests();
      AppLogger.d(
        'REMINDER',
        'Found ${pendingNotifications.length} pending notification(s)',
      );
      for (final notification in pendingNotifications) {
        AppLogger.d(
          'REMINDER',
          'Notification ID: ${notification.id}, Title: ${notification.title}, Body: ${notification.body}, Payload: ${notification.payload}',
        );
      }
      return pendingNotifications;
    } catch (e, s) {
      AppLogger.e('REMINDER', 'Error getting pending notifications: $e', s);

      return [];
    }
  }
}

const androidNotificationChannelId = 'medito_reminder_channel';
const androidNotificationChannelName = 'Reminders';
const androidNotificationIcon = 'logo';
const androidNotificationChannelDescription =
    'Notification for meditation reminders';
const dailyNotificationId = 10101024;

const reminderSeriesBaseId = 10102000;
const reminderSeriesCount = 15;

class ScheduledReminder {
  final int id;
  final tz.TZDateTime scheduledDate;
  final String title;
  final String body;

  /// JSON handed back to the local notification tap handler.
  /// Must be valid JSON: the handler decodes it.
  final String payload;

  ScheduledReminder({
    required this.id,
    required this.scheduledDate,
    required this.title,
    required this.body,
    required this.payload,
  });
}
