import 'dart:convert';

import 'package:decimal/decimal.dart';
import 'package:postgres/postgres.dart' hide Pool;
import 'package:uuid/uuid.dart';

import '../domain/models.dart';
import '../domain/title_case.dart';

String _requireStreamName(String raw) {
  final v = titleCaseTrimmedName(raw);
  if (v.isEmpty) throw const FormatException('name is required');
  return v;
}

Map<String, dynamic>? _jsonMap(Object? v) => v == null
    ? null
    : Map<String, dynamic>.from(
        (v is String ? jsonDecode(v) : v) as Map<dynamic, dynamic>);

/// The formula columns (spec 010), read by name in [StreamRepo._fromRow].
const _exprCols = 'seed_balance_expr AS s_seed_expr, '
    'loss_threshold_expr AS s_threshold_expr, expr_errors AS s_expr_errors';

/// Formula column writes for a stream create / update (spec 010):
/// [columns] maps `seed_balance_expr` / `loss_threshold_expr` to the text
/// to store (null clears); [clearErrors] lists `expr_errors` keys to drop.
class StreamExprWrite {
  const StreamExprWrite(this.columns, this.clearErrors);
  final Map<String, String?> columns;
  final List<String> clearErrors;
  static const columnNames = {'seed_balance_expr', 'loss_threshold_expr'};
}

/// The client's lane palette (stack_lanes.dart laneColors;
/// budget_lane_color in SQL). Used when a create does not send a colour.
const streamPalette = [
  '#3D6FD8',
  '#9250C8',
  '#B36A12',
  '#2B8AA8',
  '#B8488E',
  '#5B7A2A',
  '#6A62D6',
  '#A0602C',
  '#3C8A6E',
  '#8E5A9E',
  '#4A78A8',
  '#9C7A1E',
];

class StreamRepo {
  StreamRepo(this._conn);

  final Session _conn;
  final _uuid = const Uuid();

  /// Streams [userId] owns or has been shared, with their role, owner and
  /// whether they are shared with them. Ordered by the caller's
  /// [users.stream_order]; ids not in that array fall back to mine first
  /// (display order, name), then shared ones by name.
  Future<List<Map<String, Object?>>> listAccessible(String userId) async {
    final rows = await _conn.execute(
      Sql.named('''
        SELECT a.id, a.owner_id, a.name, a.seed_balance, a.seed_date,
               a.loss_threshold, a.display_order, a.event_order,
               a.currency_scale, a.version,
               CASE WHEN a.owner_id = @u::uuid THEN 'owner' ELSE s.role::text END,
               u.email, u.name, u.picture_url,
               EXISTS (SELECT 1 FROM events e WHERE e.stream_id = a.id
                       AND e.kind = 'loan') AS has_loan,
               a.seed_balance_expr AS s_seed_expr,
               a.loss_threshold_expr AS s_threshold_expr,
               a.expr_errors AS s_expr_errors,
               a.color
        FROM streams a
        JOIN users u ON u.id = a.owner_id
        JOIN users me ON me.id = @u::uuid
        LEFT JOIN stream_shares s
          ON s.stream_id = a.id AND s.user_id = @u::uuid
        WHERE a.owner_id = @u::uuid OR s.user_id IS NOT NULL
        ORDER BY CASE WHEN array_position(me.stream_order, a.id) IS NULL
                      THEN 1 ELSE 0 END,
                 array_position(me.stream_order, a.id),
                 (a.owner_id = @u::uuid) DESC,
                 CASE WHEN a.owner_id = @u::uuid THEN a.display_order ELSE 0 END,
                 lower(a.name), a.id
      '''),
      parameters: {'u': userId},
    );
    final out = rows.map((r) {
      final shared = r[1].toString() != userId;
      return <String, Object?>{
        ..._fromRow(r).toJson(),
        'role': r[10],
        'shared': shared,
        'owner': {
          'id': r[1].toString(),
          'email': r[11],
          'name': r[12],
          'pictureUrl': r[13],
        },
      };
    }).toList();
    await _attachOffsetLinks(out);
    return out;
  }

