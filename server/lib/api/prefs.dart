import 'dart:convert';

import 'package:postgres/postgres.dart' hide Pool;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../auth/middleware.dart';
import 'json_helpers.dart';

/// Named periods of the shared timeline / charts / Events list date range
/// (the client's `DateRangePreset` names).
const dateRangePresets = {
  'allTime',
  'daily',
  'thisWeek',
  'lastWeek',
  'thisMonth',
  'lastMonth',
  'lastThreeMonths',
  'custom',
};

/// The `user_prefs` key of [DateRangePref].
const dateRangePrefKey = 'dateRange';

/// A person's chosen date range. Relative presets are stored by name only
/// (the client works out their dates each time); Custom and Daily also keep
/// their inclusive dates (`YYYY-MM-DD`; Daily is one day).
class DateRangePref {
  const DateRangePref(this.preset, {this.from, this.to});

  final String preset;
  final String? from;
  final String? to;

  Map<String, Object?> toJson() => {'preset': preset, 'from': from, 'to': to};
}

final _dayRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');

/// A real calendar day as `YYYY-MM-DD`, between 1900 and 2200.
bool _isDay(String s) {
  final m = _dayRe.firstMatch(s);
  if (m == null) return false;
  final y = int.parse(m[1]!), mo = int.parse(m[2]!), d = int.parse(m[3]!);
  if (y < 1900 || y > 2200) return false;
  final t = DateTime.utc(y, mo, d);
  return t.year == y && t.month == mo && t.day == d;
}

/// Validates a date-range preference; malformed values throw
/// [FormatException] (400). Dates sent with a relative preset are dropped.
DateRangePref parseDateRangePref(Map<String, dynamic> body) {
  final preset = body['preset'];
  if (preset is! String || !dateRangePresets.contains(preset)) {
    throw const FormatException('unknown preset');
  }
  String? day(String key) {
    final v = body[key];
    if (v == null) return null;
    if (v is! String || !_isDay(v)) {
      throw FormatException('$key must be a date (YYYY-MM-DD)');
    }
    return v;
  }

  final from = day('from');
  final to = day('to');
  if (preset != 'custom' && preset != 'daily') return DateRangePref(preset);
  if ((from == null) != (to == null)) {
    throw const FormatException('from and to go together');
  }
  if (from == null || to == null) {
    // Daily without a day means today; Custom needs its dates.
    if (preset == 'custom') {
      throw const FormatException('custom needs from and to');
    }
    return DateRangePref(preset);
  }
  // Same-width ISO dates compare as strings.
  if (from.compareTo(to) > 0) {
    throw const FormatException('from must not be after to');
  }
  if (preset == 'daily' && from != to) {
    throw const FormatException('daily is a single day');
  }
  return DateRangePref(preset, from: from, to: to);
}

/// A stored value read back; null when it is no longer valid (it is then
/// treated as never saved).
DateRangePref? _storedDateRange(Object? value) {
  if (value is! Map) return null;
  try {
    return parseDateRangePref(Map<String, dynamic>.from(value));
  } on FormatException {
    return null;
  }
}

/// `/api/prefs`: the caller's own preferences, kept on the server so they
/// outlive the browser's local storage. Per user: never shared, audited or
/// broadcast.
///
/// - `GET /` → `{"dateRange": {...} | null}`
/// - `PUT /date-range` `{"preset", "from"?, "to"?}` → `{"dateRange": {...}}`
Router buildPrefsApi(Session conn) {
  final router = Router();

  router.get('/', (Request request) async {
    final auth = authOf(request);
    if (auth == null) return jsonError(401, 'unauthenticated');
    final rows = await conn.execute(
      Sql.named('SELECT key, value FROM user_prefs WHERE user_id = @u::uuid'),
      parameters: {'u': auth.user.id},
    );
    DateRangePref? dateRange;
    for (final r in rows) {
      if (r[0] == dateRangePrefKey) dateRange = _storedDateRange(r[1]);
    }
    return jsonOk({dateRangePrefKey: dateRange?.toJson()});
  });

  router.put('/date-range', (Request request) async {
    final auth = authOf(request);
    if (auth == null) return jsonError(401, 'unauthenticated');
    final DateRangePref pref;
    try {
      pref = parseDateRangePref(await readJsonObject(request));
    } on FormatException catch (e) {
      return jsonError(400, e.message);
    }
    await conn.execute(
      Sql.named('''
        INSERT INTO user_prefs (user_id, key, value)
        VALUES (@u::uuid, @k, @v::jsonb)
        ON CONFLICT (user_id, key) DO UPDATE SET
          value = EXCLUDED.value,
          updated_at = now()
      '''),
      parameters: {
        'u': auth.user.id,
        'k': dateRangePrefKey,
        'v': jsonEncode(pref.toJson()),
      },
    );
    return jsonOk({dateRangePrefKey: pref.toJson()});
  });

  return router;
}
