import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';
import '../queue/job_queue.dart';
import '../security/security_toolkit.dart';

/// Renders [template] substituting `{{key}}` (and nested `{{user.name}}`)
/// placeholders from [vars], optionally escaping HTML entities when
/// [escapeHtml] is `true`.
String renderTemplate(
  String template,
  Map<String, Object?> vars, {
  bool escapeHtml = false,
  String missingValue = '',
}) {
  final pattern = RegExp(r'\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}');
  return template.replaceAllMapped(pattern, (Match match) {
    final path = match.group(1)!;
    final resolved = _lookupTemplatePath(vars, path);
    final rawText = resolved == null ? missingValue : '$resolved';
    return escapeHtml ? escapeHtmlText(rawText) : rawText;
  });
}

/// Convenience helper rendering an HTML email template with HTML entity escaping
/// enabled (`escapeHtml: true`).
String renderHtmlTemplate(
  String template,
  Map<String, Object?> vars, {
  String missingValue = '',
}) =>
    renderTemplate(
      template,
      vars,
      escapeHtml: true,
      missingValue: missingValue,
    );

/// Escapes `&`, `<`, `>`, `"`, and `'` in [input] for safe HTML interpolation.
String escapeHtmlText(String input) {
  return input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

Object? _lookupTemplatePath(Map<String, Object?> root, String path) {
  final segments = path.split('.');
  Object? current = root;
  for (final segment in segments) {
    if (current is Map && current.containsKey(segment)) {
      current = current[segment];
    } else {
      return null;
    }
  }
  return current;
}

/// Binary file attachment attached to a [MailMessage].
@immutable
class MailAttachment {
  /// Creates a [MailAttachment].
  MailAttachment({
    required this.filename,
    required this.contentType,
    required Uint8List bytes,
  }) : bytes = Uint8List.fromList(bytes);

  /// Display file name (for example `'invoice.pdf'`).
  final String filename;

  /// MIME content type (for example `'application/pdf'`).
  final String contentType;

  /// Raw binary attachment contents.
  final Uint8List bytes;

  /// Attachment payload size in bytes.
  int get sizeBytes => bytes.length;
}

/// Outgoing email message envelope supporting plain text, HTML, recipients,
/// custom headers, and binary [MailAttachment]s.
@immutable
class MailMessage {
  /// Creates a [MailMessage].
  MailMessage({
    this.from,
    required List<String> to,
    List<String> cc = const <String>[],
    List<String> bcc = const <String>[],
    this.replyTo,
    required this.subject,
    this.textBody,
    this.htmlBody,
    List<MailAttachment> attachments = const <MailAttachment>[],
    Map<String, String> headers = const <String, String>{},
  })  : to = List<String>.unmodifiable(to),
        cc = List<String>.unmodifiable(cc),
        bcc = List<String>.unmodifiable(bcc),
        attachments = List<MailAttachment>.unmodifiable(attachments),
        headers = Map<String, String>.unmodifiable(headers);

  /// Sender address (falls back to `MailerService.defaultFrom` when omitted).
  final String? from;

  /// Primary recipient email addresses.
  final List<String> to;

  /// Carbon-copy recipient addresses.
  final List<String> cc;

  /// Blind carbon-copy recipient addresses.
  final List<String> bcc;

  /// Optional `Reply-To` address.
  final String? replyTo;

  /// Email subject line.
  final String subject;

  /// Optional plain-text message body.
  final String? textBody;

  /// Optional HTML message body.
  final String? htmlBody;

  /// Attached binary files.
  final List<MailAttachment> attachments;

  /// Additional RFC 2822 headers.
  final Map<String, String> headers;

  /// Returns all `to`, `cc`, and `bcc` recipient addresses in envelope order.
  List<String> get allRecipients => <String>[...to, ...cc, ...bcc];

  /// Returns a copy of this message with updated fields.
  MailMessage copyWith({
    String? from,
    List<String>? to,
    List<String>? cc,
    List<String>? bcc,
    String? replyTo,
    String? subject,
    String? textBody,
    String? htmlBody,
    List<MailAttachment>? attachments,
    Map<String, String>? headers,
  }) {
    return MailMessage(
      from: from ?? this.from,
      to: to ?? this.to,
      cc: cc ?? this.cc,
      bcc: bcc ?? this.bcc,
      replyTo: replyTo ?? this.replyTo,
      subject: subject ?? this.subject,
      textBody: textBody ?? this.textBody,
      htmlBody: htmlBody ?? this.htmlBody,
      attachments: attachments ?? this.attachments,
      headers: headers ?? this.headers,
    );
  }
}

/// Mail delivery backend abstraction implemented by [InMemoryMailTransport],
/// [SmtpMailTransport], or custom HTTP provider adapters (Resend, SendGrid,
/// Postmark, SES).
abstract interface class MailTransport {
  /// Delivers [message].
  Future<void> send(MailMessage message);
}

/// Test/development [MailTransport] capturing delivered messages in memory.
class InMemoryMailTransport implements MailTransport {
  final List<MailMessage> _sent = <MailMessage>[];

  /// Unmodifiable snapshot of all sent [MailMessage] instances in send order.
  List<MailMessage> get sentMessages => List<MailMessage>.unmodifiable(_sent);

  /// Total messages sent so far.
  int get sentCount => _sent.length;

  /// Most recently sent message, or `null` if none.
  MailMessage? get lastSent => _sent.isEmpty ? null : _sent.last;

  /// Returns all messages addressed to [email] across `to`, `cc`, or `bcc`.
  List<MailMessage> findByRecipient(String email) {
    final lower = email.trim().toLowerCase();
    return List<MailMessage>.unmodifiable(
      _sent.where(
        (MailMessage msg) => msg.allRecipients
            .any((String r) => r.trim().toLowerCase() == lower),
      ),
    );
  }

  /// Clears all captured messages.
  void clear() => _sent.clear();

  @override
  Future<void> send(MailMessage message) async {
    _sent.add(message);
  }
}

/// Pluggable SMTP transport sender signature used by [SmtpMailTransport] so
/// tests can capture or simulate SMTP commands without external network calls.
typedef SmtpCommandSender = Future<void> Function(
  String host,
  int port,
  bool useTls,
  List<String> commands,
  MailMessage message,
);

/// RFC 5321/5322 SMTP [MailTransport] with configurable host, port, TLS,
/// `AUTH PLAIN` credentials, and pluggable [SmtpCommandSender] hook.
class SmtpMailTransport implements MailTransport {
  /// Creates an [SmtpMailTransport].
  SmtpMailTransport({
    required this.host,
    this.port = 587,
    this.useTls = true,
    this.username,
    this.password,
    this.ehloDomain = 'localhost',
    this.timeout = const Duration(seconds: 15),
    SmtpCommandSender? commandSender,
  }) : _commandSender = commandSender {
    if (host.trim().isEmpty) {
      throw ArgumentError.value(host, 'host', 'SMTP host cannot be empty.');
    }
    RangeError.checkValueInInterval(port, 1, 65535, 'port');
  }

  /// SMTP server hostname.
  final String host;

  /// SMTP port (`587` STARTTLS/submission, `465` SMTPS, or `25`).
  final int port;

  /// Whether TLS encryption should be used for the SMTP connection.
  final bool useTls;

  /// Optional SMTP `AUTH PLAIN` username.
  final String? username;

  /// Optional SMTP `AUTH PLAIN` password.
  final String? password;

  /// Client domain announced in `EHLO`.
  final String ehloDomain;

  /// Socket connect/command timeout.
  final Duration timeout;

  final SmtpCommandSender? _commandSender;

  @override
  Future<void> send(MailMessage message) async {
    final from = message.from;
    if (from == null || from.trim().isEmpty) {
      throw BadRequestException(
        message: 'MailMessage.from is required for SMTP delivery.',
        code: 'MISSING_MAIL_SENDER',
      );
    }
    if (message.allRecipients.isEmpty) {
      throw BadRequestException(
        message: 'MailMessage requires at least one recipient.',
        code: 'MISSING_MAIL_RECIPIENT',
      );
    }

    final commands = buildSmtpCommands(message);
    final customSender = _commandSender;
    if (customSender != null) {
      await customSender(host, port, useTls, commands, message);
      return;
    }
    await _sendOverSocket(message, commands);
  }

  /// Builds the ordered RFC 5321/5322 SMTP command sequence for [message].
  List<String> buildSmtpCommands(MailMessage message) {
    final commands = <String>[
      'EHLO $ehloDomain',
      if (username != null && password != null)
        'AUTH PLAIN ${base64Encode(utf8.encode('\u0000$username\u0000$password'))}',
      'MAIL FROM:<${message.from!.trim()}>',
      for (final recipient in message.allRecipients)
        'RCPT TO:<${recipient.trim()}>',
      'DATA',
      _buildMimeBody(message),
      'QUIT',
    ];
    return List<String>.unmodifiable(commands);
  }

  String _buildMimeBody(MailMessage message) {
    final sb = StringBuffer()
      ..write('From: ${message.from}\r\n')
      ..write('To: ${message.to.join(', ')}\r\n');
    if (message.cc.isNotEmpty) {
      sb.write('Cc: ${message.cc.join(', ')}\r\n');
    }
    if (message.replyTo != null && message.replyTo!.isNotEmpty) {
      sb.write('Reply-To: ${message.replyTo}\r\n');
    }
    sb
      ..write('Subject: ${_sanitizeHeaderValue(message.subject)}\r\n')
      ..write('MIME-Version: 1.0\r\n');

    for (final entry in message.headers.entries) {
      sb.write(
        '${_sanitizeHeaderValue(entry.key)}: '
        '${_sanitizeHeaderValue(entry.value)}\r\n',
      );
    }

    final hasAttachments = message.attachments.isNotEmpty;
    final hasText = message.textBody != null;
    final hasHtml = message.htmlBody != null;

    if (!hasAttachments && !hasHtml) {
      sb
        ..write('Content-Type: text/plain; charset=utf-8\r\n\r\n')
        ..write(_dotStuff(message.textBody ?? ''));
    } else if (!hasAttachments && hasHtml && !hasText) {
      sb
        ..write('Content-Type: text/html; charset=utf-8\r\n\r\n')
        ..write(_dotStuff(message.htmlBody!));
    } else {
      final mixedBoundary =
          'zest_mixed_${SecurityUtils.generateSecureToken(byteLength: 8, urlSafe: false)}';
      sb.write(
          'Content-Type: multipart/mixed; boundary="$mixedBoundary"\r\n\r\n');

      if (hasText && hasHtml) {
        final altBoundary =
            'zest_alt_${SecurityUtils.generateSecureToken(byteLength: 8, urlSafe: false)}';
        sb
          ..write('--$mixedBoundary\r\n')
          ..write(
            'Content-Type: multipart/alternative; boundary="$altBoundary"\r\n\r\n',
          )
          ..write('--$altBoundary\r\n')
          ..write('Content-Type: text/plain; charset=utf-8\r\n\r\n')
          ..write('${_dotStuff(message.textBody!)}\r\n')
          ..write('--$altBoundary\r\n')
          ..write('Content-Type: text/html; charset=utf-8\r\n\r\n')
          ..write('${_dotStuff(message.htmlBody!)}\r\n')
          ..write('--$altBoundary--\r\n');
      } else if (hasHtml) {
        sb
          ..write('--$mixedBoundary\r\n')
          ..write('Content-Type: text/html; charset=utf-8\r\n\r\n')
          ..write('${_dotStuff(message.htmlBody!)}\r\n');
      } else {
        sb
          ..write('--$mixedBoundary\r\n')
          ..write('Content-Type: text/plain; charset=utf-8\r\n\r\n')
          ..write('${_dotStuff(message.textBody ?? '')}\r\n');
      }

      for (final att in message.attachments) {
        final safeName = _sanitizeHeaderValue(att.filename);
        sb
          ..write('--$mixedBoundary\r\n')
          ..write('Content-Type: ${att.contentType}; name="$safeName"\r\n')
          ..write('Content-Transfer-Encoding: base64\r\n')
          ..write(
              'Content-Disposition: attachment; filename="$safeName"\r\n\r\n')
          ..write('${base64Encode(att.bytes)}\r\n');
      }
      sb.write('--$mixedBoundary--\r\n');
    }

    return '${sb.toString()}\r\n.';
  }

  static String _sanitizeHeaderValue(String value) =>
      value.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();

  static String _dotStuff(String text) =>
      text.replaceAll('\r\n.', '\r\n..').replaceAll('\n.', '\n..');

  Future<void> _sendOverSocket(
    MailMessage message,
    List<String> commands,
  ) async {
    final socket = useTls
        ? await SecureSocket.connect(host, port, timeout: timeout)
        : await Socket.connect(host, port, timeout: timeout);
    try {
      final iterator = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );
      try {
        Future<void> expectCodePrefix(String prefix) async {
          while (await iterator.moveNext().timeout(timeout)) {
            final line = iterator.current;
            if (line.length >= 4 && line[3] == '-') {
              continue; // Multi-line SMTP continuation.
            }
            if (!line.startsWith(prefix)) {
              throw ZestException(
                statusCode: HttpStatus.badGateway,
                code: 'SMTP_PROTOCOL_ERROR',
                message: 'Unexpected SMTP response "$line" (expected $prefix).',
              );
            }
            return;
          }
          throw ZestException(
            statusCode: HttpStatus.badGateway,
            code: 'SMTP_CONNECTION_CLOSED',
            message: 'SMTP server closed connection unexpectedly.',
          );
        }

        await expectCodePrefix('2');
        for (var i = 0; i < commands.length; i++) {
          final cmd = commands[i];
          socket.write('$cmd\r\n');
          await socket.flush().timeout(timeout);
          if (cmd == 'DATA') {
            await expectCodePrefix('3');
          } else {
            await expectCodePrefix('2');
          }
        }
      } finally {
        await iterator.cancel();
      }
    } finally {
      await socket.close();
    }
  }
}

