import 'package:decimal/decimal.dart';

import 'api_client.dart';
import '../features/planning/goal_models.dart';
import '../features/timeline/perf_hud.dart';
import '../features/timeline/date_range.dart';
import '../features/timeline/saved_view.dart';
import 'models.dart';
import 'category_tree.dart';
import '../features/loans/loan_models.dart';

/// `GET /api/streams`: accessible streams in my saved home-list order.
class StreamList {
  const StreamList(this.streams, {this.lastStreamId});
  final List<BudgetStream> streams;
  final String? lastStreamId;
}

/// `/api/prefs`: my own preferences, kept on the server so they outlive
/// this browser's local storage (which a browser may clear).
class PrefsRepository {
  PrefsRepository(this._api);

  final ApiClient _api;

  /// My saved date range (null: never saved).
  Future<StoredDateRange?> loadDateRange() async {
    final data = await _api.get('/api/prefs');
    return data is Map ? StoredDateRange.fromJson(data['dateRange']) : null;
  }

  /// Saves my date range. [keepalive]: the page may be going away (hide /
  /// unload), so the request must outlive it (fire and forget).
  Future<void> saveDateRange(
    StoredDateRange range, {
    bool keepalive = false,
  }) async {
    if (keepalive) {
      _api.putKeepalive('/api/prefs/date-range', range.toJson());
      return;
    }
    await _api.put('/api/prefs/date-range', body: range.toJson());
  }
}

class StreamRepository {
  StreamRepository(this._api);

  final ApiClient _api;

  /// My streams and those shared with me (in my saved order), plus the
  /// one I opened last (null when none or no longer accessible).
  Future<StreamList> list() async {
    final data = await _api.get('/api/streams');
    final last = data is Map<String, dynamic> ? data['lastStreamId'] : null;
    return StreamList(
      _asList(data).map(BudgetStream.fromJson).toList(),
      lastStreamId: last?.toString(),
    );
  }

  /// Saves my home-list order (owned and shared). Missing accessible
  /// ids are appended; the response is the updated list.
  Future<StreamList> reorder(List<String> ids) async {
    final data = await _api.patch('/api/streams/reorder', body: {'ids': ids});
    final last = data is Map<String, dynamic> ? data['lastStreamId'] : null;
    return StreamList(
      _asList(data).map(BudgetStream.fromJson).toList(),
      lastStreamId: last?.toString(),
    );
  }

  Future<BudgetStream> get(String id) async {
    final data = await _api.get('/api/streams/$id');
    return BudgetStream.fromJson(data as Map<String, dynamic>);
  }

  /// Remember [id] as my last-opened stream (the next sign-in lands there).
  Future<void> markOpened(String id) async {
    await _api.post('/api/streams/$id/opened');
  }

  /// My saved timeline view of stream [id] (null: none saved yet).
  Future<SavedView?> loadView(String id) async {
    final data = await _api.get('/api/streams/$id/view');
    return data is Map ? SavedView.fromJson(data['view']) : null;
  }

  /// Saves my timeline view of stream [id]. [keepalive]: the page may be
  /// going away (hide / unload), so the request must outlive it.
  Future<void> saveView(
    String id,
    SavedView view, {
    bool keepalive = false,
  }) async {
    if (keepalive) {
      _api.putKeepalive('/api/streams/$id/view', view.toJson());
      return;
    }
    await _api.put('/api/streams/$id/view', body: view.toJson());
  }

  Future<BudgetStream> create(BudgetStream draft) async {
    final data = await _api.post('/api/streams', body: draft.toCreateJson());
    return BudgetStream.fromJson(data as Map<String, dynamic>);
  }

  /// With [force], the version is left out (last write wins).
  Future<BudgetStream> update(BudgetStream stream, {bool force = false}) async {
    final body = stream.toPatchJson();
    if (force) body.remove('version');
    final data = await _api.patch('/api/streams/${stream.id}', body: body);
    return BudgetStream.fromJson(data as Map<String, dynamic>);
  }

