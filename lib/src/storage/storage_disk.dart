import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../core/exceptions.dart';
import '../security/security_toolkit.dart';

/// Metadata describing an object stored in any [StorageDisk].
@immutable
class StoredFileMeta {
  /// Creates a [StoredFileMeta].
  StoredFileMeta({
    required this.path,
    required this.sizeBytes,
    this.contentType,
    this.etag,
    this.lastModified,
    Map<String, String> metadata = const <String, String>{},
    this.url,
  }) : metadata = Map<String, String>.unmodifiable(metadata);

  /// Normalized storage key/path relative to the disk root or bucket.
  final String path;

  /// Stored payload size in bytes.
  final int sizeBytes;

  /// Stored MIME content type, if known.
  final String? contentType;

  /// Content hash or remote ETag header value, if available.
  final String? etag;

  /// Last modification timestamp (UTC), if known.
  final DateTime? lastModified;

  /// Custom metadata key-value pairs stored with the object.
  final Map<String, String> metadata;

  /// Optional accessible object URL.
  final String? url;
}

/// Unified object-storage interface allowing seamless switching between
/// [LocalStorageDisk] and S3-compatible remote buckets ([S3CompatibleStorageDisk]).
abstract interface class StorageDisk {
  /// Stores [bytes] at [path], creating intermediate prefixes as needed.
  Future<StoredFileMeta> put(
    String path,
    Uint8List bytes, {
    String? contentType,
    Map<String, String>? metadata,
  });

  /// Reads raw bytes for [path], or returns `null` if the object does not
  /// exist.
  Future<Uint8List?> get(String path);

  /// Returns `true` if an object exists at [path].
  Future<bool> exists(String path);

  /// Deletes the object at [path] if present (no-op when absent).
  Future<void> delete(String path);

  /// Generates a time-limited URL (presigned for S3/R2 or HMAC-signed locally)
  /// granting temporary [method] access to [path].
  Future<String> signedUrl(
    String path, {
    Duration expiresIn = const Duration(minutes: 15),
    String method = 'GET',
  });
}

String _normalizeStorageKey(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || trimmed.contains('\x00')) {
    throw BadRequestException(
      message: 'Storage path cannot be empty or contain null bytes.',
      code: 'INVALID_STORAGE_PATH',
    );
  }
  final normalizedSlashes = trimmed.replaceAll(r'\', '/');
  if (normalizedSlashes.startsWith('/') ||
      RegExp(r'^[A-Za-z]:').hasMatch(normalizedSlashes)) {
    throw BadRequestException(
      message: 'Storage path must be relative: "$rawPath".',
      code: 'PATH_TRAVERSAL',
    );
  }
  final segments = normalizedSlashes
      .split('/')
      .where((String s) => s.isNotEmpty && s != '.')
      .toList(growable: false);
  if (segments.isEmpty || segments.any((String s) => s == '..')) {
    throw BadRequestException(
      message:
          'Storage path contains disallowed traversal segments: "$rawPath".',
      code: 'PATH_TRAVERSAL',
    );
  }
  return segments.join('/');
}

