import 'dart:async';
import 'dart:io';

import '../core/exceptions.dart';
import '../core/zest_app.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../middleware/middleware.dart';

/// Prometheus metric exposition types.
enum PromMetricType {
  counter,
  gauge,
  histogram,
}

/// Abstract base class shared across Prometheus metrics in [PrometheusRegistry].
abstract class PromMetric {
  PromMetric({
    required this.name,
    required this.help,
    required this.type,
    List<String> labelNames = const <String>[],
  }) : labelNames = List<String>.unmodifiable(labelNames) {
    _validateMetricName(name);
    for (final label in this.labelNames) {
      _validateLabelName(label);
    }
  }

  /// Valid Prometheus metric identifier (`[a-zA-Z_:][a-zA-Z0-9_:]*`).
  final String name;

  /// Human-readable description emitted in `# HELP` lines.
  final String help;

  /// Prometheus metric type emitted in `# TYPE` lines.
  final PromMetricType type;

  /// Ordered allowed label keys for this metric.
  final List<String> labelNames;

  /// Formats all recorded series of this metric into [buffer].
  void writeExposition(StringBuffer buffer);

  String _serializeLabelsKey(Map<String, String> labels) {
    if (labelNames.isEmpty) {
      if (labels.isNotEmpty) {
        throw ArgumentError(
          'Metric "$name" does not accept labels (${labels.keys.join(', ')}).',
        );
      }
      return '';
    }
    for (final key in labels.keys) {
      if (!labelNames.contains(key)) {
        throw ArgumentError(
          'Unknown label "$key" for metric "$name". '
          'Expected labels: ${labelNames.join(', ')}.',
        );
      }
    }
    final parts = <String>[];
    for (final labelName in labelNames) {
      final val = labels[labelName] ?? '';
      parts.add('$labelName="${_escapeLabelValue(val)}"');
    }
    return parts.join(',');
  }
}

/// Monotonically increasing Prometheus counter (`# TYPE ... counter`).
class PromCounter extends PromMetric {
  /// Creates a [PromCounter].
  PromCounter({
    required super.name,
    required super.help,
    super.labelNames,
  }) : super(type: PromMetricType.counter);

  final Map<String, double> _values = <String, double>{};

  /// Increments the counter series for [labels] by non-negative [by] (defaults
  /// to `1`).
  void inc({
    Map<String, String> labels = const <String, String>{},
    double by = 1,
  }) {
    if (!by.isFinite || by < 0) {
      throw ArgumentError.value(
        by,
        'by',
        'PromCounter increment must be finite and non-negative.',
      );
    }
    final key = _serializeLabelsKey(labels);
    _values[key] = (_values[key] ?? 0) + by;
  }

  /// Reads the current value for [labels] (`0` if never incremented).
  double value({Map<String, String> labels = const <String, String>{}}) {
    final key = _serializeLabelsKey(labels);
    return _values[key] ?? 0;
  }

  /// Returns a pre-bound view targeting fixed [labelValues].
  PromCounterView labels(Map<String, String> labelValues) {
    _serializeLabelsKey(labelValues);
    return PromCounterView._(
        this, Map<String, String>.unmodifiable(labelValues));
  }

  /// Resets all counter series.
  void reset() => _values.clear();

  @override
  void writeExposition(StringBuffer buffer) {
    _writeHeader(buffer, name, help, 'counter');
    for (final entry in _values.entries) {
      final labelClause = entry.key.isEmpty ? '' : '{${entry.key}}';
      buffer.writeln('$name$labelClause ${_formatNumber(entry.value)}');
    }
  }
}

/// Pre-bound label handle returned by [PromCounter.labels].
class PromCounterView {
  const PromCounterView._(this._counter, this._labels);

  final PromCounter _counter;
  final Map<String, String> _labels;

  /// Increments this labeled series by [by].
  void inc([double by = 1]) => _counter.inc(labels: _labels, by: by);

  /// Current counter value for this label set.
  double get value => _counter.value(labels: _labels);
}

/// Bidirectional Prometheus gauge supporting arbitrary increases, decreases,
/// and direct `set` updates (`# TYPE ... gauge`).
class PromGauge extends PromMetric {
  /// Creates a [PromGauge].
  PromGauge({
    required super.name,
    required super.help,
    super.labelNames,
  }) : super(type: PromMetricType.gauge);

  final Map<String, double> _values = <String, double>{};

  /// Sets the gauge value for [labels] to [value].
  void set(
    double value, {
    Map<String, String> labels = const <String, String>{},
  }) {
    if (value.isNaN) {
      throw ArgumentError.value(value, 'value', 'Gauge value cannot be NaN.');
    }
    final key = _serializeLabelsKey(labels);
    _values[key] = value;
  }