  /// Deletes the stream and its events; [transfers] says what happens
  /// to the far side of its transfers in other streams.
  Future<void> delete(
    String id, {
    StreamDeleteTransfers transfers = StreamDeleteTransfers.keep,
  }) => _api.delete('/api/streams/$id?transfers=${transfers.name}');

  /// Permanently deletes every transaction in [id], and the far side of
  /// each transfer in other streams. The stream itself stays.
  Future<({int deleted, int counterparts, List<String> affectedStreams})>
  resetEvents(String id) async {
    final data = await _api.delete('/api/streams/$id/events');
    final map = data as Map<String, dynamic>;
    return (
      deleted: (map['deleted'] as num?)?.toInt() ?? 0,
      counterparts: (map['counterparts'] as num?)?.toInt() ?? 0,
      affectedStreams: [
        for (final e in (map['affectedStreams'] as List? ?? const []))
          e.toString(),
      ],
    );
  }

  Future<BalanceSeries> balance(
    String streamId, {
    required DateTime from,
    required DateTime to,
  }) async {
    final data = await _api.get(
      '/api/streams/$streamId/balance',
      query: {'from': formatDate(from), 'to': formatDate(to)},
    );
    perfStart('decode.balance');
    try {
      return BalanceSeries.fromJson(data);
    } finally {
      perfFinish();
    }
  }

  Future<BudgetStream> reorderEvents(
    String streamId,
    List<String> eventIds,
  ) async {
    final data = await _api.patch(
      '/api/streams/$streamId/reorder-events',
      body: {'eventIds': eventIds},
    );
    return BudgetStream.fromJson(data as Map<String, dynamic>);
  }

  Future<BalanceInsights> insights(
    String streamId,
    DateTime from, {
    int days = 365,
    int horizonDays = 1825,
  }) async {
    final data = await _api.get(
      '/api/streams/$streamId/insights',
      query: {
        'from': formatDate(from),
        'days': '$days',
        'horizonDays': '$horizonDays',
      },
    );
    return BalanceInsights.fromJson(data as Map<String, dynamic>);
  }

  /// Solves one balance-goal unknown (`POST /streams/:id/goal`).
  Future<List<Scenario>> scenarios(String streamId) async {
    final data = await _api.get('/api/streams/$streamId/scenarios');
    return [
      for (final j in data as List)
        Scenario.fromJson(Map<String, dynamic>.from(j as Map)),
    ];
  }

  Future<Scenario> createScenario(
    String streamId, {
    required String name,
    required GoalRequest request,
  }) async {
    final data = await _api.post(
      '/api/streams/$streamId/scenarios',
      body: {'name': name, 'request': request.toJson()},
    );
    return Scenario.fromJson(data as Map<String, dynamic>);
  }

  Future<Scenario> updateScenario(
    String streamId,
    String id, {
    String? name,
    bool? included,
    GoalRequest? request,
  }) async {
    final data = await _api.patch(
      '/api/streams/$streamId/scenarios/$id',
      body: {
        'name': ?name,
        'included': ?included,
        if (request != null) 'request': request.toJson(),
      },
    );
    return Scenario.fromJson(data as Map<String, dynamic>);
  }

  Future<void> deleteScenario(String streamId, String id) =>
      _api.delete('/api/streams/$streamId/scenarios/$id');

  Future<GoalResult> goal(String streamId, GoalRequest request) async {
    final data = await _api.post(
      '/api/streams/$streamId/goal',
      body: {
        ...request.toJson(withExprs: false),
        'today': formatDate(DateTime.now()),
      },
    );
    return GoalResult.fromJson(data as Map<String, dynamic>);
  }

  /// Balance as if [extra] (unsaved) events were added.
  Future<BalanceSeries> project(
    String streamId,
    List<BudgetEvent> extra, {
    required DateTime from,
    required DateTime to,
  }) async {
    final data = await _api.post(
      '/api/streams/$streamId/project',
      body: {
        'from': formatDate(from),
        'to': formatDate(to),
        'events': [for (final t in extra) t.toCreateJson()],
      },
    );
    return BalanceSeries.fromJson(data);
  }

