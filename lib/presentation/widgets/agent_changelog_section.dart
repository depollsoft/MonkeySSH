import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/agent_changelog.dart';
import '../../domain/models/agent_runtime_info.dart';
import 'acp_markdown.dart';

/// Loads the release notes that matter for one runtime.
typedef AgentChangelogLoader = Future<AgentChangelog> Function(
  AgentRuntimeInfo runtime,
);

/// Expandable release notes inside an agent's row.
///
/// With an update it lists the changes since the installed version, otherwise
/// the latest ones. Nothing loads until it is [open].
class AgentChangelogSection extends StatefulWidget {
  /// Creates the section for [runtime].
  const AgentChangelogSection({
    required this.runtime,
    required this.load,
    required this.open,
    required this.onToggle,
    super.key,
  });

  /// The runtime whose changes are shown.
  final AgentRuntimeInfo runtime;

  /// Reads the changes each time the section opens.
  final AgentChangelogLoader load;

  /// Whether the release notes are unfolded.
  final bool open;

  /// Folds or unfolds the release notes.
  final VoidCallback onToggle;

  /// Whether [runtime] has release notes to offer. Until a first check ends,
  /// it is not known which ones matter.
  static bool isAvailable(AgentRuntimeInfo runtime) =>
      runtime.definition.changelog != null &&
      (runtime.status != AgentRuntimeStatus.checking ||
          runtime.installedVersion != null);

  @override
  State<AgentChangelogSection> createState() => _AgentChangelogSectionState();
}

class _AgentChangelogSectionState extends State<AgentChangelogSection> {
  // Releases first shown, and added by each tap on "older releases".
  static const _releaseStep = 5;

  AgentChangelog? _changelog;
  bool _failed = false;
  int _generation = 0;
  int _visibleReleases = _releaseStep;
  final Set<String> _fullReleases = {};

  @override
  void initState() {
    super.initState();
    if (widget.open) unawaited(_load());
  }

  @override
  void didUpdateWidget(AgentChangelogSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    final before = oldWidget.runtime;
    final runtime = widget.runtime;
    final changed =
        before.definition.id != runtime.definition.id ||
        before.installedVersion != runtime.installedVersion ||
        before.latestVersion != runtime.latestVersion ||
        before.hasUpdate != runtime.hasUpdate;
    if (changed) {
      _generation++;
      _changelog = null;
      _failed = false;
      _visibleReleases = _releaseStep;
      _fullReleases.clear();
    }
    // Notes can be published while the section is closed. The loader answers
    // from its cache when it was asked recently.
    if (widget.open && (changed || !oldWidget.open)) {
      _failed = false;
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final generation = ++_generation;
    AgentChangelog? changelog;
    try {
      changelog = await widget.load(widget.runtime);
    } on Exception {
      // Shown below, with a way to retry.
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      // Notes that are already on screen outlive a failed second read.
      _changelog = changelog ?? _changelog;
      _failed = _changelog == null;
    });
  }

