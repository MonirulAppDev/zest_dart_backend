import 'dart:convert';

import 'package:meta/meta.dart';

import 'driver.dart';
import 'query_builder.dart';
import 'repository.dart';

/// Immutable offset-based pagination response container.
@immutable
class PageResult<T> {
  /// Creates a [PageResult].
  PageResult({
    required List<T> items,
    required this.page,
    required this.perPage,
    required this.totalItems,
  })  : items = List<T>.unmodifiable(items),
        totalPages =
            totalItems <= 0 ? 0 : ((totalItems + perPage - 1) ~/ perPage);

  /// Entities or rows returned for [page].
  final List<T> items;

  /// Current 1-based page number.
  final int page;

  /// Requested page size (`limit`).
  final int perPage;

  /// Total matching records across all pages.
  final int totalItems;

  /// Total number of pages computed from [totalItems] and [perPage].
  final int totalPages;

  /// Whether a subsequent page exists (`page < totalPages`).
  bool get hasNextPage => page < totalPages;

  /// Whether a previous page exists (`page > 1`).
  bool get hasPreviousPage => page > 1;

  /// Transforms every item in [items] with [mapper] while preserving metadata.
  PageResult<R> map<R>(R Function(T item) mapper) {
    return PageResult<R>(
      items: items.map(mapper).toList(growable: false),
      page: page,
      perPage: perPage,
      totalItems: totalItems,
    );
  }

  /// Serializes this page wrapper and its items for JSON HTTP APIs.
  Map<String, dynamic> toJson(Object? Function(T item) encodeItem) {
    return <String, dynamic>{
      'items': items.map(encodeItem).toList(growable: false),
      'pagination': <String, dynamic>{
        'page': page,
        'perPage': perPage,
        'totalItems': totalItems,
        'totalPages': totalPages,
        'hasNextPage': hasNextPage,
        'hasPreviousPage': hasPreviousPage,
      },
    };
  }
}

/// Immutable cursor/keyset pagination response container.
@immutable
class CursorPageResult<T> {
  /// Creates a [CursorPageResult].
  CursorPageResult({
    required List<T> items,
    this.nextCursor,
    this.previousCursor,
    required this.hasMore,
  }) : items = List<T>.unmodifiable(items);

  /// Entities or rows returned in the current cursor window.
  final List<T> items;

  /// Opaque cursor referencing the last item when [hasMore] is `true`.
  final String? nextCursor;

  /// Opaque cursor referencing the first item when a prior cursor was supplied.
  final String? previousCursor;

  /// Whether additional records remain beyond [items].
  final bool hasMore;

  /// Transforms every item in [items] with [mapper] while preserving cursors.
  CursorPageResult<R> map<R>(R Function(T item) mapper) {
    return CursorPageResult<R>(
      items: items.map(mapper).toList(growable: false),
      nextCursor: nextCursor,
      previousCursor: previousCursor,
      hasMore: hasMore,
    );
  }

  /// Serializes this cursor page and its items for JSON HTTP APIs.
  Map<String, dynamic> toJson(Object? Function(T item) encodeItem) {
    return <String, dynamic>{
      'items': items.map(encodeItem).toList(growable: false),
      'pagination': <String, dynamic>{
        'nextCursor': nextCursor,
        'previousCursor': previousCursor,
        'hasMore': hasMore,
      },
    };
  }
}

