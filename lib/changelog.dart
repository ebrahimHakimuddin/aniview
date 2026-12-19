import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'platform.dart';
import 'settings.dart';
import 'states.dart';
import 'tv.dart';
import 'ui.dart';

const changelogVersion = '2.8.0-beta.1';

/// One change worth telling the person about: a short [title] and a sentence of [body].
typedef ChangelogEntry = ({IconData icon, String title, String body});

/// Changes of one kind under a [heading], so the overview scans by what it touches.
typedef ChangelogGroup = ({String heading, List<ChangelogEntry> entries});

// CI's draft-release job reads the headings, titles and bodies from this file: keep each a single-quoted string.
const changelogGroups = <ChangelogGroup>[
  (
    heading: 'Streaming',
    entries: [
      (
        icon: Icons.share_rounded,
        title: 'Peer-to-peer torrents everywhere',
        body: 'A built-in BitTorrent engine streams torrents peer to peer on every platform, starting from Nyaa’s .torrent file where there is one. It runs on its own, so the video never waits on it, and closing the player stops the stream and frees its files.',
      ),
      (
        icon: Icons.hub_rounded,
        title: 'More debrid services',
        body: 'Torrents also play through Premiumize, AllDebrid and Debrid-Link, and ride out a busy service.',
      ),
      (
        icon: Icons.high_quality_rounded,
        title: 'Stream quality, everywhere',
        body: 'The stream quality setting now picks the torrent release, the resolution on servers that offer several, and the video track in the player: the sharpest within your setting first.',
      ),
      (
        icon: Icons.speed_rounded,
        title: 'Faster starts',
        body: 'Episodes start sooner: playlists and the first segment load ahead, and the next episode’s streams are found before it’s due. Nyaa and debrid services are asked at once, so torrents are found faster too.',
      ),
      (
        icon: Icons.wifi_rounded,
        title: 'Rides out Wi-Fi changes',
        body: 'Playback picks up again after a Wi-Fi roam or a stall, on every kind of stream.',
      ),
    ],
  ),
  (
    heading: 'Downloads',
    entries: [
      (
        icon: Icons.folder_open_rounded,
        title: 'Your downloads play first',
        body: 'A downloaded episode plays from its download even when you’re online. Videos you already have work too: put them in the download folder on desktop, or choose one from an episode’s menu.',
      ),
      (
        icon: Icons.cloud_rounded,
        title: 'Always stream when online',
        body: 'Rather stream? Turn on Always stream when online in Settings, and downloads wait for when you’re offline.',
      ),
      (
        icon: Icons.download_rounded,
        title: 'MP4 downloads on iOS',
        body: 'Episodes are saved as MP4 on iOS, and anywhere without ffmpeg, joined by a built-in remuxer.',
      ),
    ],
  ),
  (
    heading: 'Watching',
    entries: [
      (
        icon: Icons.picture_in_picture_alt_rounded,
        title: 'Picture in picture',
        body: 'Keep watching in a small window, on Android and desktop. Turn it on in Settings → Playback.',
      ),
      (
        icon: Icons.subtitles_rounded,
        title: 'Subtitles that load',
        body: 'A subtitle file picked in the player loads even when the stream never listed it, one broken track no longer stops the rest, and bad text encoding no longer breaks them.',
      ),
    ],
  ),
  (
    heading: 'Around the app',
    entries: [
      (
        icon: Icons.bolt_rounded,
        title: 'Behind this season',
        body: 'A new Home row for airing shows you haven’t caught up on: switch it on in Settings’ home sections.',
      ),
      (
        icon: Icons.forum_rounded,
        title: 'Discussions and AniList',
        body: 'Start an episode’s discussion when nobody has yet, and open any show’s AniList page from its own.',
      ),
      (
        icon: Icons.unfold_more_rounded,
        title: 'Foldables',
        body: 'Open or close the fold and the page stays where it was, laid out for the new screen. On an iPhone Duo the menu sits under the clock.',
      ),
    ],
  ),
  (
    heading: 'Fixes',
    entries: [
      (
        icon: Icons.arrow_back_rounded,
        title: 'Smoother going back',
        body: 'Going back on Android no longer stutters.',
      ),
      (
        icon: Icons.build_rounded,
        title: 'And more',
        body: 'Shows know their list status when reopened, See all scrolls on TV, and reloading the downloads waits for a save under way. On Windows, fullscreen covers the whole screen and the video no longer flashes black. The app is also faster throughout.',
      ),
    ],
  ),
];

const coffeeUrl = 'https://www.buymeacoffee.com/kidfury';
const discordUrl = 'https://discord.gg/TXkEgGK9cp';

