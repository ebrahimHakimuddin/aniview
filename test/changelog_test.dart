import 'package:aniview/changelog.dart';
import 'package:aniview/platform.dart';
import 'package:aniview/settings.dart';
import 'package:aniview/tv.dart';
import 'package:aniview/ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('the in-app changelog shows the current release overview', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await Settings.load();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildTheme(),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showChangelog(context),
              child: const Text('What’s new'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('What’s new'));
    await tester.pumpAndSettle();
    expect(find.text('What’s new in $changelogVersion'), findsOneWidget);
    for (final group in changelogGroups) {
      expect(find.text(group.heading), findsOneWidget);
      for (final entry in group.entries) {
        expect(find.text(entry.title), findsOneWidget);
        expect(find.text(entry.body), findsOneWidget);
      }
    }
    // Groups read top to bottom in their order.
    final tops = [
      for (final group in changelogGroups)
        tester.getTopLeft(find.text(group.heading)).dy,
    ];
    expect(tops, [...tops]..sort());
  });

  test('every group has entries, and none repeats a title', () {
    final titles = [
      for (final group in changelogGroups)
        for (final entry in group.entries) entry.title,
    ];
    expect(changelogGroups.every((g) => g.entries.isNotEmpty), isTrue);
    expect(titles.toSet(), hasLength(titles.length));
  });

  group('what\'s new on the first launch of a version', () {
    const app = MethodChannel('aniview/app');
    late List<MethodCall> calls;

    /// The app launching, with Android's side of 'aniview/app' recording what it's asked.
    Future<void> launch(WidgetTester tester) async {
      calls = [];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(app, (call) async {
            calls.add(call);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(app, null),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildTheme(),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => maybeShowWhatsNew(context),
                child: const Text('Launch'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Launch'));
      await tester.pumpAndSettle();
    }

    /// The screen at [size] dp, as a phone or tablet (a sheet), a desktop window or a TV (panels).
    void screen(
      WidgetTester tester,
      Size size, {
      bool desktop = false,
      bool tv = false,
    }) {
      tester.view.physicalSize = size * 3;
      tester.view.devicePixelRatio = 3;
      final (wasDesktop, wasTv) = (isDesktop, isTv);
      isDesktop = desktop;
      isTv = tv;
      addTearDown(() {
        tester.view.reset();
        isDesktop = wasDesktop;
        isTv = wasTv;
      });
    }

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Settings.load();
    });

    test('shows once per version', () {
      bool show(String? seen) =>
          shouldShowWhatsNew(seen: seen, current: '2.3.0');
      expect(
        show(null),
        isTrue,
      ); // an update from a build that kept no record, or a fresh install
      expect(
        show('2.2.1'),
        isTrue,
      ); // a new version since the last one dismissed
      expect(show('2.3.0'), isFalse); // already dismissed
    });

    testWidgets('appears with the overview and both links pinned', (
      tester,
    ) async {
      await launch(tester);

      expect(find.text('What’s new in $changelogVersion'), findsOneWidget);
      for (final group in changelogGroups) {
        expect(find.text(group.heading), findsOneWidget);
        for (final entry in group.entries) {
          expect(find.text(entry.title), findsOneWidget);
        }
      }
      expect(find.byTooltip('Buy me a coffee'), findsOneWidget);
      expect(find.byTooltip('Join Discord'), findsOneWidget);
      expect(find.text('Got it'), findsOneWidget);
      // Until it's dismissed it hasn't been seen.
      expect(Settings.changelogSeen, isNull);
    });

    final list = find.byType(SingleChildScrollView);
    final gotIt = find.text('Got it');

    /// The title, the overview and the buttons each sit inside the visible panel, the overview between the others,
    /// and scrolling the overview to its end leaves the title and buttons where they were.
    Future<void> expectStickyLayout(WidgetTester tester, Size size) async {
      expect(tester.takeException(), isNull); // nothing overflows
      final panel = tester.getRect(find.byType(Panel).last);
      final title = tester.getRect(
        find.text('What’s new in $changelogVersion'),
      );
      final overview = tester.getRect(list);
      final button = tester.getRect(gotIt);
      for (final r in [title, overview, button]) {
        expect(
          panel.contains(r.topLeft) &&
              panel.contains(r.bottomRight - const Offset(.01, .01)),
          isTrue,
        );
      }
      expect(panel.bottom, lessThanOrEqualTo(size.height));
      expect(title.bottom, lessThanOrEqualTo(overview.top));
      expect(overview.bottom, lessThanOrEqualTo(button.top));
      expect(overview.height, greaterThan(0));

      await tester.drag(list, const Offset(0, -10000));
      await tester.pumpAndSettle();
      expect(tester.getRect(gotIt), button);
      expect(
        tester.getRect(find.text('What’s new in $changelogVersion')),
        title,
      );
      expect(find.text(changelogGroups.last.entries.last.body), findsOneWidget);
    }

    for (final (name, size) in [
      ('a small phone', const Size(320, 480)),
      ('a phone', const Size(412, 915)),
      ('a phone held sideways', const Size(800, 360)),
      ('an unfolded foldable', const Size(673, 841)),
      ('a tablet', const Size(1280, 800)),
    ]) {
      testWidgets(
        'on $name, the sheet takes half the screen at most, with its title and buttons pinned',
        (tester) async {
          screen(tester, size);
          await launch(tester);

          expect(
            tester.getRect(find.byType(Panel).last).height,
            lessThanOrEqualTo(size.height / 2 + .01),
          );
          // Both links stay reachable, by label where there's room and by tooltip where there isn't.
          for (final label in ['Buy me a coffee', 'Join Discord']) {
            expect(
              find.text(label).evaluate().isNotEmpty ||
                  find.byTooltip(label).evaluate().isNotEmpty,
              isTrue,
              reason: label,
            );
          }
          await expectStickyLayout(tester, size);
        },
      );
    }

    testWidgets('the links work as icons on a phone', (tester) async {
      screen(tester, const Size(360, 640));
      await launch(tester);

      await tester.tap(find.byTooltip('Buy me a coffee'));
      await tester.tap(find.byTooltip('Join Discord'));
      await tester.pump();
      expect(
        [for (final c in calls.where((c) => c.method == 'open')) c.arguments],
        [coffeeUrl, discordUrl],
      );
    });

    for (final (name, size) in [
      ('a short desktop window', const Size(900, 420)),
      ('a tall desktop window', const Size(1440, 1200)),
    ]) {
      testWidgets('in $name, the panel fits with labelled buttons', (
        tester,
      ) async {
        screen(tester, size, desktop: true);
        await launch(tester);

        expect(
          tester.getRect(find.byType(Panel).last).height,
          lessThanOrEqualTo(size.height),
        );
        expect(find.text('Buy me a coffee'), findsOneWidget);
        expect(find.text('Join Discord'), findsOneWidget);
        expect(find.text('The latest changes to AniView'), findsOneWidget);
        await expectStickyLayout(tester, size);
      });
    }

    testWidgets('on TV, Up and Down on Got it scroll the overview', (
      tester,
    ) async {
      const size = Size(960, 540); // a 1080p TV
      screen(tester, size, tv: true);
      await launch(tester);

      expect(find.text('Buy me a coffee'), findsNothing); // no browser
      expect(find.text('Join Discord'), findsNothing);
      expect(
        Focus.of(tester.element(gotIt)).hasPrimaryFocus,
        isTrue,
        reason: 'Got it has focus',
      );
      final scroll = tester.widget<SingleChildScrollView>(list).controller!;

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(scroll.offset, greaterThan(0));
      for (var i = 0; i < 40; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
      }
      await tester.pumpAndSettle();
      expect(scroll.offset, scroll.position.maxScrollExtent);
      for (var i = 0; i < 40; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
      }
      await tester.pumpAndSettle();
      expect(scroll.offset, 0);

      await expectStickyLayout(tester, size);
      // OK still dismisses it.
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(gotIt, findsNothing);
    });

    testWidgets('the links open the coffee page and the Discord invite', (
      tester,
    ) async {
      screen(tester, const Size(1280, 800), desktop: true);
      await launch(tester);

      await tester.tap(find.text('Buy me a coffee'));
      await tester.tap(find.text('Join Discord'));
      await tester.pump();
      expect(
        [for (final c in calls.where((c) => c.method == 'open')) c.arguments],
        [coffeeUrl, discordUrl],
      );
      expect(
        find.text('Got it'),
        findsOneWidget,
      ); // opening a link leaves it up
    });

    testWidgets('is gone for good once dismissed', (tester) async {
      await launch(tester);
      await tester.tap(find.text('Got it'));
      await tester.pumpAndSettle();

      expect(find.text('Got it'), findsNothing);
      expect(Settings.changelogSeen, changelogVersion);

      await tester.tap(find.text('Launch'));
      await tester.pumpAndSettle();
      expect(find.text('Got it'), findsNothing); // not again
    });

    testWidgets('dismissing it by tapping outside counts too', (tester) async {
      await launch(tester);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();

      expect(find.text('Got it'), findsNothing);
      expect(Settings.changelogSeen, changelogVersion);
    });

    testWidgets('comes back for the next version', (tester) async {
      Settings.changelogSeen = '2.0.0';
      await launch(tester);

      expect(find.text('Got it'), findsOneWidget);
    });
  });
}
