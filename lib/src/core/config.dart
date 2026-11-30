import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

/// Supported runtime environments for a Zest application.
enum ZestEnv {
  /// Local development environment.
  dev('dev'),

  /// Pre-production staging environment.
  staging('staging'),

  /// Production environment.
  prod('prod');

  const ZestEnv(this.value);

  /// Canonical short identifier (`dev`, `staging`, or `prod`).
  final String value;

  /// Whether this environment is [ZestEnv.dev].
  bool get isDev => this == ZestEnv.dev;

  /// Whether this environment is [ZestEnv.staging].
  bool get isStaging => this == ZestEnv.staging;

  /// Whether this environment is [ZestEnv.prod].
  bool get isProd => this == ZestEnv.prod;

  /// Parses [raw] case-insensitively into a [ZestEnv].
  ///
  /// Accepts `dev`/`development`, `staging`/`stage`, and `prod`/`production`.
  static ZestEnv parse(String raw, {String key = 'APP_ENV'}) {
    return switch (raw.trim().toLowerCase()) {
      'dev' || 'development' => ZestEnv.dev,
      'staging' || 'stage' => ZestEnv.staging,
      'prod' || 'production' => ZestEnv.prod,
      _ => throw ZestConfigException(
          'Invalid environment "$raw". Expected one of: dev, staging, prod.',
          key: key,
        ),
    };
  }
}

/// Thrown when required configuration is missing or cannot be parsed.
@immutable
class ZestConfigException implements Exception {
  /// Creates a [ZestConfigException] describing a configuration failure.
  const ZestConfigException(this.message, {this.key, this.cause});

  /// Human-readable description of the configuration failure.
  final String message;

  /// Optional configuration key associated with the failure.
  final String? key;

  /// Optional underlying cause.
  final Object? cause;

  @override
  String toString() {
    final keySuffix = key == null ? '' : ' [$key]';
    return 'ZestConfigException$keySuffix: $message';
  }
}

/// High-performance, immutable, layered configuration loader for Zest.
///
/// Values are resolved once at construction time using strict precedence
/// (highest to lowest):
/// 1. Programmatic `overrides`
/// 2. Process `environment` (defaults to `Platform.environment`)
/// 3. Parsed `.env` file entries
@immutable
class ZestConfig {
  /// Creates a [ZestConfig] from explicit configuration layers.
  ///
  /// Defaults [environment] to `Platform.environment` when omitted.
  ZestConfig({
    Map<String, String> dotEnv = const <String, String>{},
    Map<String, String>? environment,
    Map<String, String> overrides = const <String, String>{},
  }) : this._merged(
          dotEnv: Map<String, String>.unmodifiable(dotEnv),
          environment: Map<String, String>.unmodifiable(
            environment ?? Platform.environment,
          ),
          overrides: Map<String, String>.unmodifiable(overrides),
        );

  ZestConfig._merged({
    required Map<String, String> dotEnv,
    required Map<String, String> environment,
    required Map<String, String> overrides,
  })  : _dotEnv = dotEnv,
        _environment = environment,
        _overrides = overrides,
        _values = Map<String, String>.unmodifiable(<String, String>{
          ...dotEnv,
          ...environment,
          ...overrides,
        });

  /// Creates an empty [ZestConfig] without reading `Platform.environment`.
  factory ZestConfig.empty({
    Map<String, String> overrides = const <String, String>{},
  }) {
    return ZestConfig(
      environment: const <String, String>{},
      overrides: overrides,
    );
  }

  /// Creates a [ZestConfig] from raw `.env` formatted [envContent].
  factory ZestConfig.fromEnvContent(
    String envContent, {
    Map<String, String>? environment,
    Map<String, String> overrides = const <String, String>{},
  }) {
    return ZestConfig(
      dotEnv: parseDotEnv(envContent),
      environment: environment,
      overrides: overrides,
    );
  }