/// The overview of this version in a bottom sheet (a panel on TV), from Settings → About.
/// On phones and tablets the sheet takes half the screen at most; the overview scrolls between its title and buttons.
Future<void> showChangelog(BuildContext context) =>
    showSheet<void>(context, (_) => const _WhatsNew(), height: .5);

/// Whether to show the overview now: once per version, so on the first launch after an update (or a fresh install),
/// and not again once it's been dismissed.
bool shouldShowWhatsNew({required String? seen, required String current}) =>
    seen != current;

/// On the first launch of a version, the overview of what changed, with the two ways to support or join AniView pinned
/// under it. It's shown once: dismissing it (by any means) notes the version, and it doesn't come back.
Future<void> maybeShowWhatsNew(BuildContext context) async {
  if (!shouldShowWhatsNew(
    seen: Settings.changelogSeen,
    current: changelogVersion,
  )) {
    return;
  }
  await showChangelog(context);
  Settings.changelogSeen = changelogVersion;
}

class _WhatsNew extends StatefulWidget {
  const _WhatsNew();

  @override
  State<_WhatsNew> createState() => _WhatsNewState();
}

class _WhatsNewState extends State<_WhatsNew> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _open(BuildContext context, String url) async {
    try {
      await AndroidApp.open(url);
    } catch (e) {
      if (context.mounted) showError(context, e);
    }
  }

  /// On TV only Got it takes focus, so Up and Down on it scroll the overview instead of going nowhere.
  KeyEventResult _scrollByKey(FocusNode _, KeyEvent event) {
    if (event is KeyUpEvent || !_scroll.hasClients) {
      return KeyEventResult.ignored;
    }
    final step = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => 1,
      LogicalKeyboardKey.arrowUp => -1,
      _ => 0,
    };
    if (step == 0) return KeyEventResult.ignored;
    final position = _scroll.position;
    _scroll.animateTo(
      (position.pixels + step * position.viewportDimension * .6).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      ),
      duration: motionMs(context, 200),
      curve: Curves.easeOutCubic,
    );
    return KeyEventResult.handled;
  }

  Widget _entry(BuildContext context, ChangelogEntry entry) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: .14),
              borderRadius: BorderRadius.circular(radiusMedium),
            ),
            child: Icon(entry.icon, color: scheme.primary, size: 22),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.title,
                  style: text.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  entry.body,
                  style: text.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _group(BuildContext context, ChangelogGroup group) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 12),
        child: Semantics(
          header: true,
          child: Text(
            group.heading,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(color: scheme.primary),
          ),
        ),
      ),
      for (final entry in group.entries) _entry(context, entry),
    ],
  );

  /// A TV has no browser to open the links in, so it only has Got it. A panel has room for them labelled above it;
  /// the half-height sheet keeps every button in one row, the two links as icons named by their tooltips.
  Widget _actions(BuildContext context, {required bool sheet}) {
    final gotIt = FilledButton(
      autofocus: isTv,
      onPressed: () => Navigator.pop(context),
      child: const Text('Got it'),
    );
    if (isTv) {
      return Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _scrollByKey,
        child: gotIt,
      );
    }
    if (sheet) {
      return Row(
        children: [
          IconButton.outlined(
            tooltip: 'Buy me a coffee',
            onPressed: () => _open(context, coffeeUrl),
            icon: const Icon(Icons.local_cafe_rounded),
          ),
          const SizedBox(width: 8),
          IconButton.outlined(
            tooltip: 'Join Discord',
            onPressed: () => _open(context, discordUrl),
            icon: const Icon(Icons.forum_rounded),
          ),
          const SizedBox(width: 8),
          Expanded(child: gotIt),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.center,
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: () => _open(context, coffeeUrl),
              icon: const Icon(Icons.local_cafe_rounded),
              label: const Text('Buy me a coffee'),
            ),
            OutlinedButton.icon(
              onPressed: () => _open(context, discordUrl),
              icon: const Icon(Icons.forum_rounded),
              label: const Text('Join Discord'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        gotIt,
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final sheet = !isTv && !isDesktop;
    final overview = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        sheetTitle(
          context,
          'What’s new in $changelogVersion',
          // Half a phone screen has no room to spare.
          subtitle: sheet ? null : 'The latest changes to AniView',
        ),
        // The overview scrolls; the title above and the buttons under it stay put.
        Flexible(
          child: Scrollbar(
            controller: _scroll,
            thumbVisibility: isTv,
            child: SingleChildScrollView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final group in changelogGroups) _group(context, group),
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
          child: _actions(context, sheet: sheet),
        ),
      ],
    );
    return SafeArea(
      // A panel on desktop and TV is held to a readable height; it still shrinks with a short window.
      child: sheet
          ? overview
          : ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 640),
              child: overview,
            ),
    );
  }
}