  /// Saves [ids] as [userId]'s home-list order. Unknown ids are rejected;
  /// accessible streams missing from [ids] are appended in their current
  /// order. Returns the updated [listAccessible] rows.
  Future<List<Map<String, Object?>>> reorderAccessible(
      String userId, List<String> ids) async {
    if (ids.length != ids.toSet().length) {
      throw const FormatException('ids must be unique');
    }
    final current = await listAccessible(userId);
    final accessible = {for (final s in current) s['id'] as String};
    for (final id in ids) {
      if (!accessible.contains(id)) {
        throw const FormatException('ids includes a stream you cannot access');
      }
    }
    final missing = [
      for (final s in current)
        if (!ids.contains(s['id'])) s['id'] as String,
    ];
    final order = [...ids, ...missing];
    await _conn.execute(
      Sql.named(
          'UPDATE users SET stream_order = @ids::uuid[] WHERE id = @u::uuid'),
      parameters: {'u': userId, 'ids': order},
    );
    return listAccessible(userId);
  }

  /// Spec 004 §17: the streams list's link indicator. A loan stream gets
  /// `offset: {streamId, name, visible}` and its offset stream
  /// `offsetFor: [{streamId, name, visible}]`; the other side's id and name
  /// are null when this user cannot see it. Streams without a link are
  /// unchanged.
  Future<void> _attachOffsetLinks(List<Map<String, Object?>> list) async {
    if (list.isEmpty) return;
    final byId = {for (final s in list) s['id'] as String: s};
    final rows = await _conn.execute(
      Sql.named('''
        SELECT e.stream_id::text, l.name, o.id::text, o.name
        FROM events e
        JOIN streams l ON l.id = e.stream_id
        CROSS JOIN LATERAL unnest(e.offset_stream_ids) AS x(id)
        JOIN streams o ON o.id = x.id
        WHERE e.kind = 'loan'
          AND (e.stream_id = ANY (@ids::uuid[]) OR x.id = ANY (@ids::uuid[]))
        ORDER BY l.name, o.name
      '''),
      parameters: {'ids': byId.keys.toList()},
    );
    for (final r in rows) {
      final loanId = r[0] as String, offId = r[2] as String;
      final loan = byId[loanId], off = byId[offId];
      if (loan != null) {
        loan['offset'] = {
          'streamId': off == null ? null : offId,
          'name': off == null ? null : r[3],
          'visible': off != null,
        };
      }
      if (off != null) {
        ((off['offsetFor'] ??= <Map<String, Object?>>[]) as List).add({
          'streamId': loan == null ? null : loanId,
          'name': loan == null ? null : r[1],
          'visible': loan != null,
        });
      }
    }
  }

  /// The stream [userId] opened last (may no longer be accessible).
  Future<String?> lastOpened(String userId) async {
    final r = await _conn.execute(
      Sql.named('SELECT last_stream_id::text FROM users WHERE id = @u::uuid'),
      parameters: {'u': userId},
    );
    return r.isEmpty ? null : r.first[0] as String?;
  }

  Future<void> markOpened(String userId, String streamId) async {
    await _conn.execute(
      Sql.named('UPDATE users SET last_stream_id = @a::uuid '
          'WHERE id = @u::uuid AND last_stream_id IS DISTINCT FROM @a::uuid'),
      parameters: {'u': userId, 'a': streamId},
    );
  }

  Future<BudgetStream?> get(String id) async {
    final rows = await _conn.execute(
      Sql.named('''
        SELECT id, owner_id, name, seed_balance, seed_date,
               loss_threshold, display_order, event_order, currency_scale, version,
               EXISTS (SELECT 1 FROM events e WHERE e.stream_id = streams.id AND e.kind = 'loan') AS has_loan,
                  $_exprCols, color
        FROM streams WHERE id = @id
      '''),
      parameters: {'id': id},
    );
    if (rows.isEmpty) return null;
    return _fromRow(rows.first);
  }