  /// Increments the gauge value for [labels] by [by] (defaults to `1`).
  void inc({
    Map<String, String> labels = const <String, String>{},
    double by = 1,
  }) {
    final key = _serializeLabelsKey(labels);
    _values[key] = (_values[key] ?? 0) + by;
  }

  /// Decrements the gauge value for [labels] by [by] (defaults to `1`).
  void dec({
    Map<String, String> labels = const <String, String>{},
    double by = 1,
  }) {
    inc(labels: labels, by: -by);
  }

  /// Reads the current gauge value for [labels] (`0` if unset).
  double value({Map<String, String> labels = const <String, String>{}}) {
    final key = _serializeLabelsKey(labels);
    return _values[key] ?? 0;
  }

  /// Returns a pre-bound gauge handle targeting fixed [labelValues].
  PromGaugeView labels(Map<String, String> labelValues) {
    _serializeLabelsKey(labelValues);
    return PromGaugeView._(this, Map<String, String>.unmodifiable(labelValues));
  }

  /// Resets all gauge series.
  void reset() => _values.clear();

  @override
  void writeExposition(StringBuffer buffer) {
    _writeHeader(buffer, name, help, 'gauge');
    for (final entry in _values.entries) {
      final labelClause = entry.key.isEmpty ? '' : '{${entry.key}}';
      buffer.writeln('$name$labelClause ${_formatNumber(entry.value)}');
    }
  }
}

/// Pre-bound label handle returned by [PromGauge.labels].
class PromGaugeView {
  const PromGaugeView._(this._gauge, this._labels);

  final PromGauge _gauge;
  final Map<String, String> _labels;

  /// Sets this labeled gauge series to [value].
  void set(double value) => _gauge.set(value, labels: _labels);

  /// Increments this labeled gauge series by [by].
  void inc([double by = 1]) => _gauge.inc(labels: _labels, by: by);

  /// Decrements this labeled gauge series by [by].
  void dec([double by = 1]) => _gauge.dec(labels: _labels, by: by);

  /// Current gauge value for this label set.
  double get value => _gauge.value(labels: _labels);
}

final class _HistogramSeries {
  _HistogramSeries(int bucketCount)
      : bucketCounts = List<int>.filled(bucketCount, 0);

  final List<int> bucketCounts;
  double sum = 0;
  int count = 0;
}

/// Cumulative Prometheus histogram emitting `<name>_bucket`, `<name>_sum`,
/// and `<name>_count` across ascending [buckets] plus `le="+Inf"`.
class PromHistogram extends PromMetric {
  /// Creates a [PromHistogram].
  PromHistogram({
    required super.name,
    required super.help,
    super.labelNames,
    List<double> buckets = defaultBuckets,
  })  : buckets = _normalizeBuckets(buckets),
        super(type: PromMetricType.histogram) {
    if (labelNames.contains('le')) {
      throw ArgumentError(
        'Label name "le" is reserved on PromHistogram "$name".',
      );
    }
  }

  /// Standard HTTP request duration buckets in seconds.
  static const List<double> defaultBuckets = <double>[
    0.005,
    0.01,
    0.025,
    0.05,
    0.1,
    0.25,
    0.5,
    1.0,
    2.5,
    5.0,
  ];

  /// Sorted upper bounds (excluding `+Inf`).
  final List<double> buckets;

  final Map<String, _HistogramSeries> _series = <String, _HistogramSeries>{};

  /// Records a single observation [value] into matching cumulative buckets.
  void observe(
    double value, {
    Map<String, String> labels = const <String, String>{},
  }) {
    if (value.isNaN) {
      throw ArgumentError.value(
          value, 'value', 'Histogram value cannot be NaN.');
    }
    final key = _serializeLabelsKey(labels);
    final entry = _series.putIfAbsent(
      key,
      () => _HistogramSeries(buckets.length),
    );

    entry.count++;
    entry.sum += value;
    for (var i = 0; i < buckets.length; i++) {
      if (value <= buckets[i]) {
        entry.bucketCounts[i]++;
      }
    }
  }

  /// Returns a pre-bound histogram handle targeting fixed [labelValues].
  PromHistogramView labels(Map<String, String> labelValues) {
    _serializeLabelsKey(labelValues);
    return PromHistogramView._(
      this,
      Map<String, String>.unmodifiable(labelValues),
    );
  }

  /// Resets all observed histogram series.
  void reset() => _series.clear();