/// Local filesystem-backed [StorageDisk] enforcing strict path-traversal
/// containment inside [rootDirectory] and optional HMAC-signed URLs.
class LocalStorageDisk implements StorageDisk {
  /// Creates a [LocalStorageDisk] rooted at [rootDirectory].
  LocalStorageDisk(
    this.rootDirectory, {
    this.baseUrl,
    this.signingSecret,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    if (rootDirectory.trim().isEmpty) {
      throw ArgumentError.value(
        rootDirectory,
        'rootDirectory',
        'rootDirectory cannot be empty.',
      );
    }
  }

  /// Root directory containing all persisted objects.
  final String rootDirectory;

  /// Optional public base URL prefix (e.g. `'https://cdn.example.com/files'`).
  final String? baseUrl;

  /// Optional HMAC secret used to sign and verify local [signedUrl] links.
  final String? signingSecret;

  final DateTime Function() _clock;

  ({String key, File file}) _resolveTarget(String path) {
    final key = _normalizeStorageKey(path);
    final safeFullPath = SecurityUtils.safePathJoin(
      rootDirectory,
      key.replaceAll('/', p.separator),
    );
    return (key: key, file: File(safeFullPath));
  }

  @override
  Future<StoredFileMeta> put(
    String path,
    Uint8List bytes, {
    String? contentType,
    Map<String, String>? metadata,
  }) async {
    final target = _resolveTarget(path);
    await target.file.parent.create(recursive: true);
    await target.file.writeAsBytes(bytes, flush: true);

    final now = _clock().toUtc();
    return StoredFileMeta(
      path: target.key,
      sizeBytes: bytes.length,
      contentType: contentType,
      etag: SecurityUtils.sha256Hex(bytes),
      lastModified: now,
      metadata: metadata ?? const <String, String>{},
      url: baseUrl == null
          ? target.file.uri.toString()
          : _joinUrl(baseUrl!, target.key),
    );
  }

  @override
  Future<Uint8List?> get(String path) async {
    final target = _resolveTarget(path);
    if (!await target.file.exists()) {
      return null;
    }
    return target.file.readAsBytes();
  }

  @override
  Future<bool> exists(String path) async {
    final target = _resolveTarget(path);
    return target.file.exists();
  }

  @override
  Future<void> delete(String path) async {
    final target = _resolveTarget(path);
    if (await target.file.exists()) {
      await target.file.delete();
    }
  }

  @override
  Future<String> signedUrl(
    String path, {
    Duration expiresIn = const Duration(minutes: 15),
    String method = 'GET',
  }) async {
    if (expiresIn <= Duration.zero) {
      throw ArgumentError.value(
        expiresIn,
        'expiresIn',
        'expiresIn must be positive.',
      );
    }

    final key = _normalizeStorageKey(path);
    final normalizedMethod = method.trim().toUpperCase();
    final expiresAt = _clock().toUtc().add(expiresIn);
    final expiresEpoch = expiresAt.millisecondsSinceEpoch ~/ 1000;

    final canonical = '$normalizedMethod:$key:$expiresEpoch';
    final signature = signingSecret != null
        ? HmacVerifier.fromSecret(signingSecret!).computeHex(canonical)
        : SecurityUtils.sha256StringHex(canonical);

    final prefix = baseUrl ?? '/storage';
    final base = Uri.parse(_joinUrl(prefix, key));
    return base.replace(
      queryParameters: <String, String>{
        ...base.queryParameters,
        'method': normalizedMethod,
        'expires': '$expiresEpoch',
        'signature': signature,
      },
    ).toString();
  }

  /// Verifies a URL produced by [signedUrl] against [signingSecret] and
  /// current time.
  bool verifySignedUrl(
    Uri url, {
    required String path,
    String method = 'GET',
  }) {
    if (signingSecret == null) {
      return false;
    }
    final key = _normalizeStorageKey(path);
    final normalizedMethod = method.trim().toUpperCase();
    final urlMethod = (url.queryParameters['method'] ?? 'GET').toUpperCase();
    if (urlMethod != normalizedMethod) {
      return false;
    }
    final expiresRaw = int.tryParse(url.queryParameters['expires'] ?? '');
    final signature = url.queryParameters['signature'];
    if (expiresRaw == null || signature == null || signature.isEmpty) {
      return false;
    }

    final nowEpoch = _clock().toUtc().millisecondsSinceEpoch ~/ 1000;
    if (nowEpoch > expiresRaw) {
      return false;
    }

    final canonical = '$normalizedMethod:$key:$expiresRaw';
    return HmacVerifier.fromSecret(signingSecret!).verifyHex(
      canonical,
      signature,
    );
  }

  static String _joinUrl(String base, String key) {
    final cleanBase =
        base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    return '$cleanBase/$key';
  }
}

/// Outgoing HTTP request descriptor emitted by [S3CompatibleStorageDisk].
@immutable
class S3HttpRequest {
  /// Creates an [S3HttpRequest].
  const S3HttpRequest({
    required this.method,
    required this.uri,
    this.headers = const <String, String>{},
    this.bodyBytes,
  });

