import '../core/exceptions.dart';

/// Exception thrown by Zest's database, query builder, or migration layer.
class DatabaseException extends ZestException {
  /// Creates a [DatabaseException].
  DatabaseException({
    super.message = 'Database error',
    super.code = 'DATABASE_ERROR',
    super.statusCode = 500,
    super.details,
    super.cause,
  });
}

/// Supported SQL dialects providing safe identifier quoting, parameter
/// placeholders, and dialect-specific clause compilation.
abstract class SqlDialect {
  /// Creates a [SqlDialect].
  const SqlDialect();

  static final RegExp _validSegmentPattern =
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');
  static final RegExp _aliasSplitPattern = RegExp(r'\s+[Aa][Ss]\s+');

  /// Canonical dialect name (`'postgres'`, `'mysql'`, or `'sqlite'`).
  String get name;

  /// Opening and closing quote character used for SQL identifiers.
  String get quoteChar;

  /// Whether `INSERT` / `UPDATE` / `DELETE` statements support `RETURNING`.
  bool get supportsReturning;

  /// Formats a 1-based positional parameter placeholder (e.g., `$1` or `?`).
  String placeholder(int oneBasedIndex);

  /// Safely validates and quotes an SQL identifier, qualified column
  /// (`users.id`), wildcard (`users.*`), or `AS` alias (`users.id AS user_id`).
  ///
  /// Throws [DatabaseException] if any identifier segment contains invalid or
  /// potentially unsafe characters.
  String quoteIdentifier(String identifier) {
    final trimmed = identifier.trim();
    if (trimmed.isEmpty) {
      throw DatabaseException(
        message: 'SQL identifier cannot be empty.',
        code: 'INVALID_SQL_IDENTIFIER',
      );
    }

    if (trimmed == '*') {
      return '*';
    }

    final aliasParts = trimmed.split(_aliasSplitPattern);
    if (aliasParts.length == 2) {
      final left = _quoteQualified(aliasParts[0].trim());
      final right = _quoteSingleSegment(aliasParts[1].trim());
      return '$left AS $right';
    }
    if (aliasParts.length > 2) {
      throw DatabaseException(
        message: 'Invalid SQL identifier alias "$identifier".',
        code: 'INVALID_SQL_IDENTIFIER',
      );
    }

    return _quoteQualified(trimmed);
  }

  String _quoteQualified(String raw) {
    final segments = raw.split('.');
    if (segments.length > 2) {
      throw DatabaseException(
        message: 'Invalid qualified SQL identifier "$raw".',
        code: 'INVALID_SQL_IDENTIFIER',
      );
    }
    if (segments.length == 2) {
      final table = _quoteSingleSegment(segments[0].trim());
      final col = segments[1].trim();
      if (col == '*') {
        return '$table.*';
      }
      return '$table.${_quoteSingleSegment(col)}';
    }
    return _quoteSingleSegment(raw);
  }

  String _quoteSingleSegment(String segment) {
    if (!_validSegmentPattern.hasMatch(segment)) {
      throw DatabaseException(
        message: 'Unsafe or invalid SQL identifier "$segment".',
        code: 'INVALID_SQL_IDENTIFIER',
      );
    }
    final q = quoteChar;
    final escaped = segment.replaceAll(q, '$q$q');
    return '$q$escaped$q';
  }

  /// Appends dialect-appropriate `LIMIT` and `OFFSET` clauses to [buffer] and
  /// pushes parameter values into [params].
  void appendLimitOffset(
    StringBuffer buffer,
    List<Object?> params, {
    int? limit,
    int? offset,
  }) {
    if (limit != null) {
      params.add(limit);
      buffer.write(' LIMIT ${placeholder(params.length)}');
    }
    if (offset != null) {
      params.add(offset);
      buffer.write(' OFFSET ${placeholder(params.length)}');
    }
  }
}

/// PostgreSQL SQL dialect (`"identifier"`, `$1, $2` placeholders, `RETURNING`).
class PostgresDialect extends SqlDialect {
  /// Creates a [PostgresDialect].
  const PostgresDialect();

  @override
  String get name => 'postgres';

  @override
  String get quoteChar => '"';

  @override
  bool get supportsReturning => true;

  @override
  String placeholder(int oneBasedIndex) => '\$$oneBasedIndex';
}

/// MySQL / MariaDB SQL dialect (backtick quoting, `?` placeholders).
class MySqlDialect extends SqlDialect {
  /// Creates a [MySqlDialect].
  const MySqlDialect();

  @override
  String get name => 'mysql';

  @override
  String get quoteChar => '`';

  @override
  bool get supportsReturning => false;

  @override
  String placeholder(int oneBasedIndex) => '?';

  @override
  void appendLimitOffset(
    StringBuffer buffer,
    List<Object?> params, {
    int? limit,
    int? offset,
  }) {
    // MySQL requires LIMIT whenever OFFSET is specified.
    if (limit == null && offset != null) {
      buffer.write(' LIMIT 18446744073709551615');
    } else if (limit != null) {
      params.add(limit);
      buffer.write(' LIMIT ${placeholder(params.length)}');
    }
    if (offset != null) {
      params.add(offset);
      buffer.write(' OFFSET ${placeholder(params.length)}');
    }
  }
}

/// SQLite SQL dialect (`"identifier"`, `?` placeholders, `RETURNING`).
class SqliteDialect extends SqlDialect {
  /// Creates a [SqliteDialect].
  const SqliteDialect({this.supportsReturning = true});

  @override
  String get name => 'sqlite';

  @override
  String get quoteChar => '"';

  @override
  final bool supportsReturning;

  @override
  String placeholder(int oneBasedIndex) => '?';

  @override
  void appendLimitOffset(
    StringBuffer buffer,
    List<Object?> params, {
    int? limit,
    int? offset,
  }) {
    if (limit == null && offset != null) {
      buffer.write(' LIMIT -1');
    } else if (limit != null) {
      params.add(limit);
      buffer.write(' LIMIT ${placeholder(params.length)}');
    }
    if (offset != null) {
      params.add(offset);
      buffer.write(' OFFSET ${placeholder(params.length)}');
    }
  }
}