  @override
  void writeExposition(StringBuffer buffer) {
    _writeHeader(buffer, name, help, 'histogram');
    for (final entry in _series.entries) {
      final baseKey = entry.key;
      final series = entry.value;

      for (var i = 0; i < buckets.length; i++) {
        final leVal = _formatNumber(buckets[i]);
        final bucketLabels =
            baseKey.isEmpty ? '{le="$leVal"}' : '{$baseKey,le="$leVal"}';
        buffer.writeln('${name}_bucket$bucketLabels ${series.bucketCounts[i]}');
      }

      final infLabels =
          baseKey.isEmpty ? '{le="+Inf"}' : '{$baseKey,le="+Inf"}';
      buffer.writeln('${name}_bucket$infLabels ${series.count}');

      final suffixLabels = baseKey.isEmpty ? '' : '{$baseKey}';
      buffer.writeln('${name}_sum$suffixLabels ${_formatNumber(series.sum)}');
      buffer.writeln('${name}_count$suffixLabels ${series.count}');
    }
  }

  static List<double> _normalizeBuckets(List<double> raw) {
    final unique = raw
        .where((double b) => !b.isNaN && b.isFinite)
        .toSet()
        .toList()
      ..sort();
    if (unique.isEmpty) {
      throw ArgumentError.value(
        raw,
        'buckets',
        'PromHistogram requires at least one finite bucket bound.',
      );
    }
    return List<double>.unmodifiable(unique);
  }
}

/// Pre-bound label handle returned by [PromHistogram.labels].
class PromHistogramView {
  const PromHistogramView._(this._histogram, this._labels);

  final PromHistogram _histogram;
  final Map<String, String> _labels;

  /// Records [value] under this label set.
  void observe(double value) => _histogram.observe(value, labels: _labels);
}

/// Registry owning Prometheus metrics and serializing them into standard text
/// exposition format (`text/plain; version=0.0.4; charset=utf-8`).
class PrometheusRegistry {
  /// Creates an empty [PrometheusRegistry].
  PrometheusRegistry();

  /// Canonical Prometheus text exposition `Content-Type` header value.
  static const String contentType = 'text/plain; version=0.0.4; charset=utf-8';

  final Map<String, PromMetric> _metrics = <String, PromMetric>{};

  /// Registers or retrieves a [PromCounter] named [name].
  PromCounter counter({
    required String name,
    required String help,
    List<String> labelNames = const <String>[],
  }) {
    final existing = _metrics[name];
    if (existing != null) {
      if (existing is! PromCounter) {
        throw StateError(
            'Metric "$name" already registered with another type.');
      }
      return existing;
    }
    final created = PromCounter(name: name, help: help, labelNames: labelNames);
    _metrics[name] = created;
    return created;
  }

  /// Registers or retrieves a [PromGauge] named [name].
  PromGauge gauge({
    required String name,
    required String help,
    List<String> labelNames = const <String>[],
  }) {
    final existing = _metrics[name];
    if (existing != null) {
      if (existing is! PromGauge) {
        throw StateError(
            'Metric "$name" already registered with another type.');
      }
      return existing;
    }
    final created = PromGauge(name: name, help: help, labelNames: labelNames);
    _metrics[name] = created;
    return created;
  }

  /// Registers or retrieves a [PromHistogram] named [name].
  PromHistogram histogram({
    required String name,
    required String help,
    List<String> labelNames = const <String>[],
    List<double> buckets = PromHistogram.defaultBuckets,
  }) {
    final existing = _metrics[name];
    if (existing != null) {
      if (existing is! PromHistogram) {
        throw StateError(
            'Metric "$name" already registered with another type.');
      }
      return existing;
    }
    final created = PromHistogram(
      name: name,
      help: help,
      labelNames: labelNames,
      buckets: buckets,
    );
    _metrics[name] = created;
    return created;
  }

  /// Unmodifiable snapshot of registered metrics.
  List<PromMetric> get metrics =>
      List<PromMetric>.unmodifiable(_metrics.values);

  /// Renders all registered metrics in Prometheus text exposition format.
  String render() {
    final buffer = StringBuffer();
    for (final metric in _metrics.values) {
      metric.writeExposition(buffer);
    }
    return buffer.toString();
  }

  /// Alias for [render].
  String exportText() => render();

  /// Removes all registered metrics from this registry.
  void clear() => _metrics.clear();

  /// Resets series data inside every registered metric while preserving metric
  /// registrations.
  void reset() {
    for (final metric in _metrics.values) {
      switch (metric) {
        case PromCounter():
          metric.reset();
        case PromGauge():
          metric.reset();
        case PromHistogram():
          metric.reset();
      }
    }
  }
}