  /// HTTP method (`PUT`, `GET`, `HEAD`, `DELETE`).
  final String method;

  /// Full target URI including bucket and object path.
  final Uri uri;

  /// SigV4-signed request headers.
  final Map<String, String> headers;

  /// Optional payload bytes (for `PUT`).
  final Uint8List? bodyBytes;
}

/// HTTP response returned by [S3HttpExecutor].
@immutable
class S3HttpResponse {
  /// Creates an [S3HttpResponse].
  const S3HttpResponse({
    required this.statusCode,
    this.bodyBytes,
    this.headers = const <String, String>{},
  });

  /// HTTP response status code (`200`, `204`, `404`, etc.).
  final int statusCode;

  /// Response body bytes.
  final Uint8List? bodyBytes;

  /// Lowercase response headers.
  final Map<String, String> headers;
}

/// Injectable HTTP transport callback for [S3CompatibleStorageDisk], enabling
/// network-free deterministic tests.
typedef S3HttpExecutor = Future<S3HttpResponse> Function(S3HttpRequest request);

/// AWS S3, Cloudflare R2, and MinIO compatible [StorageDisk] implementing AWS
/// Signature Version 4 (`AWS4-HMAC-SHA256`) header signing and presigned URLs.
class S3CompatibleStorageDisk implements StorageDisk {
  /// Creates an [S3CompatibleStorageDisk].
  S3CompatibleStorageDisk({
    required Uri endpoint,
    required this.bucket,
    this.region = 'us-east-1',
    required this.accessKey,
    required this.secretKey,
    this.sessionToken,
    this.usePathStyle = true,
    S3HttpExecutor? httpExecutor,
    DateTime Function()? clock,
  })  : endpoint = _normalizeEndpoint(endpoint),
        _httpExecutor = httpExecutor ?? _defaultHttpExecutor,
        _clock = clock ?? DateTime.now {
    if (bucket.trim().isEmpty) {
      throw ArgumentError.value(bucket, 'bucket', 'bucket cannot be empty.');
    }
    if (region.trim().isEmpty) {
      throw ArgumentError.value(region, 'region', 'region cannot be empty.');
    }
    if (accessKey.trim().isEmpty) {
      throw ArgumentError.value(
        accessKey,
        'accessKey',
        'accessKey cannot be empty.',
      );
    }
    if (secretKey.trim().isEmpty) {
      throw ArgumentError.value(
        secretKey,
        'secretKey',
        'secretKey cannot be empty.',
      );
    }
  }

  /// Convenience factory accepting a string [endpoint] URL.
  factory S3CompatibleStorageDisk.parse({
    required String endpoint,
    required String bucket,
    String region = 'us-east-1',
    required String accessKey,
    required String secretKey,
    String? sessionToken,
    bool usePathStyle = true,
    S3HttpExecutor? httpExecutor,
    DateTime Function()? clock,
  }) {
    return S3CompatibleStorageDisk(
      endpoint: Uri.parse(endpoint),
      bucket: bucket,
      region: region,
      accessKey: accessKey,
      secretKey: secretKey,
      sessionToken: sessionToken,
      usePathStyle: usePathStyle,
      httpExecutor: httpExecutor,
      clock: clock,
    );
  }

  /// S3/R2/MinIO service base endpoint URI.
  final Uri endpoint;

  /// Target bucket name.
  final String bucket;

  /// Signing region (e.g. `'us-east-1'` or `'auto'` for Cloudflare R2).
  final String region;

  /// Access key ID.
  final String accessKey;

  /// Secret access key.
  final String secretKey;

  /// Optional temporary STS session token.
  final String? sessionToken;

  /// Whether to send bucket name in path (`https://endpoint/bucket/key`) vs
  /// virtual host (`https://bucket.endpoint/key`). Defaults to `true`.
  final bool usePathStyle;

  final S3HttpExecutor _httpExecutor;
  final DateTime Function() _clock;