/// Offset and keyset/cursor pagination extensions on [SelectQuery].
extension SelectQueryPaginationExtension on SelectQuery {
  /// Executes an offset-paginated query returning [PageResult] rows without
  /// mutating `this` [SelectQuery].
  Future<PageResult<Map<String, dynamic>>> paginate(
    SqlPool pool, {
    int page = 1,
    int perPage = 20,
    SqlConnection? executor,
  }) async {
    if (page < 1) {
      throw RangeError.value(page, 'page', 'Page must be >= 1.');
    }
    if (perPage < 1) {
      throw RangeError.value(perPage, 'perPage', 'perPage must be >= 1.');
    }

    final dialect = executor?.dialect ?? pool.dialect;
    final countQuery = SelectQuery.copyFrom(
      this,
      includeProjections: false,
      includeOrderBy: false,
      includeLimitOffset: false,
    ).selectCount();

    final compiledCount = countQuery.compile(dialect);
    final countResult = await _executeCompiled(pool, compiledCount, executor);
    final totalItems =
        (countResult.firstOrNull?['count'] as num?)?.toInt() ?? 0;

    if (totalItems == 0) {
      return PageResult<Map<String, dynamic>>(
        items: const <Map<String, dynamic>>[],
        page: page,
        perPage: perPage,
        totalItems: 0,
      );
    }

    final dataQuery = SelectQuery.copyFrom(
      this,
      includeLimitOffset: false,
    )
      ..limit(perPage)
      ..offset((page - 1) * perPage);

    final dataResult = await _executeCompiled(
      pool,
      dataQuery.compile(dialect),
      executor,
    );

    return PageResult<Map<String, dynamic>>(
      items: dataResult.rows,
      page: page,
      perPage: perPage,
      totalItems: totalItems,
    );
  }

  /// Executes keyset/cursor pagination ordered by [cursorColumn] without
  /// mutating `this` [SelectQuery].
  Future<CursorPageResult<Map<String, dynamic>>> cursorPaginate(
    SqlPool pool, {
    required String cursorColumn,
    String? cursor,
    int limit = 20,
    bool descending = false,
    SqlConnection? executor,
  }) async {
    if (limit < 1) {
      throw RangeError.value(limit, 'limit', 'limit must be >= 1.');
    }
    if (cursorColumn.trim().isEmpty) {
      throw ArgumentError.value(
        cursorColumn,
        'cursorColumn',
        'Cursor column cannot be empty.',
      );
    }

    final dialect = executor?.dialect ?? pool.dialect;
    final dataQuery = SelectQuery.copyFrom(
      this,
      includeLimitOffset: false,
    );

    if (cursor != null && cursor.isNotEmpty) {
      final decodedCursor = _CursorCodec.decode(cursor);
      if (descending) {
        dataQuery.whereLt(cursorColumn, decodedCursor);
      } else {
        dataQuery.whereGt(cursorColumn, decodedCursor);
      }
    }

    if (!dataQuery.hasOrderBy) {
      dataQuery.orderBy(cursorColumn, descending: descending);
    }
    dataQuery.limit(limit + 1);

    final result = await _executeCompiled(
      pool,
      dataQuery.compile(dialect),
      executor,
    );

    final allRows = result.rows;
    final hasMore = allRows.length > limit;
    final visibleRows = hasMore ? allRows.sublist(0, limit) : allRows;

    final bareCol = _bareColumnName(cursorColumn);
    final String? nextCursor;
    if (hasMore && visibleRows.isNotEmpty) {
      final Object? rawLast =
          visibleRows.last[cursorColumn] ?? visibleRows.last[bareCol];
      nextCursor = rawLast == null ? null : _CursorCodec.encode(rawLast);
    } else {
      nextCursor = null;
    }

    final String? previousCursor;
    if (cursor != null && cursor.isNotEmpty && visibleRows.isNotEmpty) {
      final Object? rawFirst =
          visibleRows.first[cursorColumn] ?? visibleRows.first[bareCol];
      previousCursor = rawFirst == null ? null : _CursorCodec.encode(rawFirst);
    } else {
      previousCursor = null;
    }

    return CursorPageResult<Map<String, dynamic>>(
      items: visibleRows,
      nextCursor: nextCursor,
      previousCursor: previousCursor,
      hasMore: hasMore,
    );
  }

  static Future<QueryResult> _executeCompiled(
    SqlPool pool,
    CompiledQuery compiled,
    SqlConnection? executor,
  ) {
    return executor != null
        ? executor.queryCompiled(compiled)
        : pool.queryCompiled(compiled);
  }

