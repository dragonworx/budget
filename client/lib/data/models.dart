import 'package:budget_recurrence/budget_recurrence.dart';
import 'package:decimal/decimal.dart';

DateTime parseDate(dynamic value) {
  final s = value.toString();
  final parts = s.split('T').first.split('-');
  if (parts.length != 3) {
    throw FormatException('Invalid date: $value');
  }
  return DateTime(
    int.parse(parts[0]),
    int.parse(parts[1]),
    int.parse(parts[2]),
  );
}

String formatDate(DateTime date) {
  final y = date.year.toString().padLeft(4, '0');
  final m = date.month.toString().padLeft(2, '0');
  final d = date.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// An instant from an API ISO timestamp. Date-only helpers like
/// [parseDate] drop the time, which would collapse last-used order.
DateTime? parseTimestamp(dynamic value) {
  if (value == null) return null;
  if (value is DateTime) return value.toUtc();
  return DateTime.tryParse(value.toString())?.toUtc();
}

Decimal parseMoney(dynamic value) {
  if (value is Decimal) return value;
  return Decimal.parse(value.toString());
}

String moneyToJson(Decimal value) => value.toString();

/// Sharing role, lowest to highest.
enum Role {
  viewer,
  editor,
  owner;

  static Role parse(dynamic v, [Role fallback = Role.owner]) => switch (v) {
    'viewer' => Role.viewer,
    'editor' => Role.editor,
    'owner' => Role.owner,
    _ => fallback,
  };

  bool get canEdit => index >= Role.editor.index;
  bool get isOwner => this == Role.owner;
  String get label => switch (this) {
    Role.viewer => 'Viewer',
    Role.editor => 'Editor',
    Role.owner => 'Owner',
  };
}

/// A user as embedded in sharing payloads.
class UserRef {
  const UserRef({
    required this.id,
    required this.email,
    this.name,
    this.pictureUrl,
  });

  final String id;
  final String email;
  final String? name;
  final String? pictureUrl;

  String get displayName =>
      (name != null && name!.trim().isNotEmpty) ? name! : email;

  String get initials {
    final parts = displayName
        .trim()
        .split(RegExp(r'[\s@._-]+'))
        .where((p) => p.isNotEmpty);
    final t = parts.take(2).map((p) => p[0].toUpperCase()).join();
    return t.isEmpty ? '?' : t;
  }

  static UserRef? maybe(dynamic j) {
    if (j is! Map) return null;
    return UserRef(
      id: (j['id'] ?? j['userId'] ?? '').toString(),
      email: (j['email'] ?? '').toString(),
      name: j['name']?.toString(),
      pictureUrl: j['pictureUrl']?.toString(),
    );
  }
}

class BudgetStream {
  const BudgetStream({
    required this.id,
    this.ownerId = '',
    required this.name,
    required this.seedBalance,
    required this.seedDate,
    required this.lossThreshold,
    this.eventOrder = const [],
    this.displayOrder = 0,
    this.currencyScale = defaultCurrencyScale,
    this.version,
    this.role = Role.owner,
    this.shared = false,
    this.owner,
    this.hasLoan = false,
    this.offset,
    this.offsetFor = const [],
    this.seedBalanceExpr,
    this.lossThresholdExpr,
    this.exprErrors,
    this.color,
  });

  /// Formula texts (spec 010); null when plain. Like the event's, not
  /// carried by [copyWith] and sent only when set and supported.
  final String? seedBalanceExpr;
  final String? lossThresholdExpr;

  /// Field key -> `{code, message}` for formulas that no longer resolve.
  final Map<String, dynamic>? exprErrors;

  final int? version;

  /// Spec 004: this loan stream's offset account (null: none linked).
  final OffsetLinkRef? offset;

  /// Spec 004: the loan streams this stream is the offset account for.
  final List<OffsetLinkRef> offsetFor;

  /// The stream holds a loan event (its balance can run far negative by
  /// design, so it gets no red alert badge).
  final bool hasLoan;

  /// Palette colour as "#RRGGBB" (the Home wave icon and tile). Null
  /// when an older payload has none; the UI then falls back to a
  /// stable palette colour from the stream id.
  final String? color;

  /// Effective role: owner for my own streams, else the share's role.
  final Role role;

  /// Someone else owns this stream and shared it with me.
  final bool shared;

  /// Who owns it (reported in stream lists).
  final UserRef? owner;

  /// Currency scale choices: dollars per y-axis grid step, with labels.
  static const currencyScales = <int, String>{
    1: 'Dollars (\$1)',
    10: 'Tens (\$10)',
    100: 'Hundreds (\$100)',
    1000: 'Thousands (\$1k)',
    10000: 'Tens of thousands (\$10k)',
    100000: 'Hundreds of thousands (\$100k)',
    1000000: 'Millions (\$1M)',
  };
  static const defaultCurrencyScale = 100;

  /// Smallest scale whose ~10-unit view holds [span] in 9 units ($1..$1M).
  /// Mirrors the server's autoCurrencyScale.
  static int autoCurrencyScale(double span) {
    final s = span.abs();
    for (final unit in currencyScales.keys) {
      if (s <= 9 * unit) return unit;
    }
    return currencyScales.keys.last;
  }

  /// Dollars per y grid step; the timeline's default vertical view is ~10.
  final int currencyScale;

  final String id;

  /// The owning user's id (streams are top level).
  final String ownerId;
  final String name;
  final Decimal seedBalance;
  final DateTime seedDate;

  /// Closing balances below this value are a loss (equal is not).
  final Decimal lossThreshold;
  final List<String> eventOrder;
  final int displayOrder;

  factory BudgetStream.fromJson(Map<String, dynamic> json) {
    final order = json['eventOrder'] ?? json['event_order'] ?? const [];
    final loss = json['lossThreshold'] ?? json['loss_threshold'];
    return BudgetStream(
      id: json['id'] as String,
      ownerId: (json['ownerId'] ?? json['owner_id'] ?? '') as String,
      name: json['name'] as String,
      seedBalance: parseMoney(json['seedBalance'] ?? json['seed_balance']),
      seedDate: parseDate(json['seedDate'] ?? json['seed_date']),
      lossThreshold: loss == null ? Decimal.zero : parseMoney(loss),
      eventOrder: (order as List).map((e) => e.toString()).toList(),
      displayOrder: (json['displayOrder'] ?? json['display_order'] ?? 0) as int,
      currencyScale:
          (json['currencyScale'] ??
                  json['currency_scale'] ??
                  defaultCurrencyScale)
              as int,
      version: (json['version'] as num?)?.toInt(),
      role: Role.parse(json['role']),
      shared: json['shared'] == true,
      owner: UserRef.maybe(json['owner']),
      hasLoan: json['hasLoan'] == true,
      offset: OffsetLinkRef.maybe(json['offset']),
      offsetFor: [
        for (final o in (json['offsetFor'] as List?) ?? const [])
          ?OffsetLinkRef.maybe(o),
      ],
      seedBalanceExpr: json['seedBalanceExpr'] as String?,
      lossThresholdExpr: json['lossThresholdExpr'] as String?,
      exprErrors: _jsonMap(json['exprErrors']),
      color: normalizeEventColor(json['color']),
    );
  }

  /// The formula keys for a create or patch body (spec 010).
  Map<String, dynamic> get _exprJson => {
    if (ServerFeatures.variables && seedBalanceExpr != null)
      'seedBalanceExpr': seedBalanceExpr,
    if (ServerFeatures.variables && lossThresholdExpr != null)
      'lossThresholdExpr': lossThresholdExpr,
  };

  Map<String, dynamic> toJson() => {
    'id': id,
    'ownerId': ownerId,
    'name': name,
    'seedBalance': moneyToJson(seedBalance),
    'seedDate': formatDate(seedDate),
    'lossThreshold': moneyToJson(lossThreshold),
    'currencyScale': currencyScale,
    'eventOrder': eventOrder,
    'displayOrder': displayOrder,
    if (seedBalanceExpr != null) 'seedBalanceExpr': seedBalanceExpr,
    if (lossThresholdExpr != null) 'lossThresholdExpr': lossThresholdExpr,
    if (exprErrors != null) 'exprErrors': exprErrors,
    if (color != null) 'color': color,
  };

  Map<String, dynamic> toCreateJson() => {
    'name': name,
    'seedBalance': moneyToJson(seedBalance),
    'seedDate': formatDate(seedDate),
    'lossThreshold': moneyToJson(lossThreshold),
    'currencyScale': currencyScale,
    if (color != null) 'color': color,
    ..._exprJson,
  };

  /// Settings fields only. [eventOrder] is owned by transaction
  /// create/delete/reorder and is not sent, so a stale copy cannot
  /// clobber the server's order. [version] still goes with the patch
  /// so a real settings change on another device conflicts.
  Map<String, dynamic> toPatchJson() => {
    'name': name,
    'seedBalance': moneyToJson(seedBalance),
    'seedDate': formatDate(seedDate),
    'lossThreshold': moneyToJson(lossThreshold),
    'currencyScale': currencyScale,
    if (version != null) 'version': version,
    if (color != null) 'color': color,
    ..._exprJson,
  };

  BudgetStream copyWith({
    String? id,
    String? ownerId,
    String? name,
    Decimal? seedBalance,
    DateTime? seedDate,
    Decimal? lossThreshold,
    List<String>? eventOrder,
    int? displayOrder,
    int? currencyScale,
    int? version,
    bool clearVersion = false,
    Role? role,
    String? seedBalanceExpr,
    String? lossThresholdExpr,
    String? color,
  }) {
    return BudgetStream(
      seedBalanceExpr: seedBalanceExpr,
      lossThresholdExpr: lossThresholdExpr,
      version: clearVersion ? null : (version ?? this.version),
      role: role ?? this.role,
      shared: shared,
      owner: owner,
      hasLoan: hasLoan,
      offset: offset,
      offsetFor: offsetFor,
      color: color ?? this.color,
      id: id ?? this.id,
      ownerId: ownerId ?? this.ownerId,
      name: name ?? this.name,
      seedBalance: seedBalance ?? this.seedBalance,
      seedDate: seedDate ?? this.seedDate,
      lossThreshold: lossThreshold ?? this.lossThreshold,
      eventOrder: eventOrder ?? this.eventOrder,
      displayOrder: displayOrder ?? this.displayOrder,
      currencyScale: currencyScale ?? this.currencyScale,
    );
  }
}

extension StreamSharing on BudgetStream {
  /// [this] with the sharing fields (shared, owner) of [from].
  BudgetStream withSharing(BudgetStream from) => BudgetStream(
    id: id,
    ownerId: ownerId,
    name: name,
    seedBalance: seedBalance,
    seedDate: seedDate,
    lossThreshold: lossThreshold,
    eventOrder: eventOrder,
    displayOrder: displayOrder,
    currencyScale: currencyScale,
    version: version,
    role: role,
    shared: from.shared,
    owner: from.owner,
    hasLoan: hasLoan,
    offset: from.offset,
    offsetFor: from.offsetFor,
    color: color,
  );
}

extension StreamOffsetLinks on BudgetStream {
  /// [this] with the offset links of [from] (the streams list reports
  /// them; a single-stream fetch doesn't).
  BudgetStream withOffsetLinks(BudgetStream? from) => from == null
      ? this
      : BudgetStream(
          id: id,
          ownerId: ownerId,
          name: name,
          seedBalance: seedBalance,
          seedDate: seedDate,
          lossThreshold: lossThreshold,
          eventOrder: eventOrder,
          displayOrder: displayOrder,
          currencyScale: currencyScale,
          version: version,
          role: role,
          shared: shared,
          owner: owner,
          hasLoan: hasLoan,
          offset: from.offset,
          offsetFor: from.offsetFor,
          color: color,
        );
}

/// One side of a loan's offset link in the streams list (spec 004 §17):
/// [streamId] and [name] are null when the user can't see that stream.
class OffsetLinkRef {
  const OffsetLinkRef({this.streamId, this.name, this.visible = true});

  final String? streamId;
  final String? name;
  final bool visible;

  static OffsetLinkRef? maybe(Object? j) => j is Map
      ? OffsetLinkRef(
          streamId: j['streamId'] as String?,
          name: j['name'] as String?,
          visible: j['visible'] != false,
        )
      : null;
}

enum EventDirection {
  credit,
  debit;

  static EventDirection fromJson(String value) {
    return EventDirection.values.byName(value);
  }

  String toJson() => name;
}

enum RecurrenceMode {
  once,
  every;

  static RecurrenceMode fromJson(String value) {
    return RecurrenceMode.values.byName(value);
  }

  String toJson() => name;
}

enum RecurrenceUnit {
  days,
  weeks,
  months,
  years;

  static RecurrenceUnit fromJson(String value) {
    return RecurrenceUnit.values.byName(value);
  }

  String toJson() => name;
}

enum EndMode {
  never,
  untilDate,
  count;

  static EndMode fromJson(String value) {
    switch (value) {
      case 'until_date':
      case 'untilDate':
        return EndMode.untilDate;
      case 'count':
        return EndMode.count;
      case 'never':
        return EndMode.never;
      default:
        throw FormatException('Unknown end mode: $value');
    }
  }

  String toJson() {
    switch (this) {
      case EndMode.never:
        return 'never';
      case EndMode.untilDate:
        return 'untilDate';
      case EndMode.count:
        return 'count';
    }
  }
}

class BudgetEvent {
  const BudgetEvent({
    required this.id,
    required this.streamId,
    required this.name,
    required this.direction,
    required this.amount,
    required this.startDate,
    required this.recurrenceMode,
    this.interval,
    this.unit,
    required this.endMode,
    this.endDate,
    this.occurrenceCount,
    this.enabled = true,
    this.transfer,
    this.version,
    this.overrides = const {},
    this.color,
    this.days = const [],
    this.categoryId,
    this.categoryHidden = false,
    this.kind = 'standard',
    this.loan,
    this.offsetStreamIds = const [],
    this.offsetHidden = false,
    this.offsetChange,
    this.amountExpr,
    this.intervalExpr,
    this.occurrenceCountExpr,
    this.exprErrors,
    this.resolvedDifferently = false,
    this.label,
    this.createdAt,
    this.updatedAt,
  });

  /// A write's response said a formula resolved to another value than the
  /// one sent (`formulaResolvedDifferently`: a variable changed meanwhile).
  /// Response only: never sent, not carried by [copyWith].
  final bool resolvedDifferently;

  /// Formula texts (spec 010), as stored by the server; null when plain.
  /// Sent back only when set on purpose (not carried by [copyWith], so a
  /// plain edit sends the plain number, which clears the formula) and the
  /// server has [ServerFeatures.variables] on.
  final String? amountExpr;
  final String? intervalExpr;
  final String? occurrenceCountExpr;

  /// Field key -> `{code, message}` for formulas that no longer resolve
  /// (the stored numbers are kept).
  final Map<String, dynamic>? exprErrors;

  /// The offset link to send on save (create, PATCH or preview); null:
  /// leave it out (unchanged). Only the owner sends it, and only when it
  /// changed (spec 004 rule 2: an editor's PATCH must not touch it).
  final List<String>? offsetChange;

  /// Spec 004: a loan's offset account stream ids (at most one). Ids the
  /// user can't read are left out by the server and [offsetHidden] set.
  final List<String> offsetStreamIds;

  /// A linked offset account the user can't see ("not shared with you").
  final bool offsetHidden;

  /// Linked to an offset account (visible or not).
  bool get hasOffset => offsetStreamIds.isNotEmpty || offsetHidden;

  /// "standard", "loan" (spec 002) or "sync" (spec 015).
  final String kind;

  /// The loan terms JSON as sent by the server (see `LoanDraft.fromEvent`).
  final Map<String, dynamic>? loan;

  bool get isLoan => kind == 'loan';

  /// Spec 015: a once-off that sets the stream's balance to [amount]
  /// (signed) after the day's other moves.
  bool get isSync => kind == 'sync';

  /// The event's category (every saved event has one). [name] is the
  /// category's name and [color] its colour, kept in sync by the server.
  final String? categoryId;

  /// The category is hidden (eye menu): the event counts like a disabled
  /// one while its own [enabled] flag is kept.
  final bool categoryHidden;

  /// Counts on the timeline and in the balance: its own eye is on and its
  /// category is shown.
  bool get active => enabled && !categoryHidden;

  /// The rule's days (weekdays 1 = Mon … 7 = Sun for the week rules, month
  /// days 1–31 for the month rules); empty = the plain cadence from the
  /// start date.
  final List<int> days;

  /// The structured rule this series fires on (shared with the server,
  /// package:budget_recurrence). The legacy [recurrenceMode] / [interval] /
  /// [unit] fields are its cadence view; days that do not fit the cadence
  /// (mid-edit) are dropped.
  Frequency get frequency {
    final once = recurrenceMode == RecurrenceMode.once;
    try {
      return Frequency.fromLegacy(
        once: once,
        interval: once ? null : (interval ?? 1).clamp(1, maxFrequencyInterval),
        unit: once ? null : (unit ?? RecurrenceUnit.days).name,
        days: days,
      );
    } on FormatException {
      if (once) return Frequency.once;
      try {
        return Frequency.fromLegacy(
          once: false,
          interval: (interval ?? 1).clamp(1, maxFrequencyInterval),
          unit: (unit ?? RecurrenceUnit.days).name,
        );
      } on FormatException {
        return Frequency(FreqRule.daily);
      }
    }
  }

  /// The graph line's colour, "#RRGGBB"; null: the lane's positional
  /// palette colour (see `eventColor`).
  final String? color;

  /// Row version for optimistic concurrency (null: last write wins).
  final int? version;

  /// Once-off overrides of single occurrences, by (local, date-only) day.
  final Map<DateTime, OccurrenceOverride> overrides;

  /// The override on [date], if any.
  OccurrenceOverride? overrideOn(DateTime date) =>
      overrides[DateTime(date.year, date.month, date.day)];

  /// Signed amount of the series (positive in, negative out).
  Decimal get signedAmount =>
      direction == EventDirection.credit ? amount : -amount;

  /// Signed amount of the occurrence on [date] (its override, else the
  /// series amount).
  Decimal signedAmountOn(DateTime date) =>
      overrideOn(date)?.signed ?? signedAmount;

  final String id;
  final String streamId;
  final String name;

  /// Optional extra context under the category, shown as
  /// `"<category>: <label>"` on the timeline and in the list; null if none.
  final String? label;

  /// When the row was created (server `createdAt`). Null on local drafts.
  final DateTime? createdAt;

  /// When the row was last edited (server `updatedAt`). Null on drafts
  /// or older payloads that omitted it.
  final DateTime? updatedAt;

  /// Last time this event was created or edited. Prefers [updatedAt],
  /// then [createdAt]. Never the transaction [startDate].
  DateTime? get lastUsedAt {
    final a = updatedAt;
    final b = createdAt;
    if (a == null) return b;
    if (b == null) return a;
    return a.isAfter(b) ? a : b;
  }

  final EventDirection direction;

  /// Set when this series is one side of a transfer between streams.
  final TransferLink? transfer;
  bool get isTransfer => transfer != null;
  final Decimal amount;
  final DateTime startDate;
  final RecurrenceMode recurrenceMode;
  final int? interval;
  final RecurrenceUnit? unit;
  final EndMode endMode;
  final DateTime? endDate;
  final int? occurrenceCount;
  final bool enabled;

  factory BudgetEvent.fromJson(Map<String, dynamic> json) {
    final recurrence = json['recurrence'];
    final endRule = json['endRule'] ?? json['end_rule'];

    RecurrenceMode recurrenceMode;
    int? interval;
    RecurrenceUnit? unit;

    if (recurrence is Map<String, dynamic>) {
      recurrenceMode = RecurrenceMode.fromJson(recurrence['mode'] as String);
      interval = recurrence['interval'] as int?;
      final unitRaw = recurrence['unit'];
      unit = unitRaw == null
          ? null
          : RecurrenceUnit.fromJson(unitRaw as String);
    } else {
      // Absent when only the structured `frequency` is sent (below).
      final mode = json['recurrenceMode'] ?? json['recurrence_mode'];
      recurrenceMode = mode == null
          ? RecurrenceMode.once
          : RecurrenceMode.fromJson(mode as String);
      interval = json['interval'] as int?;
      final unitRaw = json['unit'];
      unit = unitRaw == null
          ? null
          : RecurrenceUnit.fromJson(unitRaw as String);
    }

    // The structured rule (newer servers) wins over the cadence fields.
    var days = <int>[
      for (final d in (json['days'] as List?) ?? const []) (d as num).toInt(),
    ];
    final freqRaw = json['frequency'];
    if (freqRaw is Map) {
      try {
        final f = Frequency.fromJson(freqRaw.cast<String, dynamic>());
        recurrenceMode = f.repeats ? RecurrenceMode.every : RecurrenceMode.once;
        interval = f.legacyInterval;
        unit = f.repeats ? RecurrenceUnit.fromJson(f.legacyUnit!) : null;
        days = f.days;
      } on FormatException {
        // Unknown rule: keep the cadence fields.
      }
    }

    EndMode endMode;
    DateTime? endDate;
    int? occurrenceCount;

    if (endRule is Map<String, dynamic>) {
      endMode = EndMode.fromJson(endRule['mode'] as String);
      endDate = endRule['endDate'] != null || endRule['end_date'] != null
          ? parseDate(endRule['endDate'] ?? endRule['end_date'])
          : null;
      occurrenceCount =
          (endRule['occurrenceCount'] ?? endRule['occurrence_count']) as int?;
    } else {
      endMode = EndMode.fromJson(
        (json['endMode'] ?? json['end_mode'] ?? 'never') as String,
      );
      final endDateRaw = json['endDate'] ?? json['end_date'];
      endDate = endDateRaw == null ? null : parseDate(endDateRaw);
      occurrenceCount =
          (json['occurrenceCount'] ?? json['occurrence_count']) as int?;
    }

    return BudgetEvent(
      id: json['id'] as String,
      streamId: (json['streamId'] ?? json['stream_id']) as String,
      name: (json['name'] as String?) ?? '',
      direction: EventDirection.fromJson(json['direction'] as String),
      amount: parseMoney(json['amount']),
      startDate: parseDate(json['startDate'] ?? json['start_date']),
      recurrenceMode: recurrenceMode,
      interval: interval,
      unit: unit,
      days: days,
      endMode: endMode,
      endDate: endDate,
      occurrenceCount: occurrenceCount,
      enabled: (json['enabled'] as bool?) ?? true,
      transfer: json['transfer'] is Map<String, dynamic>
          ? TransferLink.fromJson(json['transfer'] as Map<String, dynamic>)
          : null,
      version: (json['version'] as num?)?.toInt(),
      color: normalizeEventColor(json['color'] ?? json['colour']),
      categoryId: json['categoryId'] as String?,
      categoryHidden: (json['categoryHidden'] as bool?) ?? false,
      kind: (json['kind'] as String?) ?? 'standard',
      loan: (json['loan'] as Map?)?.cast<String, dynamic>(),
      offsetStreamIds: [
        for (final id in (json['offsetStreamIds'] as List?) ?? const []) '$id',
      ],
      offsetHidden: json['offsetHidden'] == true,
      amountExpr: json['amountExpr'] as String?,
      intervalExpr: json['intervalExpr'] as String?,
      occurrenceCountExpr: json['occurrenceCountExpr'] as String?,
      exprErrors: _jsonMap(json['exprErrors']),
      resolvedDifferently: json['formulaResolvedDifferently'] == true,
      label: _optionalLabel(json['label']),
      createdAt: parseTimestamp(json['createdAt']),
      updatedAt: parseTimestamp(json['updatedAt']),
      overrides: {
        for (final o in (json['overrides'] as List?) ?? const [])
          parseDate((o as Map)['date']): OccurrenceOverride(
            direction: EventDirection.fromJson(o['direction'] as String),
            amount: parseMoney(o['amount']),
            amountExpr: o['amountExpr'] as String?,
            exprError: _jsonMap(o['exprError']),
          ),
      },
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'streamId': streamId,
    'name': name,
    'label': label,
    'direction': direction.toJson(),
    'amount': moneyToJson(amount),
    'startDate': formatDate(startDate),
    'recurrenceMode': recurrenceMode.toJson(),
    'interval': interval,
    'unit': unit?.toJson(),
    'frequency': frequency.toJson(),
    'days': frequency.days,
    'endMode': endMode.toJson(),
    'endDate': endDate == null ? null : formatDate(endDate!),
    'occurrenceCount': occurrenceCount,
    'enabled': enabled,
    'transfer': transfer?.toJson(),
    'color': color,
    'categoryId': categoryId,
    'categoryHidden': categoryHidden,
    if (isLoan || isSync) 'kind': kind,
    if (isLoan) 'loan': loan,
    if (isLoan) 'offsetStreamIds': offsetStreamIds,
    if (offsetHidden) 'offsetHidden': true,
    if (amountExpr != null) 'amountExpr': amountExpr,
    if (intervalExpr != null) 'intervalExpr': intervalExpr,
    if (occurrenceCountExpr != null) 'occurrenceCountExpr': occurrenceCountExpr,
    if (exprErrors != null) 'exprErrors': exprErrors,
  };

  Map<String, dynamic> toCreateJson() => isSync ? toSyncJson() : _createJson();

  /// A sync's body (create, preview or PATCH): only its date, balance (or
  /// formula) and enabled flag; the server fixes the rest (spec 015 S9).
  Map<String, dynamic> toSyncJson() => {
    'kind': 'sync',
    'amount': moneyToJson(amount),
    'startDate': formatDate(startDate),
    'enabled': enabled,
    if (ServerFeatures.variables && amountExpr != null)
      'amountExpr': amountExpr,
  };

  Map<String, dynamic> _createJson() => {
    'name': name,
    'label': label,
    'direction': direction.toJson(),
    'amount': moneyToJson(amount),
    'startDate': formatDate(startDate),
    'recurrenceMode': recurrenceMode.toJson(),
    if (interval != null) 'interval': interval,
    if (unit != null) 'unit': unit!.toJson(),
    // The structured rule (rule, interval, days); the server prefers it.
    'frequency': {
      ...frequency.toJson(),
      if (ServerFeatures.variables && intervalExpr != null)
        'intervalExpr': intervalExpr,
    },
    'endMode': endMode.toJson(),
    if (endDate != null) 'endDate': formatDate(endDate!),
    if (occurrenceCount != null) 'occurrenceCount': occurrenceCount,
    'enabled': enabled,
    // Always sent: null on a patch turns a transfer back into a plain series.
    'transferToStreamId': transfer?.peerStreamId,
    // The category (its name and colour come from it); the name above is
    // its legacy alias for older servers. No `color`: on the server that
    // would recolour the whole category.
    if (categoryId != null) 'categoryId': categoryId,
    // Spec 002: a loan's kind and terms (kind cannot change on a patch).
    if (isLoan) 'kind': kind,
    if (isLoan) 'loan': loan,
    if (isLoan && offsetChange != null) 'offsetStreamIds': offsetChange,
    // Spec 010: formula texts, only when set and the server supports them.
    if (ServerFeatures.variables && amountExpr != null)
      'amountExpr': amountExpr,
    if (ServerFeatures.variables && occurrenceCountExpr != null)
      'occurrenceCountExpr': occurrenceCountExpr,
  };

  BudgetEvent copyWith({
    String? id,
    String? streamId,
    String? name,
    EventDirection? direction,
    Decimal? amount,
    DateTime? startDate,
    RecurrenceMode? recurrenceMode,
    int? interval,
    RecurrenceUnit? unit,
    EndMode? endMode,
    DateTime? endDate,
    int? occurrenceCount,
    bool? enabled,
    TransferLink? transfer,
    bool clearTransfer = false,
    bool clearInterval = false,
    bool clearUnit = false,
    bool clearEndDate = false,
    bool clearOccurrenceCount = false,
    int? version,
    bool clearVersion = false,
    String? color,
    bool clearColor = false,
    List<int>? days,
    String? categoryId,
    bool? categoryHidden,
    String? kind,
    Map<String, dynamic>? loan,
    List<String>? offsetStreamIds,
    List<String>? offsetChange,
    bool clearOffsetChange = false,
    String? amountExpr,
    String? intervalExpr,
    String? occurrenceCountExpr,
    String? label,
    bool clearLabel = false,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    // Formula texts are not carried over: a copy is an edit draft, and a
    // plain edit must clear the formula (spec 010 rule 2). Pass them to
    // keep or set one.
    return BudgetEvent(
      amountExpr: amountExpr,
      intervalExpr: intervalExpr,
      occurrenceCountExpr: occurrenceCountExpr,
      offsetStreamIds: offsetStreamIds ?? this.offsetStreamIds,
      offsetHidden: offsetHidden,
      offsetChange: clearOffsetChange
          ? null
          : (offsetChange ?? this.offsetChange),
      categoryId: categoryId ?? this.categoryId,
      categoryHidden: categoryHidden ?? this.categoryHidden,
      days: days ?? this.days,
      color: clearColor ? null : (color ?? this.color),
      version: clearVersion ? null : (version ?? this.version),
      transfer: clearTransfer ? null : (transfer ?? this.transfer),
      id: id ?? this.id,
      streamId: streamId ?? this.streamId,
      name: name ?? this.name,
      label: clearLabel ? null : (label ?? this.label),
      direction: direction ?? this.direction,
      amount: amount ?? this.amount,
      startDate: startDate ?? this.startDate,
      recurrenceMode: recurrenceMode ?? this.recurrenceMode,
      interval: clearInterval ? null : (interval ?? this.interval),
      unit: clearUnit ? null : (unit ?? this.unit),
      endMode: endMode ?? this.endMode,
      endDate: clearEndDate ? null : (endDate ?? this.endDate),
      occurrenceCount: clearOccurrenceCount
          ? null
          : (occurrenceCount ?? this.occurrenceCount),
      enabled: enabled ?? this.enabled,
      overrides: overrides,
      kind: kind ?? this.kind,
      loan: loan ?? this.loan,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// "#RRGGBB" (uppercase) from "#rrggbb" / "rrggbb"; null for anything
/// else (an unknown value falls back to the positional colour).
String? normalizeEventColor(Object? raw) {
  if (raw is! String) return null;
  final m = RegExp(r'^#?([0-9a-fA-F]{6})$').firstMatch(raw.trim());
  return m == null ? null : '#${m[1]!.toUpperCase()}';
}

/// A once-off override of one occurrence's amount and direction.
class OccurrenceOverride {
  const OccurrenceOverride({
    required this.direction,
    required this.amount,
    this.amountExpr,
    this.exprError,
  });

  final EventDirection direction;
  final Decimal amount;

  /// The amount's formula text (spec 010); null when plain. Not part of
  /// equality (the amount is what counts).
  final String? amountExpr;

  /// `{code, message}` when [amountExpr] no longer resolves.
  final Map<String, dynamic>? exprError;

  Decimal get signed => direction == EventDirection.credit ? amount : -amount;

  @override
  bool operator ==(Object other) =>
      other is OccurrenceOverride &&
      other.direction == direction &&
      other.amount == amount;

  @override
  int get hashCode => Object.hash(direction, amount);
}

/// The other side of a transfer, as seen from one series.
class TransferLink {
  const TransferLink({
    this.id,
    this.peerEventId,
    required this.peerStreamId,
    this.peerStreamName,
    this.peerReadable = true,
  });

  /// False when I can't see the other stream (its names are withheld).
  final bool peerReadable;

  final String? id;
  final String? peerEventId;
  final String peerStreamId;
  final String? peerStreamName;

  factory TransferLink.fromJson(Map<String, dynamic> json) => TransferLink(
    id: json['id'] as String?,
    peerEventId: json['peerEventId'] as String?,
    peerStreamId: (json['peerStreamId'] as String?) ?? '',
    peerStreamName: json['peerStreamName'] as String?,
    peerReadable: json['peerReadable'] as bool? ?? true,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'peerEventId': peerEventId,
    'peerStreamId': peerStreamId,
    'peerStreamName': peerStreamName,
    'peerReadable': peerReadable,
  };

  String get streamLabel =>
      !peerReadable ? 'Private stream' : (peerStreamName ?? 'another stream');
}

/// The other stream of a transfer, from this side: "From: Everyday"
/// (money in) / "To: Savings" (money out).
String transferPhrase(BudgetEvent t) {
  final link = t.transfer;
  if (link == null) return '';
  final dir = t.direction == EventDirection.debit ? 'To' : 'From';
  return '$dir: ${link.streamLabel}';
}

String? _optionalLabel(Object? raw) {
  if (raw is! String) return null;
  final v = raw.trim();
  return v.isEmpty ? null : v;
}

/// Category name plus optional ": <label>". [empty] is used when the
/// category name is blank (timeline lanes use `'Event'`, list rows
/// `'Untitled'`).
String eventTitle(BudgetEvent t, {String empty = ''}) {
  final name = t.name.trim();
  final base = name.isEmpty ? empty : name;
  final extra = (t.label ?? '').trim();
  if (extra.isEmpty) return base;
  return base.isEmpty ? extra : '$base: $extra';
}

/// Timeline / popup label: transfers add the other stream, e.g.
/// "Top up · From: Everyday" (in) / "Top up · To: Savings" (out); an
/// unnamed transfer is just "From: Everyday". A user label is inserted
/// after the category ("Salary: Bonus", or "Save: Bonus · To: Ops").
String eventLabel(BudgetEvent t) {
  final title = eventTitle(t);
  if (t.transfer == null) return title;
  final tail = transferPhrase(t);
  final head = title.trim();
  return head.isEmpty ? tail : '$head · $tail';
}

class BalancePoint {
  const BalancePoint({required this.date, required this.closingBalance});

  final DateTime date;
  final Decimal closingBalance;

  factory BalancePoint.fromJson(Map<String, dynamic> json) {
    return BalancePoint(
      date: parseDate(json['date']),
      closingBalance: parseMoney(
        json['closingBalance'] ??
            json['closing_balance'] ??
            json['balance'] ??
            json['closing'],
      ),
    );
  }
}

class Occurrence {
  const Occurrence({
    required this.eventId,
    required this.date,
    required this.signedDelta,
    this.skipped = false,
    this.streamId,
    this.netted = false,
    this.component,
    this.derived = false,
    this.payout = false,
    this.flat = false,
    this.syncBalance,
    this.calculated,
    this.superseded = false,
  });

  final String eventId;
  final DateTime date;
  final Decimal signedDelta;
  final bool skipped;

  /// "interest" for a loan's interest charge.
  final String? component;

  /// Computed by the server's loan walk, not a stored occurrence: no skip,
  /// override or trim actions.
  final bool derived;

  /// The interest charged on the day a loan was paid off.
  final bool payout;

  /// A flat-rate loan's interest instalment.
  final bool flat;

  /// Spec 015: a sync's pin ([signedDelta] is its drift, 0 when
  /// [superseded]).
  bool get isSync => component == 'sync';

  /// A sync's actual balance (what the day closes at when it wins).
  final Decimal? syncBalance;

  /// A sync's day close before the pin.
  final Decimal? calculated;

  /// A later sync on the same day applies instead.
  final bool superseded;

  /// A sync's drift: actual − calculated.
  Decimal? get drift => syncBalance == null || calculated == null
      ? null
      : syncBalance! - calculated!;

  /// Combined view: the other stream this occurrence belongs to (null: the
  /// stream being viewed).
  final String? streamId;

  /// Combined view: a transfer between two included streams. It still shows,
  /// but nets out of the day's money in / out.
  final bool netted;

  Occurrence tagged({String? streamId, bool netted = false}) => Occurrence(
    eventId: eventId,
    date: date,
    signedDelta: signedDelta,
    skipped: skipped,
    streamId: streamId,
    netted: netted,
    component: component,
    derived: derived,
    payout: payout,
    flat: flat,
    syncBalance: syncBalance,
    calculated: calculated,
    superseded: superseded,
  );

  factory Occurrence.fromJson(Map<String, dynamic> json) {
    return Occurrence(
      eventId: (json['eventId'] ?? json['event_id']) as String,
      date: parseDate(json['date']),
      signedDelta: parseMoney(
        json['signedDelta'] ?? json['signed_delta'] ?? '0',
      ),
      skipped: (json['skipped'] as bool?) ?? false,
      component: json['component'] as String?,
      derived: json['derived'] == true,
      payout: json['payout'] == true,
      flat: json['flat'] == true,
      syncBalance: json['syncBalance'] == null
          ? null
          : parseMoney(json['syncBalance']),
      calculated: json['calculated'] == null
          ? null
          : parseMoney(json['calculated']),
      superseded: json['superseded'] == true,
    );
  }
}

/// Spec 015: one sync's outcome from `/balance` or `/project` (`syncs`).
class SyncRecord {
  const SyncRecord({
    required this.eventId,
    required this.date,
    required this.balance,
    this.calculated,
    this.superseded = false,
    this.beforeSeed = false,
  });

  final String eventId;
  final DateTime date;
  final Decimal balance;

  /// The day's close before the pin; null before the seed.
  final Decimal? calculated;

  /// A later sync on the same day applies instead.
  final bool superseded;

  /// Dated before the stream's start: no effect.
  final bool beforeSeed;

  Decimal? get drift => calculated == null ? null : balance - calculated!;

  factory SyncRecord.fromJson(Map<String, dynamic> json) => SyncRecord(
    eventId: json['eventId'] as String,
    date: parseDate(json['date']),
    balance: parseMoney(json['balance']),
    calculated: json['calculated'] == null
        ? null
        : parseMoney(json['calculated']),
    superseded: json['superseded'] == true,
    beforeSeed: json['beforeSeed'] == true,
  );

  Map<String, dynamic> toJson() => {
    'eventId': eventId,
    'date': formatDate(date),
    'balance': moneyToJson(balance),
    'calculated': calculated == null ? null : moneyToJson(calculated!),
    'drift': drift == null ? null : moneyToJson(drift!),
    'superseded': superseded,
    'beforeSeed': beforeSeed,
  };
}

class BalanceSeries {
  const BalanceSeries({
    required this.points,
    this.occurrences = const [],
    this.syncOccurrences = const [],
    this.syncs = const {},
  });

  final List<BalancePoint> points;

  /// Every occurrence but the syncs' pins (spec 015): those are
  /// [syncOccurrences], drawn as exact markers and never counted as money
  /// in / out, grouped or laned.
  final List<Occurrence> occurrences;

  /// The syncs' pins in the window, by date (winners and superseded).
  final List<Occurrence> syncOccurrences;

  /// Every sync's outcome by event id (also before-window and before-seed
  /// ones).
  final Map<String, SyncRecord> syncs;

  factory BalanceSeries.fromJson(dynamic data) {
    if (data is List) {
      return BalanceSeries(
        points: data
            .cast<Map<String, dynamic>>()
            .map(BalancePoint.fromJson)
            .toList(),
      );
    }
    if (data is Map<String, dynamic>) {
      final pointsRaw =
          data['points'] ?? data['balances'] ?? data['data'] ?? const [];
      final occRaw = data['occurrences'] ?? const [];
      final all = (occRaw as List)
          .cast<Map<String, dynamic>>()
          .map(Occurrence.fromJson)
          .toList();
      final hasSync = all.any((o) => o.isSync);
      final syncsRaw = data['syncs'];
      return BalanceSeries(
        points: (pointsRaw as List)
            .cast<Map<String, dynamic>>()
            .map(BalancePoint.fromJson)
            .toList(),
        occurrences: hasSync
            ? [
                for (final o in all)
                  if (!o.isSync) o,
              ]
            : all,
        syncOccurrences: hasSync
            ? [
                for (final o in all)
                  if (o.isSync) o,
              ]
            : const [],
        syncs: syncsRaw is List
            ? {
                for (final r in syncsRaw.cast<Map<String, dynamic>>())
                  r['eventId'] as String: SyncRecord.fromJson(r),
              }
            : const {},
      );
    }
    throw FormatException('Unexpected balance response shape');
  }
}

enum RoundingMode {
  nearest,
  atLeast,
  atMost;

  String toJson() {
    switch (this) {
      case RoundingMode.nearest:
        return 'nearest';
      case RoundingMode.atLeast:
        return 'atLeast';
      case RoundingMode.atMost:
        return 'atMost';
    }
  }
}

/// The six event-planning variables the solver can fill in (§4.1).
enum SolveVar {
  startDate,
  endDate,
  amount,
  total,
  interval,
  count;

  String get label => switch (this) {
    SolveVar.startDate => 'start date',
    SolveVar.endDate => 'end date',
    SolveVar.amount => 'amount each time',
    SolveVar.total => 'total amount',
    SolveVar.interval => 'frequency',
    SolveVar.count => 'count',
  };

  static SolveVar? tryParse(String value) {
    for (final v in SolveVar.values) {
      if (v.name == value) return v;
    }
    return null;
  }
}

/// Any subset of the planning variables; the server fills in the rest.
class SolveRequest {
  const SolveRequest({
    required this.name,
    required this.direction,
    required this.unit,
    this.startDate,
    this.endDate,
    this.amount,
    this.interval,
    this.occurrenceCount,
    this.targetTotal,
    this.targetBalance,
    this.rounding = RoundingMode.nearest,
  });

  /// Balance target mode: the stream balance wanted on [endDate]; the
  /// server sets the total to `target − projected balance`.
  final Decimal? targetBalance;

  final String name;
  final EventDirection direction;
  final RecurrenceUnit unit;
  final DateTime? startDate;
  final DateTime? endDate;
  final Decimal? amount;
  final int? interval;
  final int? occurrenceCount;
  final Decimal? targetTotal;
  final RoundingMode rounding;

  SolveRequest withDefaults({DateTime? startDate, int? interval}) =>
      SolveRequest(
        name: name,
        direction: direction,
        unit: unit,
        startDate: startDate ?? this.startDate,
        endDate: endDate,
        amount: amount,
        interval: interval ?? this.interval,
        occurrenceCount: occurrenceCount,
        targetTotal: targetTotal,
        targetBalance: targetBalance,
        rounding: rounding,
      );

  Map<String, dynamic> toJson() => {
    'name': name,
    'direction': direction.toJson(),
    'unit': unit.toJson(),
    if (startDate != null) 'startDate': formatDate(startDate!),
    if (endDate != null) 'endDate': formatDate(endDate!),
    if (amount != null) 'amount': moneyToJson(amount!),
    if (interval != null) 'interval': interval,
    if (occurrenceCount != null) 'occurrenceCount': occurrenceCount,
    if (targetTotal != null && targetBalance == null)
      'targetTotal': moneyToJson(targetTotal!),
    if (targetBalance != null) 'targetBalance': moneyToJson(targetBalance!),
    'rounding': rounding.toJson(),
  };
}

class SolveValues {
  const SolveValues({
    this.startDate,
    this.endDate,
    this.lastOccurrenceDate,
    this.amount,
    this.total,
    this.actualTotal,
    this.interval,
    this.count,
  });

  final DateTime? startDate;
  final DateTime? endDate;
  final DateTime? lastOccurrenceDate;
  final Decimal? amount;
  final Decimal? total;

  /// `amount × count`; differs from [total] when rounding was needed.
  final Decimal? actualTotal;
  final int? interval;
  final int? count;

  factory SolveValues.fromJson(Map<String, dynamic> json) {
    DateTime? date(String key) =>
        json[key] == null ? null : parseDate(json[key]);
    Decimal? money(String key) =>
        json[key] == null ? null : parseMoney(json[key]);
    return SolveValues(
      startDate: date('startDate'),
      endDate: date('endDate'),
      lastOccurrenceDate: date('lastOccurrenceDate'),
      amount: money('amount'),
      total: money('total'),
      actualTotal: money('actualTotal'),
      interval: json['interval'] as int?,
      count: json['count'] as int?,
    );
  }
}

class SolveResult {
  const SolveResult({
    this.event,
    this.previewOccurrences = const [],
    this.values = const SolveValues(),
    this.solved = const {},
    this.needsMore = 0,
    this.needsOneOf = const [],
    this.message,
    this.balanceTarget,
    this.onTrack = false,
  });

  /// Set in balance target mode: projected balance on the end date and the
  /// gap the plan covers.
  final BalanceTargetInfo? balanceTarget;

  /// Balance target already met without a new event.
  final bool onTrack;

  /// Null while the inputs are not yet enough to determine an event.
  final BudgetEvent? event;
  final List<Occurrence> previewOccurrences;
  final SolveValues values;

  /// Variables the server calculated rather than received.
  final Set<SolveVar> solved;

  /// How many more values the user must fill in, when [event] is null.
  final int needsMore;
  final List<SolveVar> needsOneOf;
  final String? message;

  bool get isComplete => event != null;

  factory SolveResult.fromJson(Map<String, dynamic> json) {
    List<SolveVar> vars(String key) => [
      for (final raw in (json[key] as List? ?? const []))
        ?SolveVar.tryParse(raw.toString()),
    ];
    final eventJson = json['event'];
    final valuesJson = json['values'];
    final previewRaw = json['previewOccurrences'] as List? ?? const [];
    return SolveResult(
      event: eventJson is Map<String, dynamic>
          ? BudgetEvent.fromJson(eventJson)
          : null,
      previewOccurrences: previewRaw
          .cast<Map<String, dynamic>>()
          .map(Occurrence.fromJson)
          .toList(),
      values: valuesJson is Map<String, dynamic>
          ? SolveValues.fromJson(valuesJson)
          : const SolveValues(),
      solved: vars('solved').toSet(),
      needsMore: (json['needsMore'] as int?) ?? 0,
      needsOneOf: vars('needsOneOf'),
      message: json['message'] as String?,
      balanceTarget: json['balanceTarget'] is Map<String, dynamic>
          ? BalanceTargetInfo.fromJson(json['balanceTarget'])
          : null,
      onTrack: json['status'] == 'onTrack',
    );
  }
}

class BalanceTargetInfo {
  const BalanceTargetInfo({
    required this.targetBalance,
    required this.projectedBalance,
    required this.gap,
  });

  final Decimal targetBalance;
  final Decimal projectedBalance;
  final Decimal gap;

  factory BalanceTargetInfo.fromJson(Map<String, dynamic> json) =>
      BalanceTargetInfo(
        targetBalance: parseMoney(json['targetBalance']),
        projectedBalance: parseMoney(json['projectedBalance']),
        gap: parseMoney(json['gap']),
      );
}

/// Lowest point and runway from `GET /streams/:id/insights`.
class BalanceInsights {
  const BalanceInsights({
    this.lowestDate,
    this.lowestBalance,
    this.alertDate,
    this.zeroDate,
    this.horizonDays = 1825,
    this.days = 365,
  });

  final DateTime? lowestDate;
  final double? lowestBalance;

  /// First day below the alert threshold (null: not within horizon).
  final DateTime? alertDate;

  /// First day below zero (null: not within horizon).
  final DateTime? zeroDate;
  final int horizonDays;
  final int days;

  factory BalanceInsights.fromJson(Map<String, dynamic> json) {
    final low = json['lowest'];
    DateTime? date(Object? v) => v == null ? null : parseDate(v);
    return BalanceInsights(
      lowestDate: low is Map ? date(low['date']) : null,
      lowestBalance: low is Map
          ? double.tryParse(low['balance'].toString())
          : null,
      alertDate: date(json['alertDate']),
      zeroDate: date(json['zeroDate']),
      horizonDays: (json['horizonDays'] as int?) ?? 1825,
      days: (json['days'] as int?) ?? 365,
    );
  }
}

/// An event category of a stream (the server's `categories`): every event
/// has exactly one; its name is the events' name and its colour their
/// graph lines'. Names are unique per stream (case-insensitive, trimmed).
class Category {
  const Category({
    required this.id,
    required this.streamId,
    required this.name,
    required this.color,
    this.hidden = false,
    this.eventCount = 0,
    this.eventCountSubtree = 0,
    this.version,
    this.parentId,
    this.sortOrder = 0,
    this.depth = 0,
  });

  final String id;
  final String streamId;
  final String name;

  /// "#RRGGBB".
  final String color;

  /// Hidden from the timeline and left out of the balance (eye menu).
  final bool hidden;

  /// Events in it when listed (the live count comes from the events).
  final int eventCount;

  /// [eventCount] plus events in every child.
  final int eventCountSubtree;
  final int? version;

  /// Null: a top-level category.
  final String? parentId;
  final int sortOrder;

  /// 0 at the top, 1 under a parent.
  final int depth;

  factory Category.fromJson(Map<String, dynamic> j) => Category(
    id: j['id'] as String,
    streamId: (j['streamId'] ?? '') as String,
    name: (j['name'] ?? '') as String,
    color: normalizeEventColor(j['color']) ?? '#3D6FD8',
    hidden: (j['hidden'] as bool?) ?? false,
    eventCount: (j['eventCount'] as num?)?.toInt() ?? 0,
    eventCountSubtree:
        (j['eventCountSubtree'] as num?)?.toInt() ??
        (j['eventCount'] as num?)?.toInt() ??
        0,
    version: (j['version'] as num?)?.toInt(),
    parentId: j['parentId'] as String?,
    sortOrder: (j['sortOrder'] as num?)?.toInt() ?? 0,
    depth: (j['depth'] as num?)?.toInt() ?? (j['parentId'] == null ? 0 : 1),
  );

  Category copyWith({
    String? name,
    String? color,
    bool? hidden,
    int? eventCount,
    int? eventCountSubtree,
    String? parentId,
    bool clearParent = false,
    int? sortOrder,
    int? depth,
  }) => Category(
    id: id,
    streamId: streamId,
    name: name ?? this.name,
    color: color ?? this.color,
    hidden: hidden ?? this.hidden,
    eventCount: eventCount ?? this.eventCount,
    eventCountSubtree: eventCountSubtree ?? this.eventCountSubtree,
    version: version,
    parentId: clearParent ? null : (parentId ?? this.parentId),
    sortOrder: sortOrder ?? this.sortOrder,
    depth: depth ?? this.depth,
  );
}

/// Longest category name (the server's limit).
const int maxCategoryNameLength = 60;

/// [raw] as the server stores a category name: trimmed, inner runs of
/// spaces collapsed, then Title Case per word.
String normalizeCategoryName(String raw) =>
    titleCaseCategoryName(raw.trim().replaceAll(RegExp(r'\s+'), ' '));

/// [raw] as the server stores a new or renamed stream: trimmed, inner
/// runs of spaces collapsed, then Title Case per word. Existing names
/// are not rewritten until the stream is renamed.
String normalizeStreamName(String raw) =>
    titleCaseCategoryName(raw.trim().replaceAll(RegExp(r'\s+'), ' '));

/// Title-case a category name that is already trimmed and single-spaced.
///
/// Uppercases the first letter of each space-separated word, and the
/// letter after '-' or '/'. A word that already contains an uppercase
/// letter (AGL, eBay, iCloud) is left untouched. Never lowercases.
String titleCaseCategoryName(String name) {
  if (name.isEmpty) return name;
  return name.split(' ').map(_titleCaseCategoryWord).join(' ');
}

String _titleCaseCategoryWord(String word) {
  if (word.isEmpty) return word;
  for (final r in word.runes) {
    final c = String.fromCharCode(r);
    if (c != c.toLowerCase()) return word;
  }
  final buf = StringBuffer();
  var cap = true;
  for (final r in word.runes) {
    final c = String.fromCharCode(r);
    if (cap && c != c.toUpperCase()) {
      buf.write(c.toUpperCase());
      cap = false;
    } else {
      buf.write(c);
      cap = c == '-' || c == '/';
    }
  }
  return buf.toString();
}

/// Natural, case-insensitive order of category names ("Bill 2" before
/// "Bill 10", "apple" beside "Apple"); ties fall back to the exact text.
int compareCategoryNames(String a, String b) {
  final x = a.toLowerCase(), y = b.toLowerCase();
  var i = 0, j = 0;
  bool digit(int c) => c >= 0x30 && c <= 0x39;
  while (i < x.length && j < y.length) {
    final cx = x.codeUnitAt(i), cy = y.codeUnitAt(j);
    if (digit(cx) && digit(cy)) {
      var ei = i, ej = j;
      while (ei < x.length && digit(x.codeUnitAt(ei))) {
        ei++;
      }
      while (ej < y.length && digit(y.codeUnitAt(ej))) {
        ej++;
      }
      final nx = x.substring(i, ei).replaceFirst(RegExp(r'^0+(?=\d)'), '');
      final ny = y.substring(j, ej).replaceFirst(RegExp(r'^0+(?=\d)'), '');
      if (nx.length != ny.length) return nx.length - ny.length;
      final c = nx.compareTo(ny);
      if (c != 0) return c;
      i = ei;
      j = ej;
      continue;
    }
    if (cx != cy) return cx - cy;
    i++;
    j++;
  }
  final rest = (x.length - i) - (y.length - j);
  if (rest != 0) return rest;
  return a.compareTo(b);
}

/// [list] sorted by name with [compareCategoryNames] (a new list): the
/// order every category list shows.
List<Category> sortedCategories(Iterable<Category> list) =>
    [...list]..sort((a, b) => compareCategoryNames(a.name, b.name));

/// Why [raw] can't name a new (or renamed, [except] = its id) category of
/// [existing]; null when it can.
String? categoryNameProblem(
  String raw,
  Iterable<Category> existing, {
  String? except,
}) {
  final name = normalizeCategoryName(raw);
  if (name.isEmpty) return 'Enter a name';
  if (name.length > maxCategoryNameLength) {
    return 'At most $maxCategoryNameLength characters';
  }
  final lower = name.toLowerCase();
  // Sync is a transaction kind. The reserved category may exist for
  // the server, but users must not create or rename to that label.
  if (lower == 'sync') {
    return 'Sync is a transaction type, not a category';
  }
  for (final c in existing) {
    if (c.id != except && c.name.toLowerCase() == lower) {
      return 'A category named "${c.name}" already exists';
    }
  }
  return null;
}

/// What the server advertises in `GET /api/auth/config` `features`
/// (spec 010). Set at sign-in; formula keys are only sent when on.
class ServerFeatures {
  ServerFeatures._();

  /// Variables and formula fields (`FEATURE_VARIABLES`). Off until the
  /// config says otherwise.
  static bool variables = false;
}

Map<String, dynamic>? _jsonMap(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : null;

/// An owner-level variable (spec 010): written by its bare name in formula
/// fields.
class Variable {
  const Variable({
    required this.id,
    required this.name,
    required this.unit,
    required this.expr,
    required this.value,
    this.description,
    this.displayDecimals,
    this.problem,
    this.version,
    this.usageCount = 0,
  });

  final String id;

  /// Canonical case.
  final String name;

  /// `money`, `percent` or `number`.
  final String unit;

  /// The value as written: a number or a formula over other variables.
  final String expr;

  /// The resolved value (the last good one while [problem] is set).
  final Decimal value;
  final String? description;
  final int? displayDecimals;

  /// `{code, message}` when [expr] no longer resolves.
  final Map<String, dynamic>? problem;
  final int? version;

  /// Fields and variables referencing this one.
  final int usageCount;

  factory Variable.fromJson(Map<String, dynamic> json) => Variable(
    id: json['id'] as String,
    name: json['name'] as String,
    unit: (json['unit'] as String?) ?? 'number',
    expr: '${json['expr'] ?? json['value'] ?? ''}',
    value: Decimal.parse('${json['value'] ?? '0'}'),
    description: json['description'] as String?,
    displayDecimals: (json['displayDecimals'] as num?)?.toInt(),
    problem: _jsonMap(json['problem']),
    version: (json['version'] as num?)?.toInt(),
    usageCount: (json['usageCount'] as num?)?.toInt() ?? 0,
  );
}
