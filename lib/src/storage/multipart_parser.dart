import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../core/exceptions.dart';
import '../http/request.dart';

/// Security and validation limits enforced by [MultipartParser] and
/// `req.readMultipart(...)`.
@immutable
class MultipartOptions {
  /// Creates [MultipartOptions].
  const MultipartOptions({
    this.maxTotalBytes = ZestRequest.defaultMaxBodyBytes,
    this.maxFileBytes,
    this.maxFiles,
    this.maxFields,
    this.allowedMimeTypes,
    this.allowedExtensions,
  });

  /// Maximum total multipart request body size in bytes (defaults to `10 MiB`).
  final int maxTotalBytes;

  /// Optional maximum size per uploaded file in bytes (`413` if exceeded).
  final int? maxFileBytes;

  /// Optional maximum number of uploaded file parts allowed (`400` if exceeded).
  final int? maxFiles;

  /// Optional maximum number of text form fields allowed (`400` if exceeded).
  final int? maxFields;

  /// Optional whitelist of MIME types (e.g. `{'image/png', 'image/*'}`).
  final Set<String>? allowedMimeTypes;

  /// Optional whitelist of file extensions (with or without leading `.`, e.g.
  /// `{'png', '.jpg'}`).
  final Set<String>? allowedExtensions;
}

/// Raw parsed part extracted from a `multipart/form-data` payload.
@immutable
class MultipartPart {
  /// Creates a [MultipartPart].
  MultipartPart({
    required this.name,
    this.fileName,
    this.contentType,
    required Map<String, String> headers,
    required Uint8List bytes,
  })  : headers = Map<String, String>.unmodifiable(headers),
        bytes = Uint8List.fromList(bytes);

  /// Form control name declared in `Content-Disposition`.
  final String name;

  /// Sanitized basename of the uploaded file, or `null` for text fields.
  final String? fileName;

  /// Normalized part `Content-Type` (without charset/parameters), or `null`.
  final String? contentType;

  /// Unmodifiable lowercase map of part headers.
  final Map<String, String> headers;

  /// Raw part payload bytes.
  final Uint8List bytes;

  /// Whether this part represents an uploaded file (`fileName != null`).
  bool get isFile => fileName != null;
}

/// Typed uploaded file extracted from `multipart/form-data`.
@immutable
class UploadedFile {
  /// Creates an [UploadedFile].
  UploadedFile({
    required this.fieldName,
    required this.fileName,
    this.contentType,
    required Uint8List bytes,
  }) : bytes = Uint8List.fromList(bytes);

  /// Multipart form field name (for example `'avatar'`).
  final String fieldName;

  /// Sanitized original file name (directory segments stripped).
  final String fileName;

  /// Optional MIME content type (for example `'image/png'`).
  final String? contentType;

  /// Raw uploaded binary bytes.
  final Uint8List bytes;

  /// Uploaded payload size in bytes.
  int get sizeBytes => bytes.length;

  /// Lowercase file extension including leading `.` (e.g. `'.png'`), or `null`.
  String? get extension {
    final dot = fileName.lastIndexOf('.');
    if (dot <= 0 || dot == fileName.length - 1) {
      return null;
    }
    return fileName.substring(dot).toLowerCase();
  }
}

/// Parsed multipart form result separating text [fields] from binary [files].
@immutable
class MultipartParseResult {
  /// Creates a [MultipartParseResult].
  MultipartParseResult({
    required Map<String, String> fields,
    required Map<String, List<String>> fieldValues,
    required List<UploadedFile> files,
    required List<MultipartPart> parts,
  })  : fields = Map<String, String>.unmodifiable(fields),
        fieldValues = Map<String, List<String>>.unmodifiable(
          fieldValues.map(
            (String k, List<String> v) =>
                MapEntry<String, List<String>>(k, List<String>.unmodifiable(v)),
          ),
        ),
        files = List<UploadedFile>.unmodifiable(files),
        parts = List<MultipartPart>.unmodifiable(parts);

  /// First (or latest) string value for each text form field.
  final Map<String, String> fields;

  /// Multi-value map preserving repeated text form fields.
  final Map<String, List<String>> fieldValues;

  /// Ordered list of uploaded files.
  final List<UploadedFile> files;

  /// All parsed raw multipart sections (both fields and files).
  final List<MultipartPart> parts;

  /// Returns the first uploaded file matching [fieldName], or `null`.
  UploadedFile? file(String fieldName) {
    for (final item in files) {
      if (item.fieldName == fieldName) {
        return item;
      }
    }
    return null;
  }