  Future<BudgetStream> create({
    required String ownerId,
    required String name,
    required Decimal seedBalance,
    required DateTime seedDate,
    required Decimal lossThreshold,
    int displayOrder = 0,
    int currencyScale = BudgetStream.defaultCurrencyScale,
    StreamExprWrite? exprs,
    String? color,
  }) async {
    final id = _uuid.v4();
    final chosen = color ?? await _nextColor(ownerId);
    final rows = await _conn.execute(
      Sql.named('''
        INSERT INTO streams (
          id, owner_id, name, seed_balance, seed_date,
          loss_threshold, display_order, currency_scale, created_by,
          seed_balance_expr, loss_threshold_expr, color
        ) VALUES (
          @id, @ownerId::uuid, @name, @seedBalance, @seedDate,
          @lossThreshold, @displayOrder, @currencyScale, @ownerId::uuid,
          @seedExpr, @thresholdExpr, @color
        )
        RETURNING id, owner_id, name, seed_balance, seed_date,
                  loss_threshold, display_order, event_order, currency_scale, version,
                  EXISTS (SELECT 1 FROM events e WHERE e.stream_id = streams.id AND e.kind = 'loan') AS has_loan,
                  $_exprCols, color
      '''),
      parameters: {
        'id': id,
        'ownerId': ownerId,
        'name': _requireStreamName(name),
        'seedBalance': seedBalance.toString(),
        'seedDate': DateTime.utc(seedDate.year, seedDate.month, seedDate.day),
        'lossThreshold': lossThreshold.toString(),
        'displayOrder': displayOrder,
        'currencyScale': currencyScale,
        'seedExpr': exprs?.columns['seed_balance_expr'],
        'thresholdExpr': exprs?.columns['loss_threshold_expr'],
        'color': chosen,
      },
    );
    return _fromRow(rows.first);
  }

  Future<BudgetStream?> update(
    String id, {
    String? name,
    Decimal? seedBalance,
    DateTime? seedDate,
    Decimal? lossThreshold,
    int? displayOrder,
    int? currencyScale,
    StreamExprWrite? exprs,
    String? color,
  }) async {
    final existing = await get(id);
    if (existing == null) return null;
    final exprSets = StringBuffer();
    final exprParams = <String, Object?>{};
    for (final e in (exprs?.columns ?? const <String, String?>{}).entries) {
      if (!StreamExprWrite.columnNames.contains(e.key)) {
        throw ArgumentError.value(e.key, 'exprs');
      }
      exprSets.write(',\n          ${e.key} = @x_${e.key}');
      exprParams['x_${e.key}'] = e.value;
    }
    if (exprs != null && exprs.clearErrors.isNotEmpty) {
      exprSets.write(',\n          expr_errors = NULLIF(COALESCE(expr_errors, '
          "'{}'::jsonb) - @x_clear::text[], '{}'::jsonb)");
      exprParams['x_clear'] = exprs.clearErrors;
    }

    final rows = await _conn.execute(
      Sql.named('''
        UPDATE streams SET
          name = @name,
          seed_balance = @seedBalance,
          seed_date = @seedDate,
          loss_threshold = @lossThreshold,
          display_order = @displayOrder,
          currency_scale = @currencyScale,
          color = @color$exprSets
        WHERE id = @id
        RETURNING id, owner_id, name, seed_balance, seed_date,
                  loss_threshold, display_order, event_order, currency_scale, version,
                  EXISTS (SELECT 1 FROM events e WHERE e.stream_id = streams.id AND e.kind = 'loan') AS has_loan,
                  $_exprCols, color
      '''),
      parameters: {
        'id': id,
        'name': name != null ? _requireStreamName(name) : existing.name,
        'seedBalance': (seedBalance ?? existing.seedBalance).toString(),
        'lossThreshold': (lossThreshold ?? existing.lossThreshold).toString(),
        'seedDate': seedDate == null
            ? DateTime.utc(
                existing.seedDate.year,
                existing.seedDate.month,
                existing.seedDate.day,
              )
            : DateTime.utc(seedDate.year, seedDate.month, seedDate.day),
        'displayOrder': displayOrder ?? existing.displayOrder,
        'currencyScale': currencyScale ?? existing.currencyScale,
        'color': color ?? existing.color,
        ...exprParams,
      },
    );
    return _fromRow(rows.first);
  }

