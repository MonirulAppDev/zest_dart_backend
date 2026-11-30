import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('NotificationDispatcher & NotificationChannel', () {
    test(
        'fans out notifications across target channels and aggregates partial failures cleanly',
        () async {
      final emailChannel = InMemoryNotificationChannel('email');
      final pushChannel = InMemoryNotificationChannel(
        'push',
        shouldFail: true,
        errorMessage: 'FCM device token unregistered',
      );
      final smsChannel = InMemoryNotificationChannel(
        'sms',
        throwError: StateError('Twilio timeout'),
      );
      final webhookChannel = InMemoryNotificationChannel('webhook');

      final dispatcher = NotificationDispatcher(
        channels: <NotificationChannel>[
          emailChannel,
          pushChannel,
          smsChannel,
          webhookChannel,
        ],
      );

      final payload = NotificationPayload(
        recipient: 'user-88',
        title: 'Payment Received',
        body: 'Invoice #104 paid successfully.',
        channels: const <String>['email', 'push', 'sms', 'webhook', 'unknown'],
        data: const <String, dynamic>{'invoiceId': 104},
      );

      final report = await dispatcher.dispatch(payload);

      expect(report.results, hasLength(5));
      expect(report.allSucceeded, isFalse);
      expect(report.anySucceeded, isTrue);
      expect(report.hasFailures, isTrue);
      expect(report.failures, hasLength(3));

      expect(report.forChannel('email')!.success, isTrue);
      expect(report.forChannel('email')!.messageId, isNotEmpty);
      expect(report.forChannel('webhook')!.success, isTrue);
      expect(emailChannel.sentNotifications, hasLength(1));
      expect(webhookChannel.sentNotifications, hasLength(1));

      expect(report.forChannel('push')!.success, isFalse);
      expect(
        report.forChannel('push')!.error,
        'FCM device token unregistered',
      );
      expect(report.forChannel('sms')!.success, isFalse);
      expect(report.forChannel('sms')!.error, contains('Twilio timeout'));
      expect(report.forChannel('unknown')!.success, isFalse);
      expect(
        report.forChannel('unknown')!.error,
        contains('not registered'),
      );
    });

    test('supports sequential dispatch and JobQueue async dispatch', () async {
      final emailChannel = InMemoryNotificationChannel('email');
      final smsChannel = InMemoryNotificationChannel('sms');
      final queue = InMemoryJobQueue();
      addTearDown(queue.dispose);

      final dispatcher = NotificationDispatcher(
        channels: <NotificationChannel>[emailChannel, smsChannel],
        jobQueue: queue,
      );

      final payload = NotificationPayload(
        recipient: '+8801700000000',
        title: 'OTP Alert',
        body: 'Your code is 123456',
        channels: const <String>['email', 'sms'],
      );

      final envelope = await dispatcher.dispatchAsync(payload);
      expect(envelope.status, JobStatus.pending);
      expect(emailChannel.sentNotifications, isEmpty);

      await queue.processReadyJobs();
      expect(emailChannel.sentNotifications, hasLength(1));
      expect(smsChannel.sentNotifications, hasLength(1));
    });
  });
}