  /// Returns every uploaded file matching [fieldName].
  List<UploadedFile> filesFor(String fieldName) {
    return List<UploadedFile>.unmodifiable(
      files.where((UploadedFile item) => item.fieldName == fieldName),
    );
  }
}

/// Binary-safe RFC 7578 `multipart/form-data` parser enforcing size, count,
/// MIME type, and file extension constraints without external dependencies.
abstract final class MultipartParser {
  static final RegExp _boundaryPattern = RegExp(
    r'(?:^|;)\s*boundary=(?:"([^"]+)"|([^\s;]+))',
    caseSensitive: false,
  );

  /// Extracts and validates the multipart boundary string from [contentType].
  static String extractBoundary(String? contentType) {
    if (contentType == null || contentType.trim().isEmpty) {
      throw BadRequestException(
        message: 'Missing Content-Type header for multipart/form-data request.',
        code: 'MISSING_CONTENT_TYPE',
      );
    }
    final mediaType = contentType.split(';').first.trim().toLowerCase();
    if (mediaType != 'multipart/form-data') {
      throw BadRequestException(
        message:
            'Expected Content-Type "multipart/form-data", got "$mediaType".',
        code: 'INVALID_CONTENT_TYPE',
      );
    }
    final match = _boundaryPattern.firstMatch(contentType);
    final rawBoundary = (match?.group(1) ?? match?.group(2))?.trim();
    if (rawBoundary == null || rawBoundary.isEmpty) {
      throw BadRequestException(
        message: 'Missing multipart boundary parameter in Content-Type header.',
        code: 'MISSING_MULTIPART_BOUNDARY',
      );
    }
    return rawBoundary;
  }