  /// The stream's loan summary (`GET /streams/:id/loan-summary`, spec
  /// 002 §8) as of [from] (default today); null when it has no loan.
  Future<LoanSummary?> loanSummary(String streamId, {DateTime? from}) async {
    try {
      final data = await _api.get(
        '/api/streams/$streamId/loan-summary',
        query: {'from': formatDate(from ?? DateTime.now())},
      );
      return LoanSummary.fromJson(data as Map<String, dynamic>);
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// The summary of an unsaved loan [draft] (spec 003 §7: the editor's
  /// live preview), standing in for the saved [replacesEventId]:
  /// `POST /project` with `loanSummaryFrom` and a one-day window.
  Future<LoanSummary?> previewLoan(
    String streamId,
    BudgetEvent draft, {
    String? replacesEventId,
    DateTime? today,
  }) async {
    final day = formatDate(today ?? DateTime.now());
    final data = await _api.post(
      '/api/streams/$streamId/project',
      body: {
        'from': day,
        'to': day,
        'loanSummaryFrom': day,
        'events': [
          {...draft.toCreateJson(), 'replacesEventId': ?replacesEventId},
        ],
      },
    );
    final s = (data as Map)['loanSummary'];
    return s is Map<String, dynamic> ? LoanSummary.fromJson(s) : null;
  }

  /// Spec 015: an unsaved sync [draft]'s outcome on its day (and the other
  /// syncs that day), standing in for the saved [replacesEventId]:
  /// `POST /project` over that one day. The draft's record has an id
  /// starting "preview-".
  Future<List<SyncRecord>> previewSync(
    String streamId,
    BudgetEvent draft, {
    String? replacesEventId,
  }) async {
    final day = formatDate(draft.startDate);
    final data = await _api.post(
      '/api/streams/$streamId/project',
      body: {
        'from': day,
        'to': day,
        'events': [
          {...draft.toSyncJson(), 'replacesEventId': ?replacesEventId},
        ],
      },
    );
    final raw = (data as Map)['syncs'];
    if (raw is! List) return const [];
    return [
      for (final r in raw.cast<Map<String, dynamic>>())
        if (r['date'] == day) SyncRecord.fromJson(r),
    ];
  }

  Future<SolveResult> solve(String streamId, SolveRequest request) async {
    final data = await _api.post(
      '/api/streams/$streamId/solve',
      body: request.toJson(),
    );
    return SolveResult.fromJson(data as Map<String, dynamic>);
  }
}

/// Variables (spec 010): a stream's owner's set
/// (`/api/streams/:id/variables`) and my own (`/api/variables`).
class VariableRepository {
  VariableRepository(this._api);

  final ApiClient _api;

  static List<Variable> _list(Object? data) {
    final raw = data is Map ? data['variables'] : data;
    return [
      for (final j in (raw as List?) ?? const [])
        Variable.fromJson(Map<String, dynamic>.from(j as Map)),
    ];
  }

  String _base(String? streamId) =>
      streamId == null ? '/api/variables' : '/api/streams/$streamId/variables';

  /// The stream owner's variables (every role can read them).
  Future<List<Variable>> list(String streamId) async =>
      _list(await _api.get(_base(streamId)));

  /// My own variables.
  Future<List<Variable>> listMine() async =>
      _list(await _api.get('/api/variables'));

  /// Mine, or the stream owner's with [streamId] (owner or editor).
  /// Throws [ApiException] 409 when the name is taken, 400 on a bad value.
  Future<Variable> create({
    String? streamId,
    required String name,
    required String expr,
    String unit = 'number',
    String? description,
    int? displayDecimals,
  }) async {
    final data = await _api.post(
      _base(streamId),
      body: {
        'name': name,
        'value': expr,
        'unit': unit,
        'description': ?description,
        'displayDecimals': ?displayDecimals,
      },
    );
    return Variable.fromJson(data as Map<String, dynamic>);
  }

  /// Only the given fields change; a [name] change renames every reference.
  Future<Variable> update(
    String id, {
    String? streamId,
    String? name,
    String? expr,
    String? unit,
    String? description,
    int? displayDecimals,
    int? version,
  }) async {
    final data = await _api.patch(
      '${_base(streamId)}/$id',
      body: {
        'name': ?name,
        'value': ?expr,
        'unit': ?unit,
        'description': ?description,
        'displayDecimals': ?displayDecimals,
        'version': ?version,
      },
    );
    return Variable.fromJson(data as Map<String, dynamic>);
  }

  /// Throws [ApiException] 409 while it is in use.
  Future<void> delete(String id, {String? streamId}) =>
      _api.delete('${_base(streamId)}/$id');

  /// `{usages: [...], hidden: n}`: where it is referenced.
  Future<Map<String, dynamic>> usages(String id, {String? streamId}) async =>
      Map<String, dynamic>.from(
        await _api.get('${_base(streamId)}/$id/usages') as Map,
      );

  /// What a change would do, without saving it.
  Future<Map<String, dynamic>> preview(
    String id,
    String expr, {
    String? streamId,
  }) async => Map<String, dynamic>.from(
    await _api.post('${_base(streamId)}/$id/preview', body: {'value': expr})
        as Map,
  );

  /// Fields and variables whose formulas no longer resolve: mine, or
  /// (with [streamId]) the stream owner's that I can see.
  Future<Map<String, dynamic>> attention({String? streamId}) async =>
      Map<String, dynamic>.from(
        await _api.get('${_base(streamId)}/attention') as Map,
      );
}

/// A stream's categories (`/api/streams/:id/categories`).
class CategoryRepository {
  CategoryRepository(this._api);

  final ApiClient _api;

  Future<List<Category>> list(String streamId) async {
    final data = await _api.get('/api/streams/$streamId/categories');
    final raw = data is Map ? data['categories'] : data;
    return [
      for (final j in (raw as List?) ?? const [])
        Category.fromJson(Map<String, dynamic>.from(j as Map)),
    ];
  }

  /// Throws [ApiException] 409 when the name is taken.
  Future<Category> create(
    String streamId, {
    required String name,
    String? color,
    String? parentId,
    bool moveParentEvents = false,
  }) async {
    final data = await _api.post(
      '/api/streams/$streamId/categories',
      body: {
        'name': name,
        'color': ?color,
        'parentId': ?parentId,
        if (moveParentEvents) 'moveParentEvents': true,
      },
    );
    return Category.fromJson(data as Map<String, dynamic>);
  }

  Future<Category> update(
    String streamId,
    String id, {
    String? name,
    String? color,
    bool? hidden,
    String? parentId,
    bool clearParent = false,
    int? sortOrder,
  }) async {
    final data = await _api.patch(
      '/api/streams/$streamId/categories/$id',
      body: {
        'name': ?name,
        'color': ?color,
        'hidden': ?hidden,
        if (clearParent) 'parentId': null,
        if (!clearParent) 'parentId': ?parentId,
        'sortOrder': ?sortOrder,
      },
    );
    return Category.fromJson(data as Map<String, dynamic>);
  }

  /// Sets the sibling order of [ids] under [parentId] (null = top-level).
  Future<List<Category>> reorder(
    String streamId, {
    String? parentId,
    required List<String> ids,
  }) async {
    final data = await _api.post(
      '/api/streams/$streamId/categories/reorder',
      body: {'parentId': parentId, 'ids': ids},
    ) as Map<String, dynamic>;
    final raw = data['categories'];
    return [
      for (final j in (raw as List?) ?? const [])
        Category.fromJson(Map<String, dynamic>.from(j as Map)),
    ];
  }

  /// How many events deleting [id] removes (`events` in it, `counterparts`:
  /// transfers' other sides in other streams).
  Future<({int events, int counterparts, int children})> deletePreview(
    String streamId,
    String id,
  ) async {
    final data = await _api.get(
      '/api/streams/$streamId/categories/$id/delete-preview',
    ) as Map<String, dynamic>;
    return (
      events: (data['events'] as num?)?.toInt() ?? 0,
      counterparts: (data['counterparts'] as num?)?.toInt() ?? 0,
      children: (data['children'] as num?)?.toInt() ?? 0,
    );
  }

  /// Deletes the category and all its events (and their transfer sides).
  Future<void> delete(String streamId, String id) =>
      _api.delete('/api/streams/$streamId/categories/$id');

  /// Deletes all events of [id], keeping the category. Returns the undo
  /// batch (see [EventRepository.undoEndAllOn]) and the deleted ids.
  Future<({String? batchId, List<String> deleted})> deleteEvents(
    String streamId,
    String id,
  ) async {
    final data = await _api.delete(
      '/api/streams/$streamId/categories/$id/events',
    ) as Map<String, dynamic>?;
    return (
      batchId: data?['batchId'] as String?,
      deleted: [
        for (final x in (data?['deletedEvents'] as List?) ?? const [])
          x as String,
      ],
    );
  }

  Future<List<String>> listFavorites(String streamId) async {
    final data = await _api.get('/api/streams/$streamId/category-favorites');
    final raw = data is Map ? data['favorites'] : data;
    return [
      for (final j in (raw as List?) ?? const [])
        (j is Map ? (j['categoryId'] ?? '') : j).toString(),
    ].where((id) => id.isNotEmpty).toList();
  }

  Future<List<String>> addFavorite(String streamId, String id) async {
    final data = await _api.put(
      '/api/streams/$streamId/categories/$id/favorite',
    );
    final raw = data is Map ? data['favorites'] : data;
    return [
      for (final j in (raw as List?) ?? const [])
        (j is Map ? (j['categoryId'] ?? '') : j).toString(),
    ].where((id) => id.isNotEmpty).toList();
  }

  Future<List<String>> removeFavorite(String streamId, String id) async {
    final data = await _api.delete(
      '/api/streams/$streamId/categories/$id/favorite',
    );
    final raw = data is Map ? data['favorites'] : data;
    return [
      for (final j in (raw as List?) ?? const [])
        (j is Map ? (j['categoryId'] ?? '') : j).toString(),
    ].where((id) => id.isNotEmpty).toList();
  }

  /// Categories of [streamId] ordered by this user's assignment usage
  /// (most used first; unused alphabetically). Leaves only; no Sync.
  Future<List<CategoryUsageEntry>> listUsage(String streamId) async {
    final data = await _api.get('/api/streams/$streamId/category-usage');
    final raw = data is Map ? data['categories'] : data;
    return [
      for (final j in (raw as List?) ?? const [])
        CategoryUsageEntry.fromJson(Map<String, dynamic>.from(j as Map)),
    ];
  }
}

class EventRepository {
  EventRepository(this._api);

  final ApiClient _api;

  Future<List<BudgetEvent>> listForStream(String streamId) async {
    final data = await _api.get('/api/streams/$streamId/events');
    return _asList(data).map(BudgetEvent.fromJson).toList();
  }

  /// With [newCategory] the event goes into a new category of that name
  /// (a plan's own; 409 when the name is taken), else into its
  /// `categoryId` (or its name's category).
  Future<BudgetEvent> create(
    String streamId,
    BudgetEvent draft, {
    ({String name, String? color})? newCategory,
  }) async {
    final data = await _api.post(
      '/api/streams/$streamId/events',
      body: {
        ...draft.toCreateJson(),
        if (newCategory != null)
          'newCategory': {
            'name': newCategory.name,
            'color': ?newCategory.color,
          },
      },
    );
    return BudgetEvent.fromJson(data as Map<String, dynamic>);
  }

  /// Sends the row version unless [force] (then last write wins).
  Future<BudgetEvent> update(BudgetEvent event, {bool force = false}) async {
    final data = await _api.patch(
      '/api/events/${event.id}',
      body: event.isSync
          ? {
              ...event.toSyncJson()..remove('kind'),
              if (!force && event.version != null) 'version': event.version,
            }
          : {
              ...event.toCreateJson(),
              // A patch keeps omitted fields: send the schedule's unset ones as
              // null so switching end mode (count ↔ date ↔ never) or to once
              // clears the other field instead of failing validation.
              'interval': event.interval,
              'unit': event.unit?.toJson(),
              'endDate': event.endDate == null
                  ? null
                  : formatDate(event.endDate!),
              'occurrenceCount': event.occurrenceCount,
              if (!force && event.version != null) 'version': event.version,
            },
    );
    return BudgetEvent.fromJson(data as Map<String, dynamic>);
  }

  /// Includes / excludes a series in the balance: patches only `enabled`
  /// (no version), so it never clobbers or conflicts with other edits.
  Future<BudgetEvent> setEnabled(String id, bool enabled) async {
    final data = await _api.patch(
      '/api/events/$id',
      body: {'enabled': enabled},
    );
    return BudgetEvent.fromJson(data as Map<String, dynamic>);
  }

  Future<void> delete(String id) => _api.delete('/api/events/$id');

  /// Moves the transaction onto [streamId], keeping its calendar date,
  /// amount, category and label. The whole series moves together.
  Future<BudgetEvent> move(String id, String streamId, {int? version}) async {
    final data = await _api.post(
      '/api/events/$id/move',
      body: {'streamId': streamId, 'version': ?version},
    );
    return BudgetEvent.fromJson(data as Map<String, dynamic>);
  }

  /// Bulk import of a pasted `EventImport[]` (raw text; fences are
  /// stripped server-side). Its day offsets count from [root], the day
  /// selected on the timeline; the server validates and resolves them.
  /// With [dryRun] only validates and previews.
  /// Throws [ApiException] (status 400, `details` per-item issues) if invalid.
  Future<Map<String, dynamic>> import(
    String streamId,
    String raw, {
    required DateTime root,
    bool dryRun = false,
  }) async {
    final q = [if (dryRun) 'dryRun=true', 'root=${importRootParam(root)}'];
    final data = await _api.post(
      '/api/streams/$streamId/events/import?${q.join('&')}',
      body: raw,
    );
    return data as Map<String, dynamic>;
  }

  /// Undo of an import: deletes exactly [ids] (its `createdIds`) in one DB
  /// event. Returns `{deleted, deletedIds, missing}`; ids already
  /// gone are listed in `missing`, not an error.
  Future<Map<String, dynamic>> undoImport(
    String streamId,
    List<String> ids,
  ) async {
    final data = await _api.post(
      '/api/streams/$streamId/events/import/undo',
      body: {'ids': ids},
    );
    return data as Map<String, dynamic>;
  }

  /// Once-off: [date]'s occurrence takes [amount] / [direction] instead of
  /// the series value. Sends [version] (stale: 409) unless null.
  Future<BudgetEvent> setOverride(
    String eventId,
    DateTime date, {
    required EventDirection direction,
    required Decimal amount,
    String? amountExpr,
    int? version,
  }) async {
    final data = await _api.put(
      '/api/events/$eventId/overrides/${formatDate(date)}',
      body: {
        'direction': direction.toJson(),
        'amount': moneyToJson(amount),
        // Spec 010/011: the once-off amount's formula, when it is one.
        if (ServerFeatures.variables && amountExpr != null)
          'amountExpr': amountExpr,
        'version': ?version,
      },
    );
    return BudgetEvent.fromJson(data as Map<String, dynamic>);
  }

  /// Clears the override on [date] (null: every override of the series),
  /// restoring the natural series value.
  Future<void> clearOverrides(String eventId, {DateTime? date}) => _api.delete(
    '/api/events/$eventId/overrides'
    '${date == null ? '' : '/${formatDate(date)}'}',
  );

  /// "From now on": ends the series the day before [date] and starts a new
  /// one there with [edited]'s name, amount, direction, frequency and
  /// enabled flag, keeping the original end condition. Atomic server-side.
  /// Returns the shortened original and the new series (null when [date]
  /// is the first occurrence: then the whole series was updated).
  Future<({BudgetEvent original, BudgetEvent? created})> split(
    BudgetEvent edited,
    DateTime date, {
    bool force = false,
  }) async {
    final data = await _api.post(
      '/api/events/${edited.id}/split',
      body: {
        'date': formatDate(date),
        'name': edited.name,
        'direction': edited.direction.toJson(),
        'amount': moneyToJson(edited.amount),
        // Spec 011: the new series keeps the amount's formula.
        if (ServerFeatures.variables && edited.amountExpr != null)
          'amountExpr': edited.amountExpr,
        'interval': ?edited.interval,
        'unit': ?edited.unit?.toJson(),
        // The new series' rule with its days (wins over interval / unit).
        if (edited.recurrenceMode == RecurrenceMode.every)
          'frequency': edited.frequency.toJson(),
        'enabled': edited.enabled,
        // The new series' category (its colour comes with it).
        'categoryId': ?edited.categoryId,
        if (!force && edited.version != null) 'version': edited.version,
      },
    ) as Map<String, dynamic>;
    final created = data['created'];
    return (
      original: BudgetEvent.fromJson(data['original'] as Map<String, dynamic>),
      created: created is Map<String, dynamic>
          ? BudgetEvent.fromJson(created)
          : null,
    );
  }

  /// The day pick's ✂: ends every event of [streamId] ([ids] only) on
  /// [day] in one server transaction (series end on [day], events starting
  /// after it are deleted, both sides of transfers). Returns the batch id
  /// for [undoEndAllOn] (null: nothing changed) and what was done; transfers
  /// into a stream I can't edit are left alone (`blocked`).
  Future<
    ({
      String? batchId,
      List<String> ended,
      List<String> deleted,
      List<String> blocked,
    })
  >
  endAllOn(String streamId, DateTime day, {List<String>? ids}) async {
    final data = await _api.post(
      '/api/streams/$streamId/events/trim',
      body: {'date': formatDate(day), 'ids': ?ids},
    ) as Map<String, dynamic>;
    List<String> list(String k) => [
      for (final x in (data[k] as List?) ?? const []) x as String,
    ];
    return (
      batchId: data['batchId'] as String?,
      ended: list('ended'),
      deleted: list('deleted'),
      blocked: list('blocked'),
    );
  }

  /// Undoes [endAllOn]'s batch: everything comes back as it was.
  Future<void> undoEndAllOn(String streamId, String batchId) => _api.post(
    '/api/streams/$streamId/events/trim/undo',
    body: {'batchId': batchId},
  );

  Future<void> skipOccurrence(
    String eventId,
    DateTime date, {
    bool skipped = true,
  }) async {
    await _api.put(
      '/api/events/$eventId/skips/${formatDate(date)}',
      body: {'skipped': skipped},
    );
  }
}

List<Map<String, dynamic>> _asList(dynamic data) {
  if (data == null) return const [];
  if (data is List) {
    return data.cast<Map<String, dynamic>>();
  }
  if (data is Map<String, dynamic>) {
    final nested =
        data['items'] ??
        data['data'] ??
        data['streams'] ??
        data['events'] ??
        data['points'] ??
        data['balances'];
    if (nested is List) {
      return nested.cast<Map<String, dynamic>>();
    }
  }
  throw ApiException('Unexpected list response shape');
}

/// [day]'s calendar date as `YYYY-MM-DD`, read from its fields (never via
/// UTC conversion), so a local midnight on a DST change day keeps its date.
String importRootParam(DateTime day) =>
    '${day.year.toString().padLeft(4, '0')}-'
    '${day.month.toString().padLeft(2, '0')}-'
    '${day.day.toString().padLeft(2, '0')}';

/// Deleting a stream: the far side of each of its transfers (in another stream)
/// is kept there as a plain debit / credit, or deleted.
enum StreamDeleteTransfers { keep, delete }