  /// Loads configuration from an optional `.env` file on disk,
  /// `Platform.environment` (or injected [environment]), and [overrides].
  ///
  /// Throws [ZestConfigException] when [requireEnvFile] is `true` and
  /// [envFilePath] does not exist, or when the file cannot be read or parsed.
  factory ZestConfig.load({
    String? envFilePath = '.env',
    bool requireEnvFile = false,
    Map<String, String>? environment,
    Map<String, String> overrides = const <String, String>{},
  }) {
    var dotEnvValues = const <String, String>{};
    if (envFilePath != null && envFilePath.isNotEmpty) {
      final normalizedPath = p.normalize(envFilePath);
      final file = File(normalizedPath);
      if (file.existsSync()) {
        try {
          dotEnvValues = parseDotEnv(file.readAsStringSync());
        } on FileSystemException catch (error) {
          throw ZestConfigException(
            'Failed to read env file "$normalizedPath": ${error.message}',
            cause: error,
          );
        }
      } else if (requireEnvFile) {
        throw ZestConfigException(
          'Required env file not found at "$normalizedPath".',
        );
      }
    }

    return ZestConfig(
      dotEnv: dotEnvValues,
      environment: environment,
      overrides: overrides,
    );
  }

  /// Default server bind host (`0.0.0.0`).
  static const String defaultHost = '0.0.0.0';

  /// Default server listen port (`8080`).
  static const int defaultPort = 8080;

  /// Default runtime environment ([ZestEnv.dev]).
  static const ZestEnv defaultEnv = ZestEnv.dev;

  /// Default worker isolate count (`1`).
  static const int defaultIsolates = 1;

  /// Default graceful shutdown timeout (`10 seconds`).
  static const Duration defaultShutdownTimeout = Duration(seconds: 10);

  final Map<String, String> _dotEnv;
  final Map<String, String> _environment;
  final Map<String, String> _overrides;
  final Map<String, String> _values;

  /// Server bind host resolved from `HOST` (defaults to [defaultHost]).
  late final String host = _resolveHost();

  /// Server listen port resolved from `PORT` (defaults to [defaultPort]).
  late final int port = _resolvePort();

  /// Runtime environment resolved from `ZEST_ENV`, `APP_ENV`, or `ENV`
  /// (defaults to [defaultEnv]).
  late final ZestEnv env = _resolveEnv();

  /// Whether [env] is [ZestEnv.prod] (`prod` / `production`).
  bool get isProduction => env.isProd;

  /// Whether [env] is [ZestEnv.staging] (`staging` / `stage`).
  bool get isStaging => env.isStaging;

  /// Whether [env] is [ZestEnv.dev] (`dev` / `development`).
  bool get isDevelopment => env.isDev;

  /// Worker isolate count resolved from `ZEST_ISOLATES` or `ISOLATES`
  /// (defaults to [defaultIsolates]).
  late final int isolates = _resolveIsolates();

  /// Graceful shutdown timeout resolved from `SHUTDOWN_TIMEOUT` or
  /// `SHUTDOWN_TIMEOUT_MS` (defaults to [defaultShutdownTimeout]).
  late final Duration shutdownTimeout = _resolveShutdownTimeout();

  /// Returns a derived [ZestConfig] with [overrides] merged on top of existing
  /// overrides.
  ZestConfig copyWithOverrides(Map<String, String> overrides) {
    return ZestConfig(
      dotEnv: _dotEnv,
      environment: _environment,
      overrides: <String, String>{..._overrides, ...overrides},
    );
  }

  /// Returns `true` when [key] is present in the resolved configuration.
  bool containsKey(String key) => _values.containsKey(key);

  /// Returns an unmodifiable snapshot of all resolved key-value pairs.
  Map<String, String> toMap() => _values;

  /// Returns the string value for [key], or [defaultValue] if absent.
  String? getString(String key, {String? defaultValue}) {
    return _values[key] ?? defaultValue;
  }

  /// Returns the non-empty string value for [key], throwing
  /// [ZestConfigException] if missing or whitespace-only.
  String getRequiredString(String key) {
    final value = _values[key];
    if (value == null || value.trim().isEmpty) {
      throw ZestConfigException(
        'Missing required configuration key "$key".',
        key: key,
      );
    }
    return value;
  }