/// Records standard bounded-cardinality HTTP metrics onto [registry]:
/// - `zest_http_requests_total` (`method`, `route`, `status`)
/// - `zest_http_request_duration_seconds` (`method`, `route`)
/// - `zest_http_requests_in_flight` (`method`)
ZestMiddleware httpMetricsMiddleware(
  PrometheusRegistry registry, {
  List<double> buckets = PromHistogram.defaultBuckets,
  String Function(ZestRequest request)? routeLabelResolver,
}) {
  final requestsTotal = registry.counter(
    name: 'zest_http_requests_total',
    help: 'Total number of HTTP requests processed.',
    labelNames: const <String>['method', 'route', 'status'],
  );
  final requestDuration = registry.histogram(
    name: 'zest_http_request_duration_seconds',
    help: 'HTTP request latency distribution in seconds.',
    labelNames: const <String>['method', 'route'],
    buckets: buckets,
  );
  final inFlight = registry.gauge(
    name: 'zest_http_requests_in_flight',
    help: 'Current number of in-flight HTTP requests.',
    labelNames: const <String>['method'],
  );

  return (ZestRequest request, ZestNext next) async {
    final method = request.method.toUpperCase();
    final methodLabels = <String, String>{'method': method};
    inFlight.inc(labels: methodLabels);
    final stopwatch = Stopwatch()..start();
    var statusCode = HttpStatus.internalServerError;

    try {
      final response = await Future<ZestResponse>.sync(() => next(request));
      statusCode = response.statusCode;
      return response;
    } on ZestException catch (exception) {
      statusCode = exception.statusCode;
      rethrow;
    } finally {
      stopwatch.stop();
      inFlight.dec(labels: methodLabels);
      final routeLabel = routeLabelResolver?.call(request) ??
          request.routePattern ??
          request.path;
      final durationSeconds = stopwatch.elapsedMicroseconds / 1000000.0;

      requestsTotal.inc(
        labels: <String, String>{
          'method': method,
          'route': routeLabel,
          'status': '$statusCode',
        },
      );
      requestDuration.observe(
        durationSeconds,
        labels: <String, String>{
          'method': method,
          'route': routeLabel,
        },
      );
    }
  };
}

/// Prometheus exposition helpers directly on [Zest].
extension ZestPrometheusExtension on Zest {
  /// Registers [PrometheusRegistry] in [container], attaches
  /// [httpMetricsMiddleware] when [attachMiddleware] is `true`, and serves
  /// Prometheus text exposition output at [path].
  Zest enablePrometheusEndpoint({
    String path = '/metrics',
    PrometheusRegistry? registry,
    bool attachMiddleware = true,
    List<double> buckets = PromHistogram.defaultBuckets,
    bool excludeFromOpenApi = true,
  }) {
    final effectiveRegistry = registry ??
        container.tryGet<PrometheusRegistry>() ??
        PrometheusRegistry();
    if (!container.isRegistered<PrometheusRegistry>()) {
      registerSingleton<PrometheusRegistry>(effectiveRegistry);
    }
    if (attachMiddleware) {
      use(httpMetricsMiddleware(effectiveRegistry, buckets: buckets));
    }

    get(
      path,
      (ZestRequest req) => ZestResponse.text(effectiveRegistry.render())
          .setHeader(
              HttpHeaders.contentTypeHeader, PrometheusRegistry.contentType),
      summary: 'Prometheus metrics exposition',
      tags: const <String>['System'],
      excludeFromOpenApi: excludeFromOpenApi,
    );

    return this;
  }
}

final RegExp _metricNamePattern = RegExp(r'^[a-zA-Z_:][a-zA-Z0-9_:]*$');
final RegExp _labelNamePattern = RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$');

void _validateMetricName(String name) {
  if (!_metricNamePattern.hasMatch(name)) {
    throw ArgumentError.value(
      name,
      'name',
      'Invalid Prometheus metric name.',
    );
  }
}

void _validateLabelName(String name) {
  if (!_labelNamePattern.hasMatch(name)) {
    throw ArgumentError.value(
      name,
      'labelNames',
      'Invalid Prometheus label name "$name".',
    );
  }
}

void _writeHeader(
  StringBuffer buffer,
  String name,
  String help,
  String type,
) {
  final escapedHelp = help.replaceAll(r'\', r'\\').replaceAll('\n', r'\n');
  buffer
    ..writeln('# HELP $name $escapedHelp')
    ..writeln('# TYPE $name $type');
}

String _escapeLabelValue(String input) {
  return input
      .replaceAll(r'\', r'\\')
      .replaceAll('"', r'\"')
      .replaceAll('\n', r'\n');
}

String _formatNumber(double value) {
  if (value.isNaN) {
    return 'NaN';
  }
  if (value.isInfinite) {
    return value.isNegative ? '-Inf' : '+Inf';
  }
  if (value.truncateToDouble() == value && value.abs() < 1e15) {
    return value.toInt().toString();
  }
  return value.toString();
}
