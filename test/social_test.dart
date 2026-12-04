import 'package:aniview/anilist.dart';
import 'package:aniview/social.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads which episodes a discussion thread covers', () {
    expect(episodesIn('[Spoilers] Sousou No Frieren - Episode 27 Discussion'), (
      27,
      27,
    ));
    expect(
      episodesIn(
        '[Spoilers] Sousou No Frieren - Premiere/Episodes 1-4 Discussion',
      ),
      (1, 4),
    );
    expect(episodesIn('[Spoilers] One Punch Man - Episode 3 [Discussion]'), (
      3,
      3,
    ));
    expect(episodesIn('[Spoilers] One punch man episode 4'), (4, 4));
    expect(episodesIn('Frieren OST official out'), isNull);
  });

  test('finds the thread for an episode, ranges included', () {
    final threads = [
      {'id': 1, 'title': 'Premiere/Episodes 1-4 Discussion'},
      {'id': 5, 'title': 'Episode 5 Discussion'},
      {'id': 50, 'title': 'Episode 50 Discussion'},
    ];
    expect(threadForEpisode(threads, 3)?['id'], 1);
    expect(threadForEpisode(threads, 5)?['id'], 5);
    expect(threadForEpisode(threads, 6), isNull);
  });

  test('drops the spoiler tag from thread titles', () {
    expect(
      threadTitle({'title': ' [Spoilers] Show - Episode 2 Discussion '}),
      'Show - Episode 2 Discussion',
    );
  });

  testWidgets('an episode nobody discussed yet can be started from here', (
    tester,
  ) async {
    AniList.token = 'token';
    addTearDown(() {
      AniList.token = null;
      AniList.transport = null;
    });
    Map<String, dynamic>? saved;
    AniList.transport = (query, variables) async {
      if (query.contains('SaveThread')) {
        saved = variables;
        return {
          'SaveThread': {
            'id': 9,
            'title': variables['title'],
            'body': variables['text'],
          },
        };
      }
      return {
        'Page': {
          'threads': [],
          'threadComments': [],
          'pageInfo': {'hasNextPage': false},
        },
      };
    };
    late BuildContext page;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            page = context;
            return const Scaffold();
          },
        ),
      ),
    );
    Future<void> open(num episode) async {
      openEpisodeDiscussion(
        page,
        {
          'id': 77,
          'title': {'romaji': 'Show'},
          'nextAiringEpisode': {'episode': 6},
        },
        episode,
        progress: 5,
      );
      await tester.pumpAndSettle();
    }

    await open(6);
    expect(find.text("Episode 6 isn't out yet"), findsOneWidget);
    expect(find.text('Start it'), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    await open(5);
    expect(find.text('Open on AniList'), findsOneWidget);
    await tester.tap(find.text('Start it'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'What an episode');
    await tester.pump();
    await tester.tap(find.text('Post'));
    await tester.pumpAndSettle();
    expect(saved, {
      'title': '[Spoilers] Show - Episode 5 Discussion',
      'text': 'What an episode',
      'media': [77],
    });
    // The new thread, opening with what was written.
    expect(find.byType(ThreadScreen), findsOneWidget);
    expect(find.textContaining('What an episode'), findsOneWidget);
  });

  test(
    "AniList's real titles, and those AniView gives, name their episode",
    () {
      Map t(String s) => {'title': s};
      for (final (s, n) in [
        (
          '[Spoilers] The Apothecary Diaries Season 3 - Episode 11 Discussion ',
          11,
        ),
        (
          '[Spoilers] The Ramparts of Ice Season 2 – Episode 11 Discussion  ',
          11,
        ),
        (
          '[Spoilers] ACCA: 13-Territory Inspection Dept. - Episode 3 Discussion\n',
          3,
        ),
        (
          ' [Spoilers] Magic Knight Rayearth (2026) - Episode 10 Discussion  ',
          10,
        ),
      ]) {
        expect(threadForEpisode([t(s)], n), isNotNull, reason: s);
        expect(threadForEpisode([t(s)], n + 1), isNull, reason: s);
      }
      for (final title in [
        '86 EIGHTY-SIX',
        'Episode of Bardock',
        'Frieren',
        'Mob Psycho 100 III',
      ]) {
        final m = {
          'id': 1,
          'title': {'romaji': title},
        };
        expect(
          threadForEpisode([t(discussionTitle(m, 7))], 7),
          isNotNull,
          reason: title,
        );
        expect(
          threadForEpisode([t(discussionTitle(m, 7))], 8),
          isNull,
          reason: title,
        );
      }
    },
  );
}