  /// Moves every event schedule of [streamId] by [days] calendar
  /// days (start date, until-date end, skipped dates) so the schedule keeps
  /// its position relative to the seed date. Run inside the same DB
  /// event as the seed-date update. Returns the number of
  /// events moved.
  Future<int> shiftSchedules(String streamId, int days) async {
    if (days == 0) return 0;
    // Transfers move as a pair: the peer row in the other stream shifts
    // with its source so both sides keep the same dates.
    const scope = '''
      stream_id = @id OR transfer_id IN (
        SELECT transfer_id FROM events
        WHERE stream_id = @id AND transfer_id IS NOT NULL)''';
    final moved = await _conn.execute(
      Sql.named('''
        UPDATE events SET
          start_date = start_date + @d::int,
          end_date = CASE WHEN end_date IS NULL THEN NULL ELSE end_date + @d::int END
        WHERE $scope
        RETURNING stream_id = @id
      '''),
      parameters: {'id': streamId, 'd': days},
    );
    // Skipped dates: delete + re-insert, so a uniform shift can't trip the
    // (event_id, date) primary key mid-update.
    final skipped = await _conn.execute(
      Sql.named('''
        DELETE FROM skipped_occurrences
        WHERE event_id IN (SELECT id FROM events WHERE $scope)
        RETURNING event_id::text, date
      '''),
      parameters: {'id': streamId},
    );
    for (final row in skipped) {
      await _conn.execute(
        Sql.named('''
          INSERT INTO skipped_occurrences (event_id, date)
          VALUES (@t::uuid, @date::date + @d::int)
        '''),
        parameters: {'t': row[0], 'date': row[1], 'd': days},
      );
    }
    // Once-off overrides move with their occurrences, the same way.
    final overrides = await _conn.execute(
      Sql.named('''
        DELETE FROM occurrence_overrides
        WHERE event_id IN (SELECT id FROM events WHERE $scope)
        RETURNING event_id::text, date, amount::text, direction
      '''),
      parameters: {'id': streamId},
    );
    for (final row in overrides) {
      await _conn.execute(
        Sql.named('''
          INSERT INTO occurrence_overrides (event_id, date, amount, direction)
          VALUES (@t::uuid, @date::date + @d::int, @amount::numeric, @dir)
        '''),
        parameters: {
          't': row[0],
          'date': row[1],
          'd': days,
          'amount': row[2],
          'dir': row[3],
        },
      );
    }
    return moved.where((r) => r[0] == true).length;
  }

  Future<BudgetStream?> reorderEvents(String id, List<String> eventIds) async {
    final rows = await _conn.execute(
      Sql.named('''
        UPDATE streams SET event_order = COALESCE((
          -- Only this stream's own events, first mention wins.
          SELECT array_agg(x.id ORDER BY x.ord) FROM (
            SELECT DISTINCT ON (t.id) t.id, u.ord
            FROM unnest(@eventOrder::text[]) WITH ORDINALITY u(v, ord)
            JOIN events t
              ON t.id::text = lower(u.v) AND t.stream_id = streams.id
            ORDER BY t.id, u.ord) x), '{}')
        WHERE id = @id
        RETURNING id, owner_id, name, seed_balance, seed_date,
                  loss_threshold, display_order, event_order, currency_scale, version,
                  EXISTS (SELECT 1 FROM events e WHERE e.stream_id = streams.id AND e.kind = 'loan') AS has_loan,
                  $_exprCols, color
      '''),
      parameters: {
        'id': id,
        'eventOrder': eventIds,
      },
    );
    if (rows.isEmpty) return null;
    return _fromRow(rows.first);
  }