/// High-level email service supporting template rendering, default sender
/// injection, direct delivery via [MailTransport], and optional [JobQueue]
/// background dispatching.
class MailerService {
  /// Creates a [MailerService].
  MailerService({
    required this.transport,
    this.defaultFrom,
    this.jobQueue,
    this.queueJobType = 'zest.mail.send',
  }) {
    if (jobQueue != null) {
      registerQueueHandler(jobQueue!);
    }
  }

  /// Active delivery transport (`InMemoryMailTransport`, `SmtpMailTransport`, etc.).
  final MailTransport transport;

  /// Default `From` address applied when `MailMessage.from` is omitted.
  final String? defaultFrom;

  /// Optional default [JobQueue] used by [enqueue].
  final JobQueue? jobQueue;

  /// Job type key registered on [JobQueue] for queued emails.
  final String queueJobType;

  /// Registers this mailer's send handler onto [queue] so background workers
  /// deliver enqueued [MailMessage] instances cleanly.
  void registerQueueHandler(JobQueue queue) {
    queue.registerHandler<MailMessage>(
      queueJobType,
      (MailMessage message, JobContext _) => send(message),
    );
  }

  /// Sends [message] immediately through [transport], applying [defaultFrom]
  /// when `message.from` is omitted.
  Future<void> send(MailMessage message) async {
    final normalized = _prepareMessage(message);
    await transport.send(normalized);
  }

