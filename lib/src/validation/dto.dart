import 'dart:convert';

import 'schema.dart';
import 'validator.dart';

/// Shared `toEncodable` hook used across JSON responses, WebSocket frames, and
/// SSE payloads to serialize [ZestSerializable], [DateTime], and [Enum] values.
Object? zestJsonToEncodable(Object? value) {
  if (value is ZestSerializable) {
    return value.toJson();
  }
  if (value is DateTime) {
    return value.toIso8601String();
  }
  if (value is Enum) {
    return value.name;
  }
  throw JsonUnsupportedObjectError(value);
}

/// Serialization contract recognized automatically by `ZestResponse.json`.
abstract interface class ZestSerializable {
  /// Serializes this object to a JSON-compatible map.
  Map<String, dynamic> toJson();
}

/// Validation contract evaluated automatically during typed request binding.
abstract interface class ZestValidatable {
  /// Validates this model and returns accumulated field errors.
  ValidationResult validate();
}

/// Base mixin for hand-written or generated Zest DTOs supporting zero-reflection
/// JSON serialization and validation.
abstract mixin class ZestModel implements ZestSerializable, ZestValidatable {
  @override
  ValidationResult validate() => ValidationResult.valid;
}

/// Factory signature deserializing a JSON map into a strongly-typed model [T].
typedef ZestFromJson<T extends Object> = T Function(Map<String, dynamic> json);

final class _CodecEntry {
  const _CodecEntry(this.fromJson, this.schema);

  final Object Function(Map<String, dynamic> json) fromJson;
  final ZestSchema? schema;
}

/// Zero-reflection global codec registry mapping DTO [Type]s to their `fromJson`
/// deserializers and optional validation [ZestSchema]s.
class ZestCodecRegistry {
  final Map<Type, _CodecEntry> _codecs = <Type, _CodecEntry>{};

  /// Registers a `fromJson` factory (and optional pre-decode [schema]) for [T].
  ZestCodecRegistry register<T extends Object>(
    ZestFromJson<T> fromJson, {
    ZestSchema? schema,
  }) {
    _codecs[T] = _CodecEntry(fromJson, schema);
    return this;
  }

  /// Returns `true` if a codec has been registered for [T].
  bool hasCodec<T extends Object>() => _codecs.containsKey(T);

  /// Returns the optional pre-decode [ZestSchema] registered for [T], if any.
  ZestSchema? schemaFor<T extends Object>() => _codecs[T]?.schema;

  /// Decodes [json] into an instance of [T].
  ///
  /// Throws [StateError] if no codec has been registered for [T].
  T decode<T extends Object>(Map<String, dynamic> json) {
    final entry = _codecs[T];
    if (entry == null) {
      throw StateError(
        'No DTO codec registered for $T. '
        'Register one via app.registerDto<$T>($T.fromJson).',
      );
    }
    return entry.fromJson(json) as T;
  }

  /// Removes all registered codecs.
  void clear() {
    _codecs.clear();
  }
}