  /// Transfers between [streamId] and other streams: one row per peer (the
  /// surviving side), with its stream. Read before a delete.
  Future<List<({String peerId, String peerStreamId})>> transferPeers(
      String streamId) async {
    final rows = await _conn.execute(
      Sql.named('''
        SELECT p.id::text, p.stream_id::text FROM events p
        JOIN events t ON t.transfer_id = p.transfer_id AND t.id <> p.id
        WHERE t.stream_id = @a::uuid AND t.transfer_id IS NOT NULL
          AND p.stream_id <> @a::uuid
        ORDER BY p.stream_id, p.id
      '''),
      parameters: {'a': streamId},
    );
    return [
      for (final r in rows)
        (peerId: r[0] as String, peerStreamId: r[1] as String)
    ];
  }

  /// Deletes every event in [id], and the far side of each transfer in
  /// other streams (the same as deleting those events one by one). The
  /// stream itself, its seed balance, settings and colour stay. Call
  /// inside a DB transaction.
  Future<({int deleted, int counterparts, Set<String> peerStreams})>
      resetEvents(String id) async {
    final peers = await transferPeers(id);
    final peerIds = [for (final p in peers) p.peerId];
    final peerStreams = {for (final p in peers) p.peerStreamId};
    var counterparts = 0;
    if (peerIds.isNotEmpty) {
      await _conn.execute(
        Sql.named('''
          UPDATE streams p SET event_order = COALESCE((
            SELECT array_agg(x ORDER BY o) FROM unnest(p.event_order)
              WITH ORDINALITY AS u(x, o)
            WHERE NOT (x = ANY(@ids::uuid[]))), '{}')
          WHERE p.id IN (SELECT stream_id FROM events
                         WHERE id = ANY(@ids::uuid[]))
        '''),
        parameters: {'ids': peerIds},
      );
      final gone = await _conn.execute(
        Sql.named('DELETE FROM events WHERE id = ANY(@ids::uuid[]) '
            'RETURNING id::text'),
        parameters: {'ids': peerIds},
      );
      counterparts = gone.length;
    }
    await _conn.execute(
      Sql.named("UPDATE streams SET event_order = '{}' WHERE id = @id"),
      parameters: {'id': id},
    );
    final rows = await _conn.execute(
      Sql.named('DELETE FROM events WHERE stream_id = @id RETURNING id::text'),
      parameters: {'id': id},
    );
    return (
      deleted: rows.length,
      counterparts: counterparts,
      peerStreams: peerStreams,
    );
  }

  /// Deletes the stream and its own events (cascade). Its transfers'
  /// far sides in other streams never dangle: [transfers] keep turns each
  /// into a plain event of its stream (same name, direction, amount,
  /// schedule, skips, overrides, enabled: that stream's balance is
  /// unchanged); delete removes them. Call inside a DB transaction.
  ///
  /// Loans using it as their offset account are unlinked (spec 004 rule 3;
  /// they continue without an offset): [unlinked] lists their
  /// (event id, stream id) so the caller can audit those streams.
  Future<
          ({
            bool deleted,
            List<String> converted,
            List<String> removed,
            List<({String eventId, String streamId})> unlinked,
          })>
      delete(String id,
          {TransferDeleteMode transfers = TransferDeleteMode.keep}) async {
    final unlinkedRows = await _conn.execute(
      Sql.named('''
        UPDATE events
        SET offset_stream_ids = array_remove(offset_stream_ids, @id::uuid),
            version = version + 1, updated_at = now()
        WHERE offset_stream_ids @> ARRAY[@id::uuid]
        RETURNING id::text, stream_id::text
      '''),
      parameters: {'id': id},
    );
    final unlinked = [
      for (final r in unlinkedRows)
        (eventId: r[0] as String, streamId: r[1] as String)
    ];
    final peers = await transferPeers(id);
    final ids = [for (final p in peers) p.peerId];
    final converted = <String>[], removed = <String>[];
    if (ids.isNotEmpty) {
      if (transfers == TransferDeleteMode.keep) {
        final rows = await _conn.execute(
          Sql.named('''
            UPDATE events
            SET transfer_id = NULL, version = version + 1, updated_at = now()
            WHERE id = ANY(@ids::uuid[]) RETURNING id::text
          '''),
          parameters: {'ids': ids},
        );
        converted.addAll(rows.map((r) => r[0] as String));
      } else {
        await _conn.execute(
          Sql.named('''
            UPDATE streams p SET event_order = COALESCE((
              SELECT array_agg(x ORDER BY o) FROM unnest(p.event_order)
                WITH ORDINALITY AS u(x, o)
              WHERE NOT (x = ANY(@ids::uuid[]))), '{}')
            WHERE p.id IN (SELECT stream_id FROM events
                           WHERE id = ANY(@ids::uuid[]))
          '''),
          parameters: {'ids': ids},
        );
        final rows = await _conn.execute(
          Sql.named('DELETE FROM events WHERE id = ANY(@ids::uuid[]) '
              'RETURNING id::text'),
          parameters: {'ids': ids},
        );
        removed.addAll(rows.map((r) => r[0] as String));
      }
    }
    final rows = await _conn.execute(
      Sql.named('DELETE FROM streams WHERE id = @id RETURNING id'),
      parameters: {'id': id},
    );
    return (
      deleted: rows.isNotEmpty,
      converted: converted,
      removed: removed,
      unlinked: unlinked,
    );
  }