  /// Renders template strings with [vars] (HTML-escaping values inside
  /// [htmlTemplate]) and delivers the resulting message immediately.
  Future<void> sendTemplate({
    required List<String> to,
    required String subjectTemplate,
    String? textTemplate,
    String? htmlTemplate,
    Map<String, Object?> vars = const <String, Object?>{},
    String? from,
    List<String> cc = const <String>[],
    List<String> bcc = const <String>[],
    String? replyTo,
    List<MailAttachment> attachments = const <MailAttachment>[],
    Map<String, String> headers = const <String, String>{},
  }) {
    final message = MailMessage(
      from: from ?? defaultFrom,
      to: to,
      cc: cc,
      bcc: bcc,
      replyTo: replyTo,
      subject: renderTemplate(subjectTemplate, vars),
      textBody:
          textTemplate == null ? null : renderTemplate(textTemplate, vars),
      htmlBody:
          htmlTemplate == null ? null : renderHtmlTemplate(htmlTemplate, vars),
      attachments: attachments,
      headers: headers,
    );
    return send(message);
  }

  /// Enqueues [message] onto [queue] (or [jobQueue]) for asynchronous
  /// background delivery.
  Future<JobEnvelope> enqueue(
    MailMessage message, {
    JobQueue? queue,
    int priority = 0,
    Duration delay = Duration.zero,
    int maxAttempts = 3,
  }) {
    final targetQueue = queue ?? jobQueue;
    if (targetQueue == null) {
      throw StateError(
        'MailerService.enqueue() requires a JobQueue passed via queue: '
        'or MailerService(jobQueue: ...).',
      );
    }
    if (!identical(targetQueue, jobQueue)) {
      registerQueueHandler(targetQueue);
    }
    final normalized = _prepareMessage(message);
    return targetQueue.enqueue<MailMessage>(
      queueJobType,
      normalized,
      priority: priority,
      delay: delay,
      maxAttempts: maxAttempts,
    );
  }

  MailMessage _prepareMessage(MailMessage message) {
    final effectiveFrom = message.from ?? defaultFrom;
    if (effectiveFrom == null || effectiveFrom.trim().isEmpty) {
      throw BadRequestException(
        message: 'MailMessage requires "from" or MailerService.defaultFrom.',
        code: 'MISSING_MAIL_SENDER',
      );
    }
    if (message.allRecipients.isEmpty) {
      throw BadRequestException(
        message: 'MailMessage requires at least one recipient.',
        code: 'MISSING_MAIL_RECIPIENT',
      );
    }
    return message.from == effectiveFrom
        ? message
        : message.copyWith(from: effectiveFrom);
  }
}