  /// Returns the integer value for [key], or [defaultValue] if absent.
  int? getInt(String key, {int? defaultValue}) {
    final raw = _values[key];
    if (raw == null) {
      return defaultValue;
    }
    return _parseInt(key, raw);
  }

  /// Returns the required integer value for [key].
  int getRequiredInt(String key) => _parseInt(key, getRequiredString(key));

  /// Returns the floating-point value for [key], or [defaultValue] if absent.
  double? getDouble(String key, {double? defaultValue}) {
    final raw = _values[key];
    if (raw == null) {
      return defaultValue;
    }
    return _parseDouble(key, raw);
  }

  /// Returns the required floating-point value for [key].
  double getRequiredDouble(String key) =>
      _parseDouble(key, getRequiredString(key));

  /// Returns the boolean value for [key], or [defaultValue] if absent.
  ///
  /// Accepts `true`/`1`/`yes`/`on` and `false`/`0`/`no`/`off`
  /// (case-insensitive).
  bool? getBool(String key, {bool? defaultValue}) {
    final raw = _values[key];
    if (raw == null) {
      return defaultValue;
    }
    return _parseBool(key, raw);
  }

  /// Returns the required boolean value for [key].
  bool getRequiredBool(String key) => _parseBool(key, getRequiredString(key));

  /// Returns a [Duration] parsed from [key], or [defaultValue] if absent.
  ///
  /// Supports `<n>ms`, `<n>s`, `<n>m`, `<n>h`, or plain integer seconds.
  Duration? getDuration(String key, {Duration? defaultValue}) {
    final raw = _values[key];
    if (raw == null) {
      return defaultValue;
    }
    return _parseDuration(key, raw);
  }