  @override
  Future<StoredFileMeta> put(
    String path,
    Uint8List bytes, {
    String? contentType,
    Map<String, String>? metadata,
  }) async {
    final key = _normalizeStorageKey(path);
    final extraHeaders = <String, String>{
      if (contentType != null && contentType.trim().isNotEmpty)
        'content-type': contentType.trim(),
      if (metadata != null)
        for (final entry in metadata.entries)
          'x-amz-meta-${entry.key.trim().toLowerCase()}': entry.value,
    };

    final req = _signHeaderRequest(
      method: 'PUT',
      key: key,
      extraHeaders: extraHeaders,
      bodyBytes: bytes,
    );
    final res = await _httpExecutor(req);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ZestException(
        statusCode: HttpStatus.badGateway,
        code: 'S3_PUT_FAILED',
        message: 'S3 PUT "$key" failed with HTTP status ${res.statusCode}.',
      );
    }

    final now = _clock().toUtc();
    return StoredFileMeta(
      path: key,
      sizeBytes: bytes.length,
      contentType: contentType,
      etag: res.headers['etag']?.replaceAll('"', '') ??
          SecurityUtils.sha256Hex(bytes),
      lastModified: now,
      metadata: metadata ?? const <String, String>{},
      url: req.uri.toString(),
    );
  }

  @override
  Future<Uint8List?> get(String path) async {
    final key = _normalizeStorageKey(path);
    final req = _signHeaderRequest(method: 'GET', key: key);
    final res = await _httpExecutor(req);
    if (res.statusCode == HttpStatus.notFound) {
      return null;
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ZestException(
        statusCode: HttpStatus.badGateway,
        code: 'S3_GET_FAILED',
        message: 'S3 GET "$key" failed with HTTP status ${res.statusCode}.',
      );
    }
    return res.bodyBytes ?? Uint8List(0);
  }

  @override
  Future<bool> exists(String path) async {
    final key = _normalizeStorageKey(path);
    final req = _signHeaderRequest(method: 'HEAD', key: key);
    final res = await _httpExecutor(req);
    if (res.statusCode == HttpStatus.notFound) {
      return false;
    }
    if (res.statusCode >= 200 && res.statusCode < 300) {
      return true;
    }
    throw ZestException(
      statusCode: HttpStatus.badGateway,
      code: 'S3_HEAD_FAILED',
      message: 'S3 HEAD "$key" failed with HTTP status ${res.statusCode}.',
    );
  }

  @override
  Future<void> delete(String path) async {
    final key = _normalizeStorageKey(path);
    final req = _signHeaderRequest(method: 'DELETE', key: key);
    final res = await _httpExecutor(req);
    if (res.statusCode == HttpStatus.notFound ||
        (res.statusCode >= 200 && res.statusCode < 300)) {
      return;
    }
    throw ZestException(
      statusCode: HttpStatus.badGateway,
      code: 'S3_DELETE_FAILED',
      message: 'S3 DELETE "$key" failed with HTTP status ${res.statusCode}.',
    );
  }

  @override
  Future<String> signedUrl(
    String path, {
    Duration expiresIn = const Duration(minutes: 15),
    String method = 'GET',
  }) async {
    final seconds = expiresIn.inSeconds;
    if (seconds < 1 || seconds > 604800) {
      throw RangeError.range(seconds, 1, 604800, 'expiresIn.inSeconds');
    }

    final key = _normalizeStorageKey(path);
    final normalizedMethod = method.trim().toUpperCase();
    final nowUtc = _clock().toUtc();
    final (:dateStamp, :amzDate) = _formatSigV4Dates(nowUtc);
    final credentialScope = '$dateStamp/$region/s3/aws4_request';
    final uri = _buildObjectUri(key);
    final hostHeader = _hostHeaderFor(uri);

    final queryParams = <String, String>{
      'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
      'X-Amz-Credential': '$accessKey/$credentialScope',
      'X-Amz-Date': amzDate,
      'X-Amz-Expires': '$seconds',
      if (sessionToken != null) 'X-Amz-Security-Token': sessionToken!,
      'X-Amz-SignedHeaders': 'host',
    };

    final canonicalQuery = _buildCanonicalQuery(queryParams);
    final signature = _computeSigV4Signature(
      dateStamp: dateStamp,
      amzDate: amzDate,
      credentialScope: credentialScope,
      method: normalizedMethod,
      canonicalPath: _canonicalUriPath(uri),
      canonicalQuery: canonicalQuery,
      canonicalHeaders: 'host:$hostHeader\n',
      signedHeaders: 'host',
      payloadHash: 'UNSIGNED-PAYLOAD',
    );

    final finalQuery = '$canonicalQuery&X-Amz-Signature=$signature';
    return uri.replace(query: finalQuery).toString();
  }