  static String _bareColumnName(String column) {
    final dot = column.lastIndexOf('.');
    return dot >= 0 ? column.substring(dot + 1) : column;
  }
}

/// Typed offset and cursor pagination helpers directly on [ZestRepository].
extension ZestRepositoryPaginationExtension<T extends ZestEntity<ID>, ID>
    on ZestRepository<T, ID> {
  /// Returns an offset-paginated [PageResult] of mapped entities [T],
  /// automatically respecting [softDeletes] unless [includeDeleted] or
  /// [onlyDeleted] is `true`.
  Future<PageResult<T>> paginate({
    int page = 1,
    int perPage = 20,
    WhereClause? where,
    String? orderBy,
    bool descending = false,
    bool includeDeleted = false,
    bool onlyDeleted = false,
    SqlConnection? executor,
  }) async {
    final builder = from(table);
    final effectiveWhere = applyTrashScope(
      where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
    );
    if (effectiveWhere != null) {
      builder.whereClause(effectiveWhere);
    }
    if (orderBy != null) {
      builder.orderBy(orderBy, descending: descending);
    }

    final rowPage = await builder.paginate(
      pool,
      page: page,
      perPage: perPage,
      executor: executor,
    );
    return rowPage.map(fromRow);
  }

  /// Returns a keyset/cursor-paginated [CursorPageResult] of mapped entities
  /// [T], automatically respecting [softDeletes] unless [includeDeleted] or
  /// [onlyDeleted] is `true`.
  Future<CursorPageResult<T>> cursorPaginate({
    required String cursorColumn,
    String? cursor,
    int limit = 20,
    bool descending = false,
    WhereClause? where,
    bool includeDeleted = false,
    bool onlyDeleted = false,
    SqlConnection? executor,
  }) async {
    final builder = from(table);
    final effectiveWhere = applyTrashScope(
      where,
      includeDeleted: includeDeleted,
      onlyDeleted: onlyDeleted,
    );
    if (effectiveWhere != null) {
      builder.whereClause(effectiveWhere);
    }

    final rowCursorPage = await builder.cursorPaginate(
      pool,
      cursorColumn: cursorColumn,
      cursor: cursor,
      limit: limit,
      descending: descending,
      executor: executor,
    );
    return rowCursorPage.map(fromRow);
  }
}

abstract final class _CursorCodec {
  static String encode(Object value) {
    final String tag;
    final Object encodedVal;
    if (value is int) {
      tag = 'i';
      encodedVal = value;
    } else if (value is double) {
      tag = 'd';
      encodedVal = value;
    } else if (value is DateTime) {
      tag = 'dt';
      encodedVal = value.toUtc().toIso8601String();
    } else {
      tag = 's';
      encodedVal = '$value';
    }
    final jsonText = jsonEncode(<String, Object>{'t': tag, 'v': encodedVal});
    return base64Url.encode(utf8.encode(jsonText)).replaceAll('=', '');
  }

  static Object decode(String cursor) {
    try {
      final normalized = base64Url.normalize(cursor);
      final decoded = jsonDecode(utf8.decode(base64Url.decode(normalized)));
      if (decoded is Map<String, dynamic> && decoded.containsKey('v')) {
        final rawVal = decoded['v'];
        switch (decoded['t']) {
          case 'i':
            if (rawVal is num) {
              return rawVal.toInt();
            }
          case 'd':
            if (rawVal is num) {
              return rawVal.toDouble();
            }
          case 'dt':
            if (rawVal is String) {
              return DateTime.parse(rawVal).toUtc();
            }
          case 's':
            if (rawVal != null) {
              return '$rawVal';
            }
        }
      }
    } catch (_) {
      // Fallback for hand-written raw cursors in tests/APIs.
    }
    return int.tryParse(cursor) ?? cursor;
  }
}