  /// Parses [bodyBytes] using the boundary from [contentType] and enforces
  /// [options].
  static MultipartParseResult parse({
    required String? contentType,
    required Uint8List bodyBytes,
    MultipartOptions options = const MultipartOptions(),
  }) {
    RangeError.checkNotNegative(options.maxTotalBytes, 'maxTotalBytes');
    if (bodyBytes.length > options.maxTotalBytes) {
      throw ZestException(
        statusCode: HttpStatus.requestEntityTooLarge,
        code: 'PAYLOAD_TOO_LARGE',
        message:
            'Multipart request exceeds maximum size of ${options.maxTotalBytes} bytes.',
        details: <String, dynamic>{'maxTotalBytes': options.maxTotalBytes},
      );
    }

    final boundary = extractBoundary(contentType);
    final delimiter = Uint8List.fromList(utf8.encode('--$boundary'));
    final crlfDelimiter = Uint8List.fromList(<int>[0x0d, 0x0a, ...delimiter]);
    final lfDelimiter = Uint8List.fromList(<int>[0x0a, ...delimiter]);

    final normalizedAllowedMimes = options.allowedMimeTypes
        ?.map((String m) => m.trim().toLowerCase())
        .where((String m) => m.isNotEmpty)
        .toSet();
    final normalizedAllowedExts = options.allowedExtensions
        ?.map(_normalizeExtension)
        .where((String e) => e.isNotEmpty)
        .toSet();

    var pos = _indexOfBytes(bodyBytes, delimiter, 0);
    if (pos < 0) {
      throw BadRequestException(
        message: 'Malformed multipart payload: opening boundary not found.',
        code: 'MALFORMED_MULTIPART',
      );
    }
    pos += delimiter.length;

    final fields = <String, String>{};
    final fieldValues = <String, List<String>>{};
    final files = <UploadedFile>[];
    final parts = <MultipartPart>[];
    var foundClosingBoundary = false;

    while (pos < bodyBytes.length) {
      if (pos + 1 < bodyBytes.length &&
          bodyBytes[pos] == 0x2d &&
          bodyBytes[pos + 1] == 0x2d) {
        foundClosingBoundary = true;
        break;
      }

      if (pos + 1 < bodyBytes.length &&
          bodyBytes[pos] == 0x0d &&
          bodyBytes[pos + 1] == 0x0a) {
        pos += 2;
      } else if (bodyBytes[pos] == 0x0a) {
        pos += 1;
      } else {
        throw BadRequestException(
          message: 'Malformed line ending after multipart boundary.',
          code: 'MALFORMED_MULTIPART',
        );
      }

      final (:headerEnd, :separatorLen) = _findHeaderEnd(bodyBytes, pos);
      if (headerEnd < 0) {
        throw BadRequestException(
          message: 'Missing header terminator in multipart section.',
          code: 'MALFORMED_MULTIPART',
        );
      }

      final headerBytes = Uint8List.sublistView(bodyBytes, pos, headerEnd);
      final partHeaders = _parsePartHeaders(headerBytes);
      final bodyStart = headerEnd + separatorLen;

      var nextBoundaryIdx = _indexOfBytes(bodyBytes, crlfDelimiter, bodyStart);
      var lineBreakLen = 2;
      if (nextBoundaryIdx < 0) {
        nextBoundaryIdx = _indexOfBytes(bodyBytes, lfDelimiter, bodyStart);
        lineBreakLen = 1;
      }
      if (nextBoundaryIdx < 0) {
        throw BadRequestException(
          message: 'Truncated multipart payload: missing boundary terminator.',
          code: 'MALFORMED_MULTIPART',
        );
      }

      final partBytes = Uint8List.fromList(
        Uint8List.sublistView(bodyBytes, bodyStart, nextBoundaryIdx),
      );
      pos = nextBoundaryIdx + lineBreakLen + delimiter.length;

      final disposition = partHeaders['content-disposition'];
      if (disposition == null ||
          !disposition.toLowerCase().contains('form-data')) {
        throw BadRequestException(
          message:
              'Multipart section is missing Content-Disposition form-data.',
          code: 'MALFORMED_MULTIPART',
        );
      }

      final fieldName = _extractDispositionParam(disposition, 'name');
      if (fieldName == null || fieldName.isEmpty) {
        throw BadRequestException(
          message: 'Multipart section Content-Disposition is missing "name".',
          code: 'MALFORMED_MULTIPART',
        );
      }

      final rawFileName = _extractDispositionFileName(disposition);
      final cleanFileName =
          rawFileName == null ? null : _sanitizeFileName(rawFileName);
      final rawPartCt = partHeaders['content-type'];
      final normalizedPartCt = rawPartCt?.split(';').first.trim().toLowerCase();

      final part = MultipartPart(
        name: fieldName,
        fileName: cleanFileName,
        contentType: normalizedPartCt,
        headers: partHeaders,
        bytes: partBytes,
      );
      parts.add(part);

      if (cleanFileName != null) {
        if (options.maxFiles != null && files.length >= options.maxFiles!) {
          throw BadRequestException(
            message:
                'Uploaded file count exceeds maximum of ${options.maxFiles}.',
            code: 'TOO_MANY_FILES',
            details: <String, dynamic>{'maxFiles': options.maxFiles},
          );
        }
        if (options.maxFileBytes != null &&
            partBytes.length > options.maxFileBytes!) {
          throw ZestException(
            statusCode: HttpStatus.requestEntityTooLarge,
            code: 'FILE_TOO_LARGE',
            message:
                'File "$cleanFileName" exceeds maximum size of ${options.maxFileBytes} bytes.',
            details: <String, dynamic>{
              'fileName': cleanFileName,
              'maxFileBytes': options.maxFileBytes,
            },
          );
        }
        if (normalizedAllowedMimes != null &&
            !_isMimeAllowed(normalizedPartCt, normalizedAllowedMimes)) {
          throw BadRequestException(
            message:
                'File "$cleanFileName" MIME type "${normalizedPartCt ?? 'unknown'}" is not allowed.',
            code: 'DISALLOWED_MIME_TYPE',
            details: <String, dynamic>{
              'fileName': cleanFileName,
              'contentType': normalizedPartCt,
            },
          );
        }
        final uploaded = UploadedFile(
          fieldName: fieldName,
          fileName: cleanFileName,
          contentType: normalizedPartCt,
          bytes: partBytes,
        );
        if (normalizedAllowedExts != null) {
          final ext = uploaded.extension;
          if (ext == null || !normalizedAllowedExts.contains(ext)) {
            throw BadRequestException(
              message: 'File "$cleanFileName" extension is not allowed.',
              code: 'DISALLOWED_FILE_EXTENSION',
              details: <String, dynamic>{
                'fileName': cleanFileName,
                'extension': ext,
              },
            );
          }
        }
        files.add(uploaded);
      } else {
        if (options.maxFields != null &&
            fieldValues.length >= options.maxFields! &&
            !fieldValues.containsKey(fieldName)) {
          throw BadRequestException(
            message:
                'Form field count exceeds maximum of ${options.maxFields}.',
            code: 'TOO_MANY_FIELDS',
          );
        }
        final String textValue;
        try {
          textValue = utf8.decode(partBytes);
        } on FormatException catch (error) {
          throw BadRequestException(
            message: 'Multipart field "$fieldName" contains invalid UTF-8.',
            code: 'INVALID_FIELD_ENCODING',
            cause: error,
          );
        }
        fields[fieldName] = textValue;
        fieldValues.putIfAbsent(fieldName, () => <String>[]).add(textValue);
      }
    }

    if (!foundClosingBoundary) {
      throw BadRequestException(
        message: 'Malformed multipart payload: missing closing boundary.',
        code: 'MALFORMED_MULTIPART',
      );
    }

    return MultipartParseResult(
      fields: fields,
      fieldValues: fieldValues,
      files: files,
      parts: parts,
    );
  }