  S3HttpRequest _signHeaderRequest({
    required String method,
    required String key,
    Map<String, String> extraHeaders = const <String, String>{},
    Uint8List? bodyBytes,
  }) {
    final nowUtc = _clock().toUtc();
    final (:dateStamp, :amzDate) = _formatSigV4Dates(nowUtc);
    final credentialScope = '$dateStamp/$region/s3/aws4_request';
    final uri = _buildObjectUri(key);
    final hostHeader = _hostHeaderFor(uri);
    final payloadHash = SecurityUtils.sha256Hex(bodyBytes ?? const <int>[]);

    final headers = <String, String>{
      'host': hostHeader,
      'x-amz-content-sha256': payloadHash,
      'x-amz-date': amzDate,
      if (sessionToken != null) 'x-amz-security-token': sessionToken!,
      for (final entry in extraHeaders.entries)
        entry.key.toLowerCase(): entry.value.trim(),
    };

    final sortedKeys = headers.keys.toList()..sort();
    final canonicalHeaders = sortedKeys
        .map(
            (String k) => '$k:${headers[k]!.replaceAll(RegExp(r'\s+'), ' ')}\n')
        .join();
    final signedHeaders = sortedKeys.join(';');

    final signature = _computeSigV4Signature(
      dateStamp: dateStamp,
      amzDate: amzDate,
      credentialScope: credentialScope,
      method: method.toUpperCase(),
      canonicalPath: _canonicalUriPath(uri),
      canonicalQuery: _buildCanonicalQuery(uri.queryParameters),
      canonicalHeaders: canonicalHeaders,
      signedHeaders: signedHeaders,
      payloadHash: payloadHash,
    );

    final authorization =
        'AWS4-HMAC-SHA256 Credential=$accessKey/$credentialScope, '
        'SignedHeaders=$signedHeaders, Signature=$signature';

    return S3HttpRequest(
      method: method.toUpperCase(),
      uri: uri,
      headers: Map<String, String>.unmodifiable(<String, String>{
        ...headers,
        'authorization': authorization,
      }),
      bodyBytes: bodyBytes,
    );
  }

  String _computeSigV4Signature({
    required String dateStamp,
    required String amzDate,
    required String credentialScope,
    required String method,
    required String canonicalPath,
    required String canonicalQuery,
    required String canonicalHeaders,
    required String signedHeaders,
    required String payloadHash,
  }) {
    final canonicalRequest = <String>[
      method,
      canonicalPath,
      canonicalQuery,
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].join('\n');

    final stringToSign = <String>[
      'AWS4-HMAC-SHA256',
      amzDate,
      credentialScope,
      SecurityUtils.sha256StringHex(canonicalRequest),
    ].join('\n');

    final signingKey = _deriveSigningKey(secretKey, dateStamp, region, 's3');
    return SecurityUtils.bytesToHex(
      Hmac(sha256, signingKey).convert(utf8.encode(stringToSign)).bytes,
    );
  }

  Uri _buildObjectUri(String key) {
    final baseSegments = endpoint.pathSegments
        .where((String s) => s.isNotEmpty)
        .toList(growable: true);
    final keySegments = key.split('/').where((String s) => s.isNotEmpty);

    if (usePathStyle) {
      return endpoint.replace(
        pathSegments: <String>[...baseSegments, bucket, ...keySegments],
      );
    }

    return endpoint.replace(
      host: '$bucket.${endpoint.host}',
      pathSegments: <String>[...baseSegments, ...keySegments],
    );
  }

