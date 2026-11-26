import 'package:aniview/anilist.dart';
import 'package:aniview/search.dart';
import 'package:aniview/changelog.dart';
import 'package:aniview/home.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/tracker.dart';
import 'package:aniview/tv.dart';
import 'package:aniview/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Catalog implements Catalog {
  int pages = 0;
  @override
  bool get usable => true;
  @override
  Future<List> trending() async =>
      (await search('', const SearchFilters(), 1)).$1.take(20).toList();
  @override
  Future<List> season() async =>
      (await search('', const SearchFilters(), 2)).$1.take(20).toList();
  @override
  Future<List<(String, Map)>> relations(Map media) async => [];
  @override
  Future<(List, bool)> search(
    String text,
    SearchFilters filters,
    int page,
  ) async {
    pages = page;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return (
      [
        for (var i = 0; i < 40; i++)
          {
            'id': page * 100 + i,
            'title': {'english': 'Show $page-$i'},
            'genres': ['Action'],
            'averageScore': 80,
            'description': 'x',
          },
      ],
      page < 5,
    );
  }
}

void main() {
  testWidgets('the remote scrolls down through See all', (tester) async {
    isTv = true;
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    SharedPreferences.setMockInitialValues({
      'changelog_seen': changelogVersion,
    });
    await Settings.load();
    final catalog = _Catalog();
    Tracker.primary = catalog;
    addTearDown(() {
      isTv = false;
      Tracker.primary = const AniListCatalog();
    });
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        builder: (_, child) => TvInput(child: child!),
        home: const HomeScreen(),
      ),
    );
    await tester.pumpAndSettle();
    for (var i = 0; i < 20; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.byType(SearchScreen), findsOneWidget);
    final seen = <String>{};
    for (var i = 0; i < 20; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      final focused = FocusManager.instance.primaryFocus!.context!;
      expect(focused.findAncestorWidgetOfExactType<SearchScreen>(), isNotNull);
      seen.add(
        titleOf(focused.findAncestorWidgetOfExactType<PosterCard>()!.media),
      );
    }
    expect(seen.length, 20);
    expect(catalog.pages, greaterThan(2)); // and the next pages load on the way
  });
}