  /// Least-used palette colour among [ownerId]'s streams; ties go to
  /// the earlier palette entry so creates are deterministic.
  Future<String> _nextColor(String ownerId) async {
    final rows = await _conn.execute(
      Sql.named(
        'SELECT color FROM streams '
        'WHERE owner_id = @o::uuid AND color IS NOT NULL',
      ),
      parameters: {'o': ownerId},
    );
    final uses = List<int>.filled(streamPalette.length, 0);
    for (final r in rows) {
      final i = streamPalette.indexOf(r[0] as String);
      if (i >= 0) uses[i]++;
    }
    var least = uses.first;
    var pick = 0;
    for (var i = 1; i < uses.length; i++) {
      if (uses[i] < least) {
        least = uses[i];
        pick = i;
      }
    }
    return streamPalette[pick];
  }

  BudgetStream _fromRow(ResultRow row) {
    final seedBalanceRaw = row[3];
    final eventOrderRaw = row[7];
    final List<String> eventOrder;
    if (eventOrderRaw == null) {
      eventOrder = const [];
    } else if (eventOrderRaw is List) {
      eventOrder = eventOrderRaw.map((e) => e.toString()).toList();
    } else {
      eventOrder = const [];
    }

    final seedDate = row[4] as DateTime;
    final cols = row.toColumnMap();
    return BudgetStream(
      id: row[0].toString(),
      ownerId: row[1].toString(),
      name: row[2] as String,
      seedBalance: Decimal.parse(seedBalanceRaw.toString()),
      seedDate: DateTime.utc(seedDate.year, seedDate.month, seedDate.day),
      lossThreshold: Decimal.parse(row[5].toString()),
      displayOrder: row[6] as int,
      eventOrder: eventOrder,
      currencyScale: row[8] as int,
      version: row.length > 9 ? (row[9] as int? ?? 1) : 1,
      hasLoan: cols['has_loan'] == true,
      seedBalanceExpr: cols['s_seed_expr'] as String?,
      lossThresholdExpr: cols['s_threshold_expr'] as String?,
      exprErrors: _jsonMap(cols['s_expr_errors']),
      color: cols['color'] as String?,
    );
  }
}

/// What deleting a stream does to the far side of its transfers.
enum TransferDeleteMode {
  /// Kept in the other stream as plain events (the default).
  keep,

  /// Deleted from the other streams too.
  delete;

  static TransferDeleteMode? parse(String? v) => switch (v) {
        null || '' || 'keep' => keep,
        'delete' => delete,
        _ => null,
      };
}