  static int _indexOfBytes(Uint8List haystack, Uint8List needle, int start) {
    if (needle.isEmpty) {
      return start;
    }
    final limit = haystack.length - needle.length;
    final first = needle[0];
    for (var i = start; i <= limit; i++) {
      if (haystack[i] != first) {
        continue;
      }
      var matched = true;
      for (var j = 1; j < needle.length; j++) {
        if (haystack[i + j] != needle[j]) {
          matched = false;
          break;
        }
      }
      if (matched) {
        return i;
      }
    }
    return -1;
  }

  static ({int headerEnd, int separatorLen}) _findHeaderEnd(
    Uint8List bytes,
    int start,
  ) {
    for (var i = start; i + 1 < bytes.length; i++) {
      if (i + 3 < bytes.length &&
          bytes[i] == 0x0d &&
          bytes[i + 1] == 0x0a &&
          bytes[i + 2] == 0x0d &&
          bytes[i + 3] == 0x0a) {
        return (headerEnd: i, separatorLen: 4);
      }
      if (bytes[i] == 0x0a && bytes[i + 1] == 0x0a) {
        return (headerEnd: i, separatorLen: 2);
      }
    }
    return (headerEnd: -1, separatorLen: 0);
  }

  static Map<String, String> _parsePartHeaders(Uint8List headerBytes) {
    final text = utf8.decode(headerBytes, allowMalformed: true);
    final lines = const LineSplitter().convert(text);
    final headers = <String, String>{};
    for (final line in lines) {
      final colonIdx = line.indexOf(':');
      if (colonIdx <= 0) {
        continue;
      }
      final key = line.substring(0, colonIdx).trim().toLowerCase();
      final val = line.substring(colonIdx + 1).trim();
      headers[key] = val;
    }
    return headers;
  }

  static String? _extractDispositionParam(String disposition, String param) {
    final pattern = RegExp(
      '(?:^|;)\\s*${RegExp.escape(param)}=(?:"([^"]*)"|([^;\\s]*))',
      caseSensitive: false,
    );
    final match = pattern.firstMatch(disposition);
    if (match == null) {
      return null;
    }
    return match.group(1) ?? match.group(2);
  }

  static String? _extractDispositionFileName(String disposition) {
    final extMatch = RegExp(
      r"(?:^|;)\s*filename\*=[^']*'[^']*'([^;\s]+)",
      caseSensitive: false,
    ).firstMatch(disposition);
    if (extMatch != null) {
      try {
        return Uri.decodeComponent(extMatch.group(1)!);
      } on ArgumentError {
        return extMatch.group(1)!;
      }
    }
    return _extractDispositionParam(disposition, 'filename');
  }

  static String _sanitizeFileName(String raw) {
    final normalized = raw.replaceAll(r'\', '/');
    final base = normalized.split('/').last.replaceAll('\x00', '').trim();
    return base.isEmpty ? 'upload.bin' : base;
  }

  static String _normalizeExtension(String raw) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty) {
      return '';
    }
    return trimmed.startsWith('.') ? trimmed : '.$trimmed';
  }

  static bool _isMimeAllowed(String? actualMime, Set<String> allowed) {
    if (actualMime == null || actualMime.isEmpty) {
      return false;
    }
    if (allowed.contains('*/*') || allowed.contains(actualMime)) {
      return true;
    }
    final slash = actualMime.indexOf('/');
    if (slash > 0) {
      final typeWildcard = '${actualMime.substring(0, slash)}/*';
      if (allowed.contains(typeWildcard)) {
        return true;
      }
    }
    return false;
  }
}

/// Multipart parsing ergonomics directly on [ZestRequest].
extension ZestRequestMultipartExtension on ZestRequest {
  /// Reads and validates a `multipart/form-data` payload from `this` request.
  Future<MultipartParseResult> readMultipart([
    MultipartOptions options = const MultipartOptions(),
  ]) async {
    enforceMaxBodyBytes(options.maxTotalBytes);
    final bodyBytes = await readBytes();
    return MultipartParser.parse(
      contentType: header(HttpHeaders.contentTypeHeader),
      bodyBytes: bodyBytes,
      options: options,
    );
  }
}
