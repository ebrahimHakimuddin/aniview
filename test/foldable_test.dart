import 'package:aniview/changelog.dart';
import 'package:aniview/home.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// An iPhone Duo: closed, its clock sits down the right edge by the top; open, it's a small tablet.
void _closed(WidgetTester tester) {
  tester.view.physicalSize = const Size(1375, 2000);
  tester.view.devicePixelRatio = 3;
  tester.view.padding = const FakeViewPadding(right: 247, bottom: 100);
  tester.view.viewPadding = const FakeViewPadding(right: 247, bottom: 100);
}

void _open(WidgetTester tester) {
  tester.view.physicalSize = const Size(2000, 1407);
  tester.view.devicePixelRatio = 2;
  tester.view.padding = const FakeViewPadding(right: 160, bottom: 40);
  tester.view.viewPadding = const FakeViewPadding(right: 160, bottom: 40);
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({
      'changelog_seen': changelogVersion,
    });
    await Settings.load();
  });

  testWidgets('opening the fold moves the navigation and keeps the page', (
    tester,
  ) async {
    _closed(tester);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(theme: buildTheme(), home: const HomeScreen()),
    );
    await tester.pump();

    // The pill is as far from one side as from the other, whatever is up by the top.
    final pill = tester.getRect(
      find.descendant(
        of: find.byType(FloatingNav),
        matching: find.byType(Panel),
      ),
    );
    expect(pill.left, 16);
    expect(pill.right, closeTo(1375 / 3 - 16, .1));
    // The pages know how much of them it covers, for what floats above it (Continue) and what they end with.
    final page = find.descendant(
      of: find.byKey(const ValueKey('pages')),
      matching: find.byType(Scaffold),
    );
    expect(
      MediaQuery.paddingOf(tester.element(page.first)).bottom,
      closeTo(2000 / 3 - pill.top, .1),
    );

    await tester.tap(find.byTooltip('Search'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(find.byType(TextField).first, 'frieren');
    final before = tester.state(find.byType(EditableText).first);

    _open(tester);
    await tester.pump();
    expect(find.byType(FloatingNav), findsNothing);
    expect(tester.state(find.byType(EditableText).first), same(before));
    expect(find.text('frieren'), findsWidgets);

    // The chosen page's icon, readable on its tint.
    final rail = find.byType(NavigationRail);
    final chosen = find.descendant(
      of: rail,
      matching: find.byIcon(Icons.search_rounded),
    );
    expect(IconTheme.of(tester.element(chosen.first)).color, scheme.primary);

    _closed(tester);
    await tester.pump();
    expect(find.byType(NavigationRail), findsNothing);
    expect(tester.state(find.byType(EditableText).first), same(before));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a floating button lines up with the pill', (tester) async {
    _closed(tester);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          floatingActionButtonLocation: EndFloat(),
          floatingActionButton: SizedBox(
            key: Key('fab'),
            width: 120,
            height: 48,
          ),
        ),
      ),
    );
    expect(
      tester.getRect(find.byKey(const Key('fab'))).right,
      closeTo(1375 / 3 - 16, .1),
    );
  });
}