  void _retry() {
    setState(() => _failed = false);
    unawaited(_load());
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final runtime = widget.runtime;
    final installed = runtime.installedVersion;
    final title = runtime.hasUpdate && installed != null
        ? 'Changes since v$installed'
        : 'Latest changes';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          container: true,
          button: true,
          expanded: widget.open,
          label: '${runtime.definition.label}: $title',
          onTap: widget.onToggle,
          excludeSemantics: true,
          child: InkWell(
            key: ValueKey('agent-changelog-${runtime.definition.id}'),
            onTap: widget.onToggle,
            borderRadius: BorderRadius.circular(8),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Row(
                children: [
                  Icon(
                    Icons.article_outlined,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      title,
                      style: FluttyTheme.monoStyle.copyWith(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: scheme.onSurface,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    widget.open
                        ? Icons.expand_less_rounded
                        : Icons.expand_more_rounded,
                    size: 18,
                    color: scheme.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (widget.open) _notes(theme),
      ],
    );
  }

  Widget _notes(ThemeData theme) {
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final page = widget.runtime.definition.changelog?.page;
    final changelog = _changelog;
    final browser = TextButton.icon(
      onPressed: () => unawaited(launchAcpLink(page)),
      style: _buttonStyle(scheme),
      icon: const Icon(Icons.open_in_new_rounded, size: 16),
      label: const Text('Full changelog'),
    );
    if (changelog == null) {
      return Semantics(
        liveRegion: true,
        child: Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: _failed
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Could not load the changelog.', style: muted),
                    Wrap(
                      spacing: 24,
                      children: [
                        TextButton(
                          onPressed: _retry,
                          style: _buttonStyle(scheme),
                          child: const Text('Retry'),
                        ),
                        browser,
                      ],
                    ),
                  ],
                )
              : Text('Loading changelog…', style: muted),
        ),
      );
    }

    final releases = changelog.releases;
    final since = changelog.since;
    final count = '${releases.length}${changelog.reachesInstalled ? '' : '+'}';
    final summary = [
      if (since != null && (releases.length > 1 || !changelog.reachesInstalled))
        '$count releases',
      if (changelog.unpublishedVersion case final version?)
        'v$version has no release notes yet',
    ].join(' · ');
    final hidden = releases.length - _visibleReleases;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (summary.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(summary, style: muted),
          ),
        for (final release in releases.take(_visibleReleases))
          _ReleaseNotes(
            key: ValueKey(release.version),
            release: release,
            full: _fullReleases.contains(release.version),
            onToggleFull: () => setState(() {
              if (!_fullReleases.remove(release.version)) {
                _fullReleases.add(release.version);
              }
            }),
          ),
        Wrap(
          spacing: 24,
          children: [
            if (hidden > 0)
              TextButton(
                style: _buttonStyle(scheme),
                onPressed: () =>
                    setState(() => _visibleReleases += _releaseStep),
                child: Text(
                  'Show ${hidden < _releaseStep ? hidden : _releaseStep} older '
                  '${hidden == 1 ? 'release' : 'releases'}',
                ),
              ),
            browser,
          ],
        ),
      ],
    );
  }
}

/// Matches the row's own "Show more details" button.
ButtonStyle _buttonStyle(ColorScheme scheme) => TextButton.styleFrom(
  padding: EdgeInsets.zero,
  minimumSize: const Size(48, 48),
  foregroundColor: scheme.onSurfaceVariant,
);

/// One release: its version and date over its first changes.
class _ReleaseNotes extends StatelessWidget {
  const _ReleaseNotes({
    required this.release,
    required this.full,
    required this.onToggleFull,
    super.key,
  });

  // Some releases list well over a hundred changes.
  static const _shortChanges = 5;

  final AgentChangelogRelease release;
  final bool full;
  final VoidCallback onToggleFull;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final muted = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final more = release.changeCount - _shortChanges;
    // Never a button for a single line it could have shown instead.
    final foldable = more > 1;
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            header: true,
            child: Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  'v${release.version}',
                  style: FluttyTheme.monoStyle.copyWith(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: scheme.onSurface,
                  ),
                ),
                if (release.date case final date?)
                  Text(
                    MaterialLocalizations.of(context).formatShortDate(date),
                    style: muted,
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          if (release.blocks.isEmpty)
            Text('No details published.', style: muted)
          else
            AcpMarkdown(
              data: release.toMarkdown(
                maxChanges: foldable && !full ? _shortChanges : null,
              ),
              proseStyle: theme.textTheme.bodyMedium?.copyWith(
                fontSize: 13,
                height: 1.4,
                color: scheme.onSurface,
              ),
            ),
          if (foldable)
            TextButton(
              style: _buttonStyle(scheme),
              onPressed: onToggleFull,
              child: Text(
                full ? 'Show fewer changes' : 'Show $more more changes',
              ),
            ),
        ],
      ),
    );
  }
}