  static String _hostHeaderFor(Uri uri) {
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    if (uri.hasPort && uri.port != defaultPort) {
      return '${uri.host}:${uri.port}';
    }
    return uri.host;
  }

  static String _canonicalUriPath(Uri uri) {
    if (uri.pathSegments.isEmpty) {
      return '/';
    }
    return '/${uri.pathSegments.map(_awsUriEncode).join('/')}';
  }

  static String _buildCanonicalQuery(Map<String, String> params) {
    if (params.isEmpty) {
      return '';
    }
    final pairs = params.entries
        .map(
          (MapEntry<String, String> e) => MapEntry<String, String>(
              _awsUriEncode(e.key), _awsUriEncode(e.value)),
        )
        .toList()
      ..sort(
        (MapEntry<String, String> a, MapEntry<String, String> b) =>
            a.key.compareTo(b.key),
      );
    return pairs
        .map((MapEntry<String, String> e) => '${e.key}=${e.value}')
        .join('&');
  }

  static String _awsUriEncode(String input) {
    final bytes = utf8.encode(input);
    final out = StringBuffer();
    for (final b in bytes) {
      final isUnreserved = (b >= 0x41 && b <= 0x5A) ||
          (b >= 0x61 && b <= 0x7A) ||
          (b >= 0x30 && b <= 0x39) ||
          b == 0x2D || // '-'
          b == 0x5F || // '_'
          b == 0x2E || // '.'
          b == 0x7E; // '~'
      if (isUnreserved) {
        out.writeCharCode(b);
      } else {
        out.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    return out.toString();
  }

  static ({String dateStamp, String amzDate}) _formatSigV4Dates(DateTime utc) {
    String p2(int n) => n.toString().padLeft(2, '0');
    final y = utc.year.toString().padLeft(4, '0');
    final m = p2(utc.month);
    final d = p2(utc.day);
    final hh = p2(utc.hour);
    final mm = p2(utc.minute);
    final ss = p2(utc.second);
    final dateStamp = '$y$m$d';
    return (dateStamp: dateStamp, amzDate: '${dateStamp}T$hh$mm${ss}Z');
  }

  static List<int> _deriveSigningKey(
    String secret,
    String dateStamp,
    String region,
    String service,
  ) {
    final kDate = Hmac(sha256, utf8.encode('AWS4$secret'))
        .convert(utf8.encode(dateStamp))
        .bytes;
    final kRegion = Hmac(sha256, kDate).convert(utf8.encode(region)).bytes;
    final kService = Hmac(sha256, kRegion).convert(utf8.encode(service)).bytes;
    return Hmac(sha256, kService).convert(utf8.encode('aws4_request')).bytes;
  }

  static Uri _normalizeEndpoint(Uri endpoint) {
    if (!endpoint.hasScheme || endpoint.host.isEmpty) {
      throw ArgumentError.value(
        endpoint,
        'endpoint',
        'S3 endpoint must include scheme and host.',
      );
    }
    return endpoint;
  }

  static Future<S3HttpResponse> _defaultHttpExecutor(S3HttpRequest req) async {
    final client = HttpClient();
    try {
      final request = await client.openUrl(req.method, req.uri);
      req.headers.forEach((String k, String v) {
        if (k != HttpHeaders.hostHeader) {
          request.headers.set(k, v);
        }
      });
      final body = req.bodyBytes;
      if (body != null && body.isNotEmpty) {
        request.contentLength = body.length;
        request.add(body);
      } else if (req.method == 'PUT') {
        request.contentLength = 0;
      }
      final response = await request.close();
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response) {
        builder.add(chunk);
      }
      final respHeaders = <String, String>{};
      response.headers.forEach((String name, List<String> values) {
        if (values.isNotEmpty) {
          respHeaders[name.toLowerCase()] = values.first;
        }
      });
      return S3HttpResponse(
        statusCode: response.statusCode,
        bodyBytes: builder.takeBytes(),
        headers: respHeaders,
      );
    } finally {
      client.close(force: true);
    }
  }
}
