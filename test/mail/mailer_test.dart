import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:zest/zest.dart';

void main() {
  group('Mail templates, MailerService & Transports', () {
    test(
        'renderTemplate substitutes nested keys and renderHtmlTemplate escapes HTML safely',
        () {
      const textTpl =
          'Hello {{ user.name }}, order #{{orderId}} is {{status}}.';
      final rendered = renderTemplate(
        textTpl,
        const <String, Object?>{
          'user': <String, Object?>{'name': 'Monir'},
          'orderId': 404,
          'status': 'shipped',
        },
      );
      expect(rendered, 'Hello Monir, order #404 is shipped.');

      const htmlTpl = '<p>Hi {{name}}!</p>';
      final htmlOut = renderHtmlTemplate(
        htmlTpl,
        const <String, Object?>{'name': '<script>alert("xss")</script>'},
      );
      expect(
        htmlOut,
        '<p>Hi &lt;script&gt;alert(&quot;xss&quot;)&lt;/script&gt;!</p>',
      );
    });

    test(
        'MailerService sends templated emails with attachments via InMemoryMailTransport and JobQueue',
        () async {
      final transport = InMemoryMailTransport();
      final queue = InMemoryJobQueue();
      addTearDown(queue.dispose);

      final mailer = MailerService(
        transport: transport,
        defaultFrom: 'noreply@zest.dev',
        jobQueue: queue,
      );

      final pdfBytes = Uint8List.fromList(utf8.encode('%PDF-1.4 invoice'));
      await mailer.sendTemplate(
        to: const <String>['alice@example.test'],
        cc: const <String>['finance@example.test'],
        bcc: const <String>['audit@example.test'],
        subjectTemplate: 'Invoice #{{invoiceNo}}',
        textTemplate: 'Amount due: {{amount}}',
        htmlTemplate: '<strong>Amount due: {{amount}}</strong>',
        vars: const <String, Object?>{
          'invoiceNo': 'INV-900',
          'amount': r'$49.00',
        },
        attachments: <MailAttachment>[
          MailAttachment(
            filename: 'INV-900.pdf',
            contentType: 'application/pdf',
            bytes: pdfBytes,
          ),
        ],
      );

      expect(transport.sentCount, 1);
      final sent = transport.lastSent!;
      expect(sent.from, 'noreply@zest.dev');
      expect(sent.subject, 'Invoice #INV-900');
      expect(sent.textBody, r'Amount due: $49.00');
      expect(sent.htmlBody, r'<strong>Amount due: $49.00</strong>');
      expect(sent.attachments.single.filename, 'INV-900.pdf');
      expect(sent.attachments.single.sizeBytes, pdfBytes.length);
      expect(transport.findByRecipient('ALICE@example.test'), hasLength(1));

      // Enqueue background email onto JobQueue.
      final job = await mailer.enqueue(
        MailMessage(
          to: const <String>['bob@example.test'],
          subject: 'Async Welcome',
          textBody: 'Sent via background job queue.',
        ),
      );
      expect(job.status, JobStatus.pending);
      expect(transport.sentCount, 1);

      await queue.processReadyJobs();
      expect(transport.sentCount, 2);
      expect(transport.lastSent!.to, <String>['bob@example.test']);
    });

    test(
        'SmtpMailTransport builds RFC 5321/5322 commands including AUTH PLAIN and attachments',
        () async {
      final capturedCalls =
          <({String host, int port, bool useTls, List<String> commands})>[];

      final smtp = SmtpMailTransport(
        host: 'smtp.example.test',
        port: 587,
        useTls: true,
        username: 'smtp-user',
        password: 'smtp-secret-password',
        ehloDomain: 'api.zest.dev',
        commandSender: (
          String host,
          int port,
          bool useTls,
          List<String> commands,
          MailMessage _,
        ) async {
          capturedCalls.add(
            (host: host, port: port, useTls: useTls, commands: commands),
          );
        },
      );

      final message = MailMessage(
        from: 'mailer@zest.dev',
        to: const <String>['user@example.test'],
        cc: const <String>['team@example.test'],
        bcc: const <String>['secret-bcc@example.test'],
        subject: 'Report Ready',
        textBody: 'Plain text report',
        htmlBody: '<h1>Report Ready</h1>',
        attachments: <MailAttachment>[
          MailAttachment(
            filename: 'report.txt',
            contentType: 'text/plain',
            bytes: Uint8List.fromList(utf8.encode('CSV,DATA')),
          ),
        ],
      );

      await smtp.send(message);

      expect(capturedCalls, hasLength(1));
      final call = capturedCalls.single;
      expect(call.host, 'smtp.example.test');
      expect(call.port, 587);
      expect(call.useTls, isTrue);

      final cmds = call.commands;
      expect(cmds[0], 'EHLO api.zest.dev');
      expect(cmds[1], startsWith('AUTH PLAIN '));
      expect(cmds[2], 'MAIL FROM:<mailer@zest.dev>');
      expect(cmds[3], 'RCPT TO:<user@example.test>');
      expect(cmds[4], 'RCPT TO:<team@example.test>');
      expect(cmds[5], 'RCPT TO:<secret-bcc@example.test>');
      expect(cmds[6], 'DATA');
      final mimePayload = cmds[7];
      expect(mimePayload, contains('Subject: Report Ready'));
      expect(mimePayload, contains('Content-Type: multipart/mixed;'));
      expect(mimePayload, contains('filename="report.txt"'));
      expect(mimePayload, contains(base64Encode(utf8.encode('CSV,DATA'))));
      // Bcc must remain in RCPT TO envelope only, never leaked into headers.
      expect(mimePayload, isNot(contains('secret-bcc@example.test')));
      expect(cmds[8], 'QUIT');
    });
  });
}