  String _resolveHost() {
    final raw = _values['HOST'];
    if (raw == null) {
      return defaultHost;
    }
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      throw const ZestConfigException(
        'Configuration key "HOST" cannot be empty.',
        key: 'HOST',
      );
    }
    return trimmed;
  }

  int _resolvePort() {
    final value = getInt('PORT', defaultValue: defaultPort) ?? defaultPort;
    if (value < 0 || value > 65535) {
      throw ZestConfigException(
        'Invalid port "$value". Must be between 0 and 65535.',
        key: 'PORT',
      );
    }
    return value;
  }

  ZestEnv _resolveEnv() {
    final match = _resolveFirstKey(
      const <String>['ZEST_ENV', 'APP_ENV', 'ENV'],
    );
    if (match == null) {
      return defaultEnv;
    }
    return ZestEnv.parse(match.value, key: match.key);
  }

  int _resolveIsolates() {
    final match = _resolveFirstKey(
      const <String>['ZEST_ISOLATES', 'ISOLATES'],
    );
    if (match == null) {
      return defaultIsolates;
    }
    final count = _parseInt(match.key, match.value);
    if (count < 1) {
      throw ZestConfigException(
        'Isolate count must be at least 1, got "$count".',
        key: match.key,
      );
    }
    return count;
  }

  Duration _resolveShutdownTimeout() {
    final match = _resolveFirstKey(
      const <String>['SHUTDOWN_TIMEOUT', 'SHUTDOWN_TIMEOUT_MS'],
    );
    if (match == null) {
      return defaultShutdownTimeout;
    }
    if (match.key == 'SHUTDOWN_TIMEOUT_MS') {
      final ms = _parseInt(match.key, match.value);
      if (ms < 0) {
        throw ZestConfigException(
          'Shutdown timeout cannot be negative: "$ms".',
          key: match.key,
        );
      }
      return Duration(milliseconds: ms);
    }
    final duration = _parseDuration(match.key, match.value);
    if (duration.isNegative) {
      throw ZestConfigException(
        'Shutdown timeout cannot be negative: "${match.value}".',
        key: match.key,
      );
    }
    return duration;
  }

  /// Resolves key aliases per layer so higher-precedence layers always win.
  MapEntry<String, String>? _resolveFirstKey(List<String> keys) {
    for (final layer in <Map<String, String>>[
      _overrides,
      _environment,
      _dotEnv,
    ]) {
      for (final key in keys) {
        final value = layer[key];
        if (value != null) {
          return MapEntry<String, String>(key, value);
        }
      }
    }
    return null;
  }

  static int _parseInt(String key, String raw) {
    final parsed = int.tryParse(raw.trim());
    if (parsed == null) {
      throw ZestConfigException(
        'Expected integer for "$key", got "$raw".',
        key: key,
      );
    }
    return parsed;
  }

  static double _parseDouble(String key, String raw) {
    final parsed = double.tryParse(raw.trim());
    if (parsed == null || !parsed.isFinite) {
      throw ZestConfigException(
        'Expected finite number for "$key", got "$raw".',
        key: key,
      );
    }
    return parsed;
  }

  static bool _parseBool(String key, String raw) {
    return switch (raw.trim().toLowerCase()) {
      'true' || '1' || 'yes' || 'on' => true,
      'false' || '0' || 'no' || 'off' => false,
      _ => throw ZestConfigException(
          'Expected boolean for "$key", got "$raw".',
          key: key,
        ),
    };
  }

  static Duration _parseDuration(String key, String raw) {
    final normalized = raw.trim().toLowerCase();
    if (normalized.isEmpty) {
      throw ZestConfigException(
        'Expected duration for "$key", got empty string.',
        key: key,
      );
    }

    const units = <String, int>{
      'ms': 1,
      's': Duration.millisecondsPerSecond,
      'm': Duration.millisecondsPerMinute,
      'h': Duration.millisecondsPerHour,
    };

    for (final entry in units.entries) {
      if (normalized.endsWith(entry.key)) {
        final numeric = normalized
            .substring(0, normalized.length - entry.key.length)
            .trim();
        final amount = int.tryParse(numeric);
        if (amount == null) {
          throw ZestConfigException(
            'Expected duration for "$key", got "$raw".',
            key: key,
          );
        }
        return Duration(milliseconds: amount * entry.value);
      }
    }

    final seconds = int.tryParse(normalized);
    if (seconds == null) {
      throw ZestConfigException(
        'Expected duration for "$key", got "$raw".',
        key: key,
      );
    }
    return Duration(seconds: seconds);
  }

  /// Parses `.env` formatted text into key-value pairs with zero external
  /// dependencies.
  static Map<String, String> parseDotEnv(String content) {
    return _DotEnvParser(content).parse();
  }
}

final class _DotEnvParser {
  _DotEnvParser(String input)
      : _source = input.startsWith('\uFEFF') ? input.substring(1) : input;

  final String _source;
  int _index = 0;
  int _line = 1;

  bool get _isAtEnd => _index >= _source.length;

  Map<String, String> parse() {
    final result = <String, String>{};

    while (!_isAtEnd) {
      _skipBlankLinesAndComments();
      if (_isAtEnd) {
        break;
      }

      final entryLine = _line;
      _consumeOptionalExportPrefix();

      final key = _readKey(entryLine);
      final value = _readValue(key, entryLine);
      result[key] = value;
    }

    return Map<String, String>.unmodifiable(result);
  }

  void _skipBlankLinesAndComments() {
    while (!_isAtEnd) {
      _skipHorizontalWhitespace();
      if (_isAtEnd) {
        return;
      }
      final ch = _source[_index];
      if (ch == '\r' || ch == '\n') {
        _consumeLineBreak();
        continue;
      }
      if (ch == '#') {
        _skipToLineEnd();
        _consumeLineBreak();
        continue;
      }
      return;
    }
  }

  void _consumeOptionalExportPrefix() {
    if (_source.startsWith('export', _index)) {
      final afterExport = _index + 6;
      if (afterExport < _source.length &&
          (_source[afterExport] == ' ' || _source[afterExport] == '\t')) {
        _index = afterExport;
        _skipHorizontalWhitespace();
      }
    }
  }

