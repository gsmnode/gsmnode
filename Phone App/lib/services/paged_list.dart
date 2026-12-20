import 'package:flutter/foundation.dart';

import '../widgets/ui.dart' show describeError;
import 'api_client.dart';

/// State for a list the server hands out a page at a time — the phone's
/// `paging.js`.
///
/// A load that has been overtaken by a newer one is dropped, so a slow answer
/// for an old filter never replaces the one the user has since asked for.
class PagedList<T> extends ChangeNotifier {
  PagedList({required this.fetch, required this.toRow, this.onRows});

  static const perPage = 50;

  /// Gets "page=N&per_page=M" to append to its own filters, and resolves to the
  /// server's `{items, total}`.
  final Future<dynamic> Function(String query) fetch;
  final T Function(Map<String, dynamic> item) toRow;

  /// Called with each batch of rows once it is in [rows], for work that may
  /// finish later. The batch is of no more use once `stale` says so.
  final void Function(List<T> rows, bool Function() stale)? onRows;

  List<T> rows = const [];
  bool loading = true;
  String? error;

  bool loadingMore = false;
  String? moreError;

  final _ids = <Object?>{};
  int _page = 0;
  int total = 0;
  int _run = 0;
  bool _disposed = false;

  bool get hasMore => _page * perPage < total;

  /// Fetches the list from the top.
  Future<void> load() async {
    final run = ++_run;
    loading = true;
    loadingMore = false;
    error = moreError = null;
    notifyListeners();
    await _get(1, run);
  }

  /// For a changed filter: the rows on screen no longer belong to it, so they go
  /// even if the load then fails.
  Future<void> restart() {
    rows = const [];
    _page = total = 0;
    return load();
  }

  Future<void> loadMore() async {
    if (loading || loadingMore) return;
    loadingMore = true;
    moreError = null;
    notifyListeners();
    await _get(_page + 1, _run);
  }

  Future<void> _get(int page, int run) async {
    bool stale() => _disposed || run != _run;
    List<T>? added;
    try {
      final res = await fetch('page=$page&per_page=$perPage');
      if (stale()) return;
      if (page == 1) _ids.clear();
      // Anything that arrived since the first page pushed rows down into this one.
      added = [
        for (final item in itemsOf(res))
          if (_ids.add(item['id'])) toRow(item),
      ];
      rows = page == 1 ? added : [...rows, ...added];
      total = totalOf(res) ?? rows.length;
      _page = page;
    } catch (e) {
      if (stale()) return;
      if (page == 1) {
        error = describeError(e);
      } else {
        moreError = describeError(e);
      }
    }
    loading = loadingMore = false;
    notifyListeners();
    if (added != null) onRows?.call(added, stale);
  }

  /// How many items there are in all, in a list response.
  static int? totalOf(dynamic res) =>
      res is Map ? (res['total'] as num?)?.toInt() : null;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