  String _readKey(int entryLine) {
    final start = _index;
    while (!_isAtEnd) {
      final ch = _source[_index];
      if (ch == '=') {
        final rawKey = _source.substring(start, _index).trim();
        _index++;
        if (rawKey.isEmpty) {
          throw ZestConfigException(
            'Malformed .env line $entryLine: empty key before "=".',
          );
        }
        if (rawKey.contains(' ') || rawKey.contains('\t')) {
          throw ZestConfigException(
            'Malformed .env line $entryLine: invalid key "$rawKey".',
            key: rawKey,
          );
        }
        return rawKey;
      }
      if (ch == '\r' || ch == '\n') {
        throw ZestConfigException(
          'Malformed .env line $entryLine: expected "=".',
        );
      }
      _index++;
    }

    throw ZestConfigException(
      'Malformed .env line $entryLine: expected "=".',
    );
  }

  String _readValue(String key, int entryLine) {
    final wsStart = _index;
    _skipHorizontalWhitespace();

    if (_isAtEnd || _source[_index] == '\r' || _source[_index] == '\n') {
      _consumeLineBreak();
      return '';
    }

    final firstChar = _source[_index];
    if (firstChar == '"' || firstChar == "'") {
      return _readQuotedValue(key, firstChar, entryLine);
    }

    _index = wsStart;
    return _readUnquotedValue();
  }

  String _readQuotedValue(String key, String quoteChar, int entryLine) {
    final isDoubleQuoted = quoteChar == '"';
    _index++;

    final buffer = StringBuffer();
    while (!_isAtEnd) {
      final ch = _source[_index];

      if (isDoubleQuoted && ch == '\\') {
        _index++;
        if (_isAtEnd) {
          throw ZestConfigException(
            'Malformed .env line $entryLine: unterminated escape in "$key".',
            key: key,
          );
        }
        final escaped = _source[_index++];
        buffer.write(switch (escaped) {
          'n' => '\n',
          'r' => '\r',
          't' => '\t',
          '"' => '"',
          '\\' => '\\',
          r'$' => r'$',
          _ => '\\$escaped',
        });
        continue;
      }

      if (ch == quoteChar) {
        _index++;
        _consumeTrailingAfterQuote(key, entryLine);
        return buffer.toString();
      }

      if (ch == '\n') {
        _line++;
      }
      buffer.write(ch);
      _index++;
    }

    throw ZestConfigException(
      'Malformed .env line $entryLine: unterminated quoted value for "$key".',
      key: key,
    );
  }

  void _consumeTrailingAfterQuote(String key, int entryLine) {
    _skipHorizontalWhitespace();
    if (_isAtEnd) {
      return;
    }
    final ch = _source[_index];
    if (ch == '#') {
      _skipToLineEnd();
      _consumeLineBreak();
      return;
    }
    if (ch == '\r' || ch == '\n') {
      _consumeLineBreak();
      return;
    }
    throw ZestConfigException(
      'Malformed .env line $entryLine: unexpected characters after closing quote for "$key".',
      key: key,
    );
  }

  String _readUnquotedValue() {
    final start = _index;
    _skipToLineEnd();
    final rawLine = _source.substring(start, _index);
    _consumeLineBreak();

    for (var i = 0; i < rawLine.length; i++) {
      if (rawLine[i] == '#' &&
          i > 0 &&
          (rawLine[i - 1] == ' ' || rawLine[i - 1] == '\t')) {
        return rawLine.substring(0, i).trim();
      }
    }
    return rawLine.trim();
  }

  void _skipHorizontalWhitespace() {
    while (!_isAtEnd) {
      final ch = _source[_index];
      if (ch != ' ' && ch != '\t') {
        break;
      }
      _index++;
    }
  }

  void _skipToLineEnd() {
    while (!_isAtEnd) {
      final ch = _source[_index];
      if (ch == '\r' || ch == '\n') {
        break;
      }
      _index++;
    }
  }

  void _consumeLineBreak() {
    if (_isAtEnd) {
      return;
    }
    if (_source[_index] == '\r') {
      _index++;
      if (!_isAtEnd && _source[_index] == '\n') {
        _index++;
      }
      _line++;
      return;
    }
    if (_source[_index] == '\n') {
      _index++;
      _line++;
    }
  }
}
