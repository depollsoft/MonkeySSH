import 'dart:async';
import 'dart:convert';
import 'dart:ui' show ImageFilter;

import 'package:drift/drift.dart'
    show
        BooleanExpressionOperators,
        ComparableExpr,
        Constant,
        Expression,
        GeneratedColumn,
        StringExpressionOperators,
        Value;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/app_metadata.dart';
import '../../data/database/database.dart';
import '../models/host_cli_launch_preferences.dart';
import '../models/terminal_theme.dart';
import '../models/terminal_themes.dart';
import 'settings_json_list.dart';

/// Keys for app settings.
abstract final class SettingKeys {
  /// Check GitHub automatically on this desktop installation.
  static const desktopAutoUpdate = 'desktop_auto_update';

  /// Local timestamp of a successful no-update check.
  static const desktopLastUpdateCheck = 'desktop_last_update_check';

  /// Encrypted local enrollment for nearby sync.
  static const nearbySyncKey = 'nearby_sync_key';

  /// Device-local mappings and per-record versions for nearby sync.
  static const nearbySyncState = 'nearby_sync_state';

  /// Encrypted group purchase sightings, unrelated to library revisions.
  static const nearbyProSources = 'nearby_pro_sources';

  /// Theme mode: 'system', 'light', 'dark'.
  static const themeMode = 'theme_mode';

  /// Whether terminal themes also style app chrome.
  static const terminalThemesApplyToApp = 'terminal_themes_apply_to_app';

  /// Terminal font family.
  static const terminalFont = 'terminal_font';

  /// Terminal font size.
  static const terminalFontSize = 'terminal_font_size';

  /// Default terminal theme ID for light mode.
  static const defaultTerminalThemeLight = 'default_terminal_theme_light';

  /// Default terminal theme ID for dark mode.
  static const defaultTerminalThemeDark = 'default_terminal_theme_dark';

  /// Custom terminal themes (JSON array).
  static const customTerminalThemes = 'custom_terminal_themes';

  /// Terminal cursor style.
  static const cursorStyle = 'cursor_style';

  /// Terminal bell sound enabled.
  static const bellSound = 'bell_sound';

  /// Whether the remote shell may post desktop notifications (OSC 9/777/99).
  static const terminalNotifications = 'terminal_notifications';

  /// Keep the device awake while a terminal is active.
  static const terminalWakeLock = 'terminal_wake_lock';

  /// Enable tapping terminal file paths to open SFTP.
  static const terminalPathLinks = 'terminal_path_links';

  /// Show underlines for clickable terminal file paths.
  static const terminalPathLinkUnderlines = 'terminal_path_link_badges';

  /// Open SFTP HTML files in preview instead of the source editor.
  static const sftpPreviewHtmlByDefault = 'sftp_preview_html_by_default';

  /// Open forwarded localhost links in the embedded browser.
  static const portForwardBrowserLinks = 'port_forward_browser_links';

  /// Whether legacy shared-origin WebView cookies have been cleared.
  static const portForwardBrowserCookieIsolationMigration =
      'port_forward_browser_cookie_isolation_v1';

  /// Enable shell completion popups while typing in the terminal.
  static const shellCompletions = 'shell_completions';

  /// Ask before closing a tmux or MonkeyMux terminal window.
  static const confirmMuxWindowClose = 'confirm_mux_window_close';

  /// Fold unattended work in MonkeyMux window lists.
  static const muxInboxView = 'mux_inbox_view';

  /// Whether the large-screen mux sidebar stays expanded across connections
  /// and app runs.
  static const muxSidebarExpanded = 'mux_sidebar_expanded';

  /// Show Pro account-usage rings on the active MonkeyMux agent icon.
  static const showUsageRings = 'show_usage_rings';

  /// Float linked PR, issue, and file pills at the top of chats and terminals.
  static const showLinkedArtifactPills = 'show_linked_artifact_pills';

  /// Auto-lock timeout in minutes.
  static const autoLockTimeout = 'auto_lock_timeout';

  /// Whether to hide the app window in the OS app switcher.
  ///
  /// When unset, defaults to on while app lock is enabled and off otherwise.
  static const appSwitcherPrivacyCover = 'app_switcher_privacy_cover';

  /// Whether MonkeySSH Pro is currently unlocked from the store.
  static const monetizationProUnlocked = 'monetization_pro_unlocked';

  /// Active product ID that most recently unlocked MonkeySSH Pro.
  static const monetizationActiveProductId = 'monetization_active_product_id';

  /// Active offer ID that most recently unlocked MonkeySSH Pro.
  static const monetizationActiveOfferId = 'monetization_active_offer_id';

  /// Timestamp of the most recent entitlement update.
  static const monetizationEntitlementUpdatedAt =
      'monetization_entitlement_updated_at';

  /// Debug-only local premium override.
  static const monetizationDebugUnlocked = 'monetization_debug_unlocked';

  /// Saved host-scoped coding-agent launch presets.
  static const agentLaunchPresets = 'agent_launch_presets';

  /// Git worktrees MonkeySSH created for agent launches, keyed by host.
  static const agentWorktrees = 'agent_worktrees';

  /// Show update prompts for agent CLIs and ACP adapters.
  static const agentUpdateNotifications = 'agent_update_notifications';

  /// Saved host IDs pinned into the app's home-screen shortcut set.
  static const homeScreenShortcutHostIds = 'home_screen_shortcut_host_ids';

  /// Agent tools hidden from update prompts, launchers and handoff, by host.
  static const hiddenAgentTools = 'hidden_agent_tools';

  /// Saved host-scoped coding CLI launch preferences.
  static const hostCliLaunchPreferences = 'host_cli_launch_preferences';

  /// Remembered native-chat config options (model, effort, mode, etc.) keyed
  /// by host id and ACP provider id.
  static const acpAgentConfig = 'acp_agent_config';

  /// Whether the user visited or dismissed the alert suggestion on this device.
  static const agentAlertOfferDismissed = 'agent_alert_offer_dismissed';

  /// Host-scoped post-connect setup checklist state: completed steps and
  /// whether the checklist is hidden, keyed by host ID.
  static const hostSetupChecklist = 'host_setup_checklist';

  /// Per-host SSH agent forwarding opt-ins. Kept on this device only: never
  /// exported or imported with migration data.
  static const hostAgentForwarding = 'host_agent_forwarding';

  /// The random id of each host's SOCKS browser website data store, by host
  /// id. The stores exist only on this device, so this is never exported or
  /// imported.
  static const socksBrowserStores = 'socks_browser_stores';

  /// Cached agent runtime probe snapshots keyed by host ID so Agent Management
  /// opens immediately after reconnects and restarts while refreshing in the
  /// background. Device-local only; never exported or imported.
  static const agentRuntimeSnapshots = 'agent_runtime_snapshots';

  /// Hosts that rejected this device's push ticket and await a replacement.
  static const pushAwaitingHosts = 'push_notifications_awaiting_hosts';

  /// Each host's SFTP browser sort and hidden-file choices, by host id.
  static const sftpBrowserViews = 'sftp_browser_views';

  /// Each host's SFTP browser filter and the folder it belongs to, by host
  /// id.
  static const sftpBrowserFilters = 'sftp_browser_filters';

  /// App-wide default for ACP-capable agent windows.
  static const agentWindowModePreference = 'agent_window_mode_preference';

  /// Saved non-content references to recently used ACP sessions (JSON array).
  ///
  /// Only host/provider/bridge/session identifiers, an optional title and
  /// working directory, and activity timestamps are persisted; transcript
  /// content is never stored.
  static const acpRecentSessions = 'acp_recent_sessions';

  /// Device-local reference to the last foreground terminal or native chat.
  static const lastSession = 'last_session';

  /// Key prefix for the MonkeyMux window this device showed last, one row per
  /// host and workspace. The rest of the key is `[hostId,workspace]`. The
  /// choice belongs to this device, so the rows are never exported.
  static const lastViewedWindowPrefix = 'last_viewed_window:';

  /// Whether to reconnect hosts that were still open when the app comes back,
  /// on launch after an unexpected close or from the background.
  static const autoReconnectOpenHosts = 'auto_reconnect_open_hosts';

  /// Whether Home's Hosts tab groups hosts and windows by project.
  static const homeGroupsByProject = 'home_groups_by_project';

  /// Projects pinned to the top of Home's project view (JSON array of
  /// lowercase names).
  static const homePinnedProjects = 'home_pinned_projects';

  /// Projects collapsed in Home's project view (JSON array of lowercase
  /// names).
  static const homeCollapsedProjects = 'home_collapsed_projects';

  /// Device-local list of hosts to reconnect after an unexpected app close.
  static const openHostsRestore = 'open_hosts_restore';

  /// Canonical key of the last selected ACP session (JSON string).
  static const acpLastSelectedSession = 'acp_last_selected_session';

  /// Encrypted inline terminal snapshots, kept on this device only.
  static const acpInlineTranscriptPrefix = 'acp_inline_transcript:';

  /// Device-local encrypted instructions for a host and working directory.
  static const acpWorkspaceInstructionsPrefix = 'acp_workspace_instructions:';

  /// Key prefix for unsent native chat composer drafts, one row per session.
  ///
  /// The rest of the key is the session's draft identity, the JSON array
  /// `[hostId,providerId,acpSessionId]`. These rows hold user content, stay
  /// on this device, and are left out of migration exports.
  static const acpComposerDraftPrefix = 'acp_composer_draft:';

  /// Key prefix for the pasted-text chips of a draft, one row per session.
  ///
  /// Chips are written only when they change, so typing does not rewrite
  /// large pastes. Same identity suffix and handling as
  /// [acpComposerDraftPrefix].
  static const acpComposerDraftChipsPrefix = 'acp_composer_draft_chips:';

  /// Whether [key] holds an unsent native chat composer draft or its chips.
  static bool isAcpComposerDraft(String key) =>
      key.startsWith(acpComposerDraftPrefix) ||
      key.startsWith(acpComposerDraftChipsPrefix);

  /// Key prefixes of every draft row belonging to saved host [hostId].
  static List<String> acpComposerDraftHostPrefixes(int hostId) => [
    '$acpComposerDraftPrefix[$hostId,',
    '$acpComposerDraftChipsPrefix[$hostId,',
  ];

  /// Saved user-defined MCP servers for native agent sessions (JSON array).
  ///
  /// Environment variable and HTTP header values are stored encrypted.
  static const acpMcpServers = 'acp_mcp_servers';

  /// Key prefix for saved model provider settings, one row per host and
  /// agent (JSON array). The rest of the key is `[hostId,agentProviderId]`.
  /// Header values are encrypted with this device's key, so the rows stay
  /// on this device.
  static const acpModelProvidersPrefix = 'acp_model_providers:';

  /// Saved user-defined ACP agent definitions and their device-local
  /// approvals (JSON array). Environment variables are stored by name only.
  static const acpCustomProviders = 'acp_custom_providers';

  /// Enable shared clipboard between device and remote session.
  ///
  /// The remote host can update the local clipboard through OSC 52 and remote
  /// clipboard utilities when available.
  static const sharedClipboard = 'shared_clipboard';

  /// Allow the remote host to read the local clipboard.
  static const sharedClipboardLocalRead = 'shared_clipboard_local_read';

  /// Whether tapping the terminal automatically shows the keyboard.
  ///
  /// When disabled, the keyboard can only be toggled via the toolbar button.
  static const tapToShowKeyboard = 'tap_to_show_keyboard';

  /// Whether the terminal's extended keyboard toolbar is shown.
  ///
  /// Device-local because desktop platforms with a hardware keyboard (such as
  /// macOS) default to off while touch platforms default to on.
  static const showKeyboardToolbar = 'show_keyboard_toolbar';

  /// Whether a hardware keyboard's Enter sends the native chat message.
  ///
  /// When enabled, Shift+Enter and Alt/Option+Enter add a line instead. Only
  /// desktop platforms offer it; see [supportsChatEnterSends].
  static const chatEnterSends = 'chat_enter_sends';

  /// Whether terminals draw their text from a texture of glyphs; see
  /// [terminalGlyphTextureSupportedProvider].
  ///
  /// Device-local because it is a trial on one device's graphics hardware.
  static const terminalGlyphTexture = 'terminal_glyph_texture';

  /// Whether anonymous analytics and crash reporting are enabled.
  static const telemetryCollection = 'telemetry_collection';

  /// State of the one-time telemetry opt-in prompt.
  static const telemetryOptInPromptState = 'telemetry_opt_in_prompt_state';

  /// Count of foreground app launches used to delay the telemetry prompt.
  static const telemetryAppLaunchCount = 'telemetry_app_launch_count';

  /// Connection days and last request time for the system rating prompt.
  static const appReviewPrompt = 'app_review_prompt';
}

/// Service for managing app settings.
class SettingsService {
  /// Creates a new [SettingsService].
  SettingsService(this._db);

  final AppDatabase _db;
  Map<String, String>? _cache;
  Future<void>? _preloadFuture;
  int _cacheGeneration = 0;

  static final _inTransactionZoneKey = Object();

  bool get _inOwnTransaction =>
      identical(Zone.current[_inTransactionZoneKey], this);

  static const _uncachedPrefixes = <String>[
    SettingKeys.nearbySyncKey,
    SettingKeys.nearbySyncState,
    SettingKeys.nearbyProSources,
    SettingKeys.acpAgentConfig,
    SettingKeys.acpInlineTranscriptPrefix,
    SettingKeys.acpComposerDraftPrefix,
    SettingKeys.acpComposerDraftChipsPrefix,
    SettingKeys.acpWorkspaceInstructionsPrefix,
    SettingKeys.acpModelProvidersPrefix,
    SettingKeys.lastViewedWindowPrefix,
  ];

  static bool _isCacheableKey(String key) {
    for (final prefix in _uncachedPrefixes) {
      if (key.startsWith(prefix)) {
        return false;
      }
    }
    return true;
  }

  /// Whether [preload] has populated the in-memory settings cache.
  bool get isPreloaded => _cache != null;

  /// Loads all non-draft, non-large-prefix settings into an in-memory cache
  /// in a single SQLite query so startup notifiers avoid per-key round trips.
  ///
  /// Concurrent calls share one in-flight query.
  Future<void> preload() {
    if (_cache != null) {
      return Future<void>.value();
    }
    final inFlight = _preloadFuture;
    if (inFlight != null) {
      return inFlight;
    }
    final generation = _cacheGeneration;
    final settings = _db.settings;
    Expression<bool> filter = const Constant(true);
    for (final prefix in _uncachedPrefixes) {
      filter = filter & settingKeyStartsWith(settings.key, prefix).not();
    }
    late final Future<void> load;
    load = (_db.select(settings)..where((_) => filter))
        .get()
        .then((rows) {
          if (generation != _cacheGeneration) {
            return;
          }
          _cache = <String, String>{for (final row in rows) row.key: row.value};
        })
        .whenComplete(() {
          if (identical(_preloadFuture, load)) {
            _preloadFuture = null;
          }
        });
    _preloadFuture = load;
    return load;
  }

  /// Reads [key] again after another service wrote it to the database, so that
  /// the cache does not keep the old value.
  Future<void> reload(String key) async {
    _invalidateInFlightPreloadIfNeeded(key);
    final generation = _cacheGeneration;
    _updateCacheEntry(key, await _readStringFromDb(key), generation);
  }

  /// Drops the in-memory settings cache so subsequent reads query SQLite.
  void clearCache() {
    _cacheGeneration++;
    _cache = null;
    _preloadFuture = null;
  }

  /// Synchronously reads a cached string setting when [isPreloaded] is true.
  String? peekString(String key) {
    final cache = _cache;
    if (cache == null || !_isCacheableKey(key)) {
      return null;
    }
    return cache[key];
  }

  /// Synchronously reads a cached int setting when [isPreloaded] is true.
  int? peekInt(String key) {
    final value = peekString(key);
    return value != null ? int.tryParse(value) : null;
  }

  /// Synchronously reads a cached bool setting when [isPreloaded] is true.
  bool peekBool(String key, {bool defaultValue = false}) {
    final value = peekString(key);
    if (value == 'true') return true;
    if (value == 'false') return false;
    return defaultValue;
  }

  Future<String?> _readStringFromDb(String key) async {
    final result = await (_db.select(
      _db.settings,
    )..where((s) => s.key.equals(key))).getSingleOrNull();
    return result?.value;
  }

  /// Get a string setting.
  Future<String?> getString(String key) async {
    if (_isCacheableKey(key)) {
      final inFlight = _preloadFuture;
      if (inFlight != null) {
        try {
          await inFlight;
        } on Object {
          // Fall through to a direct read if preload failed.
        }
      }
      final cache = _cache;
      if (cache != null) {
        return cache[key];
      }
    }
    return _readStringFromDb(key);
  }

  /// Get an int setting.
  Future<int?> getInt(String key) async {
    final value = await getString(key);
    return value != null ? int.tryParse(value) : null;
  }

  /// Get a bool setting.
  Future<bool> getBool(String key, {bool defaultValue = false}) async {
    final value = await getString(key);
    if (value == 'true') return true;
    if (value == 'false') return false;
    return defaultValue;
  }

  /// Get a JSON setting.
  Future<Map<String, dynamic>?> getJson(String key) async {
    final value = await getString(key);
    return _decodeJsonMap(value);
  }

  Map<String, dynamic>? _decodeJsonMap(String? value) {
    if (value == null) return null;
    try {
      final decoded = jsonDecode(value);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Set a string setting.
  Future<void> setString(String key, String value) async {
    _invalidateInFlightPreloadIfNeeded(key);
    final generation = _cacheGeneration;
    await _db
        .into(_db.settings)
        .insertOnConflictUpdate(
          SettingsCompanion.insert(key: key, value: value),
        );
    if (!_inOwnTransaction) {
      _updateCacheEntry(key, value, generation);
    }
  }

  /// Replaces a string setting only while it still holds [expected], so a
  /// value written concurrently by another writer wins.
  Future<void> replaceString(
    String key, {
    required String expected,
    required String value,
  }) async {
    _invalidateInFlightPreloadIfNeeded(key);
    final generation = _cacheGeneration;
    final updated =
        await (_db.update(_db.settings)
              ..where((s) => s.key.equals(key) & s.value.equals(expected)))
            .write(SettingsCompanion(value: Value(value)));
    if (updated > 0) {
      _updateCacheEntry(key, value, generation);
    }
  }

  /// Set an int setting.
  Future<void> setInt(String key, int value) =>
      setString(key, value.toString());

  /// Set a bool setting.
  Future<void> setBool(String key, {required bool value}) =>
      setString(key, value.toString());

  /// Set a JSON setting.
  Future<void> setJson(String key, Map<String, dynamic> value) =>
      setString(key, jsonEncode(value));

  /// Atomically reads and updates a JSON setting.
  ///
  /// Returning null from [update] removes the setting. The transaction also
  /// serializes updates made through other services using this database.
  Future<void> updateJson(
    String key,
    Map<String, dynamic>? Function(Map<String, dynamic>? current) update,
  ) async {
    _invalidateInFlightPreloadIfNeeded(key);
    final generation = _cacheGeneration;
    String? encoded;
    await _db.transaction(
      () => runZoned(() async {
        final current = _decodeJsonMap(await _readStringFromDb(key));
        final value = update(current);
        if (value == null) {
          await delete(key);
        } else {
          encoded = jsonEncode(value);
          await setString(key, encoded!);
        }
      }, zoneValues: {_inTransactionZoneKey: this}),
    );
    _updateCacheEntry(key, encoded, generation);
  }

  /// Returns every setting whose key starts with [prefix], keyed by full key.
  ///
  /// With [valueLength], each value is cut to its first [valueLength]
  /// characters in SQL, so large values are never loaded.
  Future<Map<String, String>> getStringsWithPrefix(
    String prefix, {
    int? valueLength,
  }) async {
    final settings = _db.settings;
    final value = valueLength == null
        ? settings.value
        : settings.value.substr(1, valueLength);
    final query = _db.selectOnly(settings)
      ..addColumns([settings.key, value])
      ..where(settingKeyStartsWith(settings.key, prefix));
    final rows = await query.get();
    return <String, String>{
      for (final row in rows)
        if (row.read(settings.key) case final key? when key.startsWith(prefix))
          key: row.read(value) ?? '',
    };
  }

  /// Returns the keys of every setting that starts with [prefix], without
  /// reading any values.
  Future<List<String>> getKeysWithPrefix(String prefix) async {
    final settings = _db.settings;
    final query = _db.selectOnly(settings)
      ..addColumns([settings.key])
      ..where(settingKeyStartsWith(settings.key, prefix));
    final rows = await query.get();
    return [
      for (final row in rows)
        if (row.read(settings.key) case final key? when key.startsWith(prefix))
          key,
    ];
  }

  /// Writes several settings in one transaction; a `null` value deletes.
  Future<void> setStrings(Map<String, String?> values) async {
    for (final key in values.keys) {
      _invalidateInFlightPreloadIfNeeded(key);
    }
    final generation = _cacheGeneration;
    await _db.transaction(
      () => runZoned(() async {
        for (final MapEntry(:key, :value) in values.entries) {
          if (value == null) {
            await delete(key);
          } else {
            await setString(key, value);
          }
        }
      }, zoneValues: {_inTransactionZoneKey: this}),
    );
    for (final MapEntry(:key, :value) in values.entries) {
      _updateCacheEntry(key, value, generation);
    }
  }

  /// Delete a setting.
  Future<void> delete(String key) async {
    _invalidateInFlightPreloadIfNeeded(key);
    final generation = _cacheGeneration;
    await (_db.delete(_db.settings)..where((s) => s.key.equals(key))).go();
    if (!_inOwnTransaction) {
      _updateCacheEntry(key, null, generation);
    }
  }

  void _invalidateInFlightPreloadIfNeeded(String key) {
    if (_preloadFuture != null && _isCacheableKey(key)) {
      _cacheGeneration++;
      _preloadFuture = null;
    }
  }

  void _updateCacheEntry(String key, String? value, int generation) {
    if (!_isCacheableKey(key)) {
      return;
    }
    final cache = _cache;
    if (cache == null) {
      // A preload may have started while this write was in flight; discard its
      // pre-write snapshot so it cannot shadow this mutation.
      _invalidateInFlightPreloadIfNeeded(key);
      return;
    }
    if (generation != _cacheGeneration) {
      return;
    }
    if (value == null) {
      cache.remove(key);
    } else {
      cache[key] = value;
    }
  }

  /// Watch a setting.
  Stream<String?> watchString(String key) => (_db.select(
    _db.settings,
  )..where((s) => s.key.equals(key))).watchSingleOrNull().map((s) => s?.value);
}

/// Matches setting keys that start with [prefix].
///
/// Keys compare as binary text, so the prefix range is `[prefix, next)` where
/// `next` bumps the prefix's last code unit. Unlike `LIKE`, this is exact and
/// case-sensitive, and `_` is not a wildcard.
Expression<bool> settingKeyStartsWith(
  GeneratedColumn<String> key,
  String prefix,
) {
  if (prefix.isEmpty) {
    throw ArgumentError.value(prefix, 'prefix', 'must not be empty');
  }
  final last = prefix.codeUnitAt(prefix.length - 1);
  final upperBound =
      prefix.substring(0, prefix.length - 1) + String.fromCharCode(last + 1);
  return key.isBiggerOrEqualValue(prefix) & key.isSmallerThanValue(upperBound);
}

/// Provider for [SettingsService].
final settingsServiceProvider = Provider<SettingsService>(
  (ref) => SettingsService(ref.watch(databaseProvider)),
);

/// Changes identity whenever persisted settings are replaced behind the
/// running notifiers (for example by a migration import).
///
/// Providers that cache a value read from [SettingsService] watch this so
/// invalidating it reloads them. Invalidating [settingsServiceProvider] is not
/// enough: production overrides it with a fixed instance, and Riverpod only
/// notifies dependents when the provider's value changes.
final settingsGenerationProvider = Provider<Object>((ref) {
  final settings = ref.read(settingsServiceProvider);
  ref.onDispose(settings.clearCache);
  return Object();
});

abstract class _AsyncSettingsNotifier<T> extends Notifier<T> {
  late SettingsService _settings;
  bool _disposed = false;
  Future<void>? _initialization;
  var _stateRevision = 0;

  SettingsService get _settingsService => _settings;

  bool get _isDisposed => _disposed;

  T get _defaultValue;

  /// Returns the persisted value synchronously when [settings] has already
  /// been preloaded, or `null` to fall back to asynchronous loading.
  T? _tryLoadSync(SettingsService settings) => null;

  Future<T> _loadValue(SettingsService settings);

  @override
  T build() {
    ref.watch(settingsGenerationProvider);
    _settings = ref.watch(settingsServiceProvider);
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    final initializationRevision = ++_stateRevision;
    final settings = _settings;
    final syncValue = _tryLoadSync(settings);
    if (syncValue != null) {
      _initialization = Future<void>.value();
      return syncValue;
    }
    _initialization = Future<void>.microtask(
      () => _init(initializationRevision, settings),
    );
    return _defaultValue;
  }

  Future<void> _init(
    int initializationRevision,
    SettingsService settings,
  ) async {
    if (_disposed || initializationRevision != _stateRevision) return;
    final value = await _loadValue(settings);
    if (_disposed || initializationRevision != _stateRevision) return;
    state = value;
  }

  /// Waits until this notifier has loaded its persisted value.
  Future<T> initializedValue() async {
    await _initialization;
    return state;
  }

  /// Publishes a user choice, including optimistic updates before persistence.
  ///
  /// Incrementing the revision prevents an older initialization read from
  /// replacing a newer user choice when both operations overlap.
  void _setPersistedState(T value) {
    _stateRevision++;
    state = value;
  }
}

/// Notifier for a boolean setting backed by [SettingsService].
class BooleanSettingsNotifier extends _AsyncSettingsNotifier<bool> {
  /// Creates a boolean settings notifier for [_key] with [defaultValue].
  BooleanSettingsNotifier(this._key, {required bool defaultValue})
    : _defaultValue = defaultValue;

  final String _key;

  @override
  final bool _defaultValue;

  @override
  bool? _tryLoadSync(SettingsService settings) => settings.isPreloaded
      ? settings.peekBool(_key, defaultValue: _defaultValue)
      : null;

  @override
  Future<bool> _loadValue(SettingsService settings) =>
      settings.getBool(_key, defaultValue: _defaultValue);

  /// Persists whether this setting is enabled.
  Future<void> setEnabled({required bool enabled}) async {
    await _settingsService.setBool(_key, value: enabled);
    _setPersistedState(enabled);
  }
}

NotifierProvider<BooleanSettingsNotifier, bool> _booleanSettingsProvider(
  String key, {
  required bool defaultValue,
}) => NotifierProvider<BooleanSettingsNotifier, bool>(
  () => BooleanSettingsNotifier(key, defaultValue: defaultValue),
);

FutureProvider<bool> _initializedBoolProvider(
  NotifierProvider<BooleanSettingsNotifier, bool> notifierProvider,
) => FutureProvider<bool>((ref) async {
  final value = await ref.watch(notifierProvider.notifier).initializedValue();
  // Watching the default before initialization can invalidate a pending read
  // with no listeners, leaving its future waiting for a rebuild indefinitely.
  if (!ref.mounted) return value;
  return ref.watch(notifierProvider);
});

/// Notifier for the app-wide coding-agent window default.
class AgentWindowModePreferenceNotifier
    extends _AsyncSettingsNotifier<AgentWindowModePreference> {
  @override
  AgentWindowModePreference get _defaultValue =>
      AgentWindowModePreference.askEveryTime;

  @override
  AgentWindowModePreference? _tryLoadSync(SettingsService settings) =>
      settings.isPreloaded
      ? AgentWindowModePreferencePresentation.fromStorageValue(
          settings.peekString(SettingKeys.agentWindowModePreference),
        )
      : null;

  @override
  Future<AgentWindowModePreference> _loadValue(
    SettingsService settings,
  ) async => AgentWindowModePreferencePresentation.fromStorageValue(
    await settings.getString(SettingKeys.agentWindowModePreference),
  );

  /// Persists the default used by ordinary taps on ACP-capable agents.
  Future<void> setPreference(AgentWindowModePreference preference) async {
    await _settingsService.setString(
      SettingKeys.agentWindowModePreference,
      preference.storageValue,
    );
    _setPersistedState(preference);
  }
}

/// App-wide coding-agent window default with write capability.
final agentWindowModePreferenceNotifierProvider =
    NotifierProvider<
      AgentWindowModePreferenceNotifier,
      AgentWindowModePreference
    >(AgentWindowModePreferenceNotifier.new);

/// Notifier for theme mode with write capability.
class ThemeModeNotifier extends _AsyncSettingsNotifier<ThemeMode> {
  @override
  ThemeMode get _defaultValue => ThemeMode.system;

  @override
  ThemeMode? _tryLoadSync(SettingsService settings) => settings.isPreloaded
      ? _parseThemeMode(settings.peekString(SettingKeys.themeMode) ?? 'system')
      : null;

  @override
  Future<ThemeMode> _loadValue(SettingsService settings) async {
    final value = await settings.getString(SettingKeys.themeMode) ?? 'system';
    return _parseThemeMode(value);
  }

  /// Set the theme mode.
  Future<void> setThemeMode(ThemeMode mode) async {
    final value = switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      ThemeMode.system => 'system',
    };
    await _settingsService.setString(SettingKeys.themeMode, value);
    _setPersistedState(mode);
  }

  ThemeMode _parseThemeMode(String value) => switch (value) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };
}

/// Provider for theme mode with write capability.
final themeModeNotifierProvider =
    NotifierProvider<ThemeModeNotifier, ThemeMode>(ThemeModeNotifier.new);

/// Notifier for terminal themes applying to app chrome.
class TerminalThemesApplyToAppNotifier extends BooleanSettingsNotifier {
  /// Creates the notifier for [SettingKeys.terminalThemesApplyToApp].
  TerminalThemesApplyToAppNotifier()
    : super(SettingKeys.terminalThemesApplyToApp, defaultValue: true);
}

/// Provider for terminal themes applying to app chrome with write capability.
final terminalThemesApplyToAppNotifierProvider =
    NotifierProvider<TerminalThemesApplyToAppNotifier, bool>(
      TerminalThemesApplyToAppNotifier.new,
    );

/// Smallest terminal and native-chat font size the app supports.
const minFontSize = 8.0;

/// Largest terminal and native-chat font size the app supports.
const maxFontSize = 32.0;

/// Clamps [size] to the supported font-size range shared by pinch zoom,
/// persistence and the Settings slider.
double clampFontSize(num size) => size.isFinite
    ? size.clamp(minFontSize, maxFontSize).toDouble()
    : minFontSize;

/// Notifier for font size with write capability.
class FontSizeNotifier extends _AsyncSettingsNotifier<double> {
  Future<void> _writeChain = Future<void>.value();
  int _latestWriteToken = 0;

  @override
  double get _defaultValue => 14;

  @override
  double? _tryLoadSync(SettingsService settings) {
    if (!settings.isPreloaded) return null;
    final value = settings.peekInt(SettingKeys.terminalFontSize);
    return value == null ? 14.0 : clampFontSize(value);
  }

  @override
  Future<double> _loadValue(SettingsService settings) async {
    final value = await settings.getInt(SettingKeys.terminalFontSize);
    return value == null ? 14.0 : clampFontSize(value);
  }

  /// Set the font size, clamped to the supported range.
  Future<void> setFontSize(double requestedSize) async {
    final size = clampFontSize(requestedSize);
    _setPersistedState(size);
    final writeToken = ++_latestWriteToken;
    final nextWrite = _writeChain.catchError((Object _) {}).then((_) async {
      if (_isDisposed || writeToken != _latestWriteToken) {
        return;
      }
      await _settingsService.setInt(SettingKeys.terminalFontSize, size.round());
    });
    _writeChain = nextWrite;
    await nextWrite;
  }
}

/// Provider for font size with write capability.
final fontSizeNotifierProvider = NotifierProvider<FontSizeNotifier, double>(
  FontSizeNotifier.new,
);

/// Notifier for font family with write capability.
class FontFamilyNotifier extends _AsyncSettingsNotifier<String> {
  @override
  String get _defaultValue => 'monospace';

  @override
  String? _tryLoadSync(SettingsService settings) => settings.isPreloaded
      ? settings.peekString(SettingKeys.terminalFont) ?? 'monospace'
      : null;

  @override
  Future<String> _loadValue(SettingsService settings) async =>
      await settings.getString(SettingKeys.terminalFont) ?? 'monospace';

  /// Set the font family.
  Future<void> setFontFamily(String family) async {
    await _settingsService.setString(SettingKeys.terminalFont, family);
    _setPersistedState(family);
  }
}

/// Provider for font family with write capability.
final fontFamilyNotifierProvider = NotifierProvider<FontFamilyNotifier, String>(
  FontFamilyNotifier.new,
);

/// Notifier for auto-lock timeout with write capability.
class AutoLockTimeoutNotifier extends _AsyncSettingsNotifier<int> {
  @override
  int get _defaultValue => 5;

  @override
  int? _tryLoadSync(SettingsService settings) => settings.isPreloaded
      ? settings.peekInt(SettingKeys.autoLockTimeout) ?? 5
      : null;

  @override
  Future<int> _loadValue(SettingsService settings) async =>
      await settings.getInt(SettingKeys.autoLockTimeout) ?? 5;

  /// Set the auto-lock timeout in minutes.
  Future<void> setTimeout(int minutes) async {
    await _settingsService.setInt(SettingKeys.autoLockTimeout, minutes);
    _setPersistedState(minutes);
  }
}

/// Provider for auto-lock timeout with write capability.
final autoLockTimeoutNotifierProvider =
    NotifierProvider<AutoLockTimeoutNotifier, int>(AutoLockTimeoutNotifier.new);

/// Notifier for mux window close confirmations.
class ConfirmMuxWindowCloseNotifier extends BooleanSettingsNotifier {
  /// Creates the notifier for [SettingKeys.confirmMuxWindowClose].
  ConfirmMuxWindowCloseNotifier()
    : super(SettingKeys.confirmMuxWindowClose, defaultValue: true);
}

/// Provider for mux window close confirmations.
final confirmMuxWindowCloseNotifierProvider =
    NotifierProvider<ConfirmMuxWindowCloseNotifier, bool>(
      ConfirmMuxWindowCloseNotifier.new,
    );

/// Whether the device's MonkeyMux lists fold work that needs no attention.
final muxInboxViewProvider = _booleanSettingsProvider(
  SettingKeys.muxInboxView,
  defaultValue: false,
);

/// Notifier for large-screen mux sidebar expansion with optimistic updates
/// and serialized persistence.
class MuxSidebarExpandedNotifier extends _AsyncSettingsNotifier<bool> {
  Future<void> _writeChain = Future<void>.value();
  int _latestWriteToken = 0;

  @override
  bool get _defaultValue => false;

  @override
  bool? _tryLoadSync(SettingsService settings) => settings.isPreloaded
      ? settings.peekBool(SettingKeys.muxSidebarExpanded)
      : null;

  @override
  Future<bool> _loadValue(SettingsService settings) =>
      settings.getBool(SettingKeys.muxSidebarExpanded);

  /// Persists whether the large-screen mux sidebar should stay expanded.
  Future<void> setExpanded({required bool expanded}) async {
    _setPersistedState(expanded);
    final writeToken = ++_latestWriteToken;
    final nextWrite = _writeChain.catchError((Object _) {}).then((_) async {
      if (_isDisposed || writeToken != _latestWriteToken) {
        return;
      }
      await _settingsService.setBool(
        SettingKeys.muxSidebarExpanded,
        value: expanded,
      );
    });
    _writeChain = nextWrite;
    await nextWrite;
  }
}

/// Provider for large-screen mux sidebar expansion with write capability.
final muxSidebarExpandedNotifierProvider =
    NotifierProvider<MuxSidebarExpandedNotifier, bool>(
      MuxSidebarExpandedNotifier.new,
    );

/// Notifier for cursor style with write capability.
class CursorStyleNotifier extends _AsyncSettingsNotifier<String> {
  @override
  String get _defaultValue => 'block';

  @override
  String? _tryLoadSync(SettingsService settings) => settings.isPreloaded
      ? settings.peekString(SettingKeys.cursorStyle) ?? 'block'
      : null;

  @override
  Future<String> _loadValue(SettingsService settings) async =>
      await settings.getString(SettingKeys.cursorStyle) ?? 'block';

  /// Set the cursor style.
  Future<void> setCursorStyle(String style) async {
    await _settingsService.setString(SettingKeys.cursorStyle, style);
    _setPersistedState(style);
  }
}

/// Provider for cursor style with write capability.
final cursorStyleNotifierProvider =
    NotifierProvider<CursorStyleNotifier, String>(CursorStyleNotifier.new);

/// Notifier for bell sound with write capability.
class BellSoundNotifier extends BooleanSettingsNotifier {
  /// Creates the notifier for [SettingKeys.bellSound].
  BellSoundNotifier() : super(SettingKeys.bellSound, defaultValue: true);
}

/// Provider for bell sound with write capability.
final bellSoundNotifierProvider = NotifierProvider<BellSoundNotifier, bool>(
  BellSoundNotifier.new,
);

/// Notifier for terminal desktop notifications (OSC 9/777/99) with write
/// capability.
class TerminalNotificationsNotifier extends BooleanSettingsNotifier {
  /// Creates the notifier for [SettingKeys.terminalNotifications].
  TerminalNotificationsNotifier()
    : super(SettingKeys.terminalNotifications, defaultValue: true);
}

/// Provider for terminal desktop notifications with write capability.
final terminalNotificationsNotifierProvider =
    NotifierProvider<TerminalNotificationsNotifier, bool>(
      TerminalNotificationsNotifier.new,
    );

/// Provider for coding-agent update indicators.
final agentUpdateNotificationsNotifierProvider = _booleanSettingsProvider(
  SettingKeys.agentUpdateNotifications,
  defaultValue: true,
);

/// Provider for terminal wake lock with write capability.
final terminalWakeLockNotifierProvider = _booleanSettingsProvider(
  SettingKeys.terminalWakeLock,
  defaultValue: false,
);

/// Whether this build and device offer to draw terminal text from a texture of
/// glyphs: phones with Impeller, in builds with a diagnostics log.
///
/// Desktop is left out because Flutter draws the edges of its letters heavier
/// or lighter by the colour of the text, which one image cannot do.
final terminalGlyphTextureSupportedProvider = Provider<bool>(
  (ref) =>
      isDiagnosticsLoggingEnabled &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS) &&
      // True when Impeller draws.
      ImageFilter.isShaderFilterSupported,
);

/// Provider for drawing terminal text from a texture of glyphs.
final terminalGlyphTextureNotifierProvider = _booleanSettingsProvider(
  SettingKeys.terminalGlyphTexture,
  defaultValue: false,
);

/// Provider for terminal file path links with write capability.
final terminalPathLinksNotifierProvider = _booleanSettingsProvider(
  SettingKeys.terminalPathLinks,
  defaultValue: true,
);

/// Provider for terminal file path underlines with write capability.
final terminalPathLinkUnderlinesNotifierProvider = _booleanSettingsProvider(
  SettingKeys.terminalPathLinkUnderlines,
  defaultValue: true,
);

/// Whether an ordinary SFTP HTML open starts in the embedded browser.
final sftpPreviewHtmlByDefaultNotifierProvider = _booleanSettingsProvider(
  SettingKeys.sftpPreviewHtmlByDefault,
  defaultValue: false,
);

/// Provider for forwarded localhost links with write capability.
final portForwardBrowserLinksNotifierProvider = _booleanSettingsProvider(
  SettingKeys.portForwardBrowserLinks,
  defaultValue: true,
);

/// Provider for terminal shell completion popups with write capability.
final shellCompletionsNotifierProvider = _booleanSettingsProvider(
  SettingKeys.shellCompletions,
  defaultValue: true,
);

/// Provider controlling whether floating linked-artifact pills are displayed
/// at the top of chats and terminals.
final showLinkedArtifactPillsNotifierProvider = _booleanSettingsProvider(
  SettingKeys.showLinkedArtifactPills,
  defaultValue: true,
);

/// State for terminal theme settings (light and dark).
class TerminalThemeSettings {
  /// Creates a new [TerminalThemeSettings].
  const TerminalThemeSettings({
    required this.lightThemeId,
    required this.darkThemeId,
  });

  /// Theme ID for light mode.
  final String lightThemeId;

  /// Theme ID for dark mode.
  final String darkThemeId;

  /// Creates a copy with the given fields replaced.
  TerminalThemeSettings copyWith({String? lightThemeId, String? darkThemeId}) =>
      TerminalThemeSettings(
        lightThemeId: lightThemeId ?? this.lightThemeId,
        darkThemeId: darkThemeId ?? this.darkThemeId,
      );
}

/// Notifier for terminal theme settings.
class TerminalThemeSettingsNotifier
    extends _AsyncSettingsNotifier<TerminalThemeSettings> {
  @override
  TerminalThemeSettings get _defaultValue => const TerminalThemeSettings(
    lightThemeId: TerminalThemes.defaultLightThemeId,
    darkThemeId: TerminalThemes.defaultDarkThemeId,
  );

  @override
  TerminalThemeSettings? _tryLoadSync(SettingsService settings) {
    if (!settings.isPreloaded) return null;
    final light = settings.peekString(SettingKeys.defaultTerminalThemeLight);
    final dark = settings.peekString(SettingKeys.defaultTerminalThemeDark);
    final customThemeIds = _parseCustomTerminalThemeIds(
      settings.peekString(SettingKeys.customTerminalThemes),
    );
    final lightThemeId = _normalizeThemeId(
      light,
      brightness: Brightness.light,
      customThemeIds: customThemeIds,
    );
    final darkThemeId = _normalizeThemeId(
      dark,
      brightness: Brightness.dark,
      customThemeIds: customThemeIds,
    );
    // Defer to async load only when a legacy stored ID needs migration write.
    if ((light != null && light != lightThemeId) ||
        (dark != null && dark != darkThemeId)) {
      return null;
    }
    return TerminalThemeSettings(
      lightThemeId: lightThemeId,
      darkThemeId: darkThemeId,
    );
  }

  @override
  Future<TerminalThemeSettings> _loadValue(SettingsService settings) async {
    final revision = _stateRevision;
    final light = await settings.getString(
      SettingKeys.defaultTerminalThemeLight,
    );
    final dark = await settings.getString(SettingKeys.defaultTerminalThemeDark);
    final customThemeIds = await _getCustomTerminalThemeIds(settings);
    final lightThemeId = _normalizeThemeId(
      light,
      brightness: Brightness.light,
      customThemeIds: customThemeIds,
    );
    final darkThemeId = _normalizeThemeId(
      dark,
      brightness: Brightness.dark,
      customThemeIds: customThemeIds,
    );
    // A user choice published meanwhile owns storage; skip normalization.
    if (_isDisposed || revision != _stateRevision) return state;
    await _persistNormalizedThemeId(
      settings,
      key: SettingKeys.defaultTerminalThemeLight,
      storedThemeId: light,
      normalizedThemeId: lightThemeId,
    );
    await _persistNormalizedThemeId(
      settings,
      key: SettingKeys.defaultTerminalThemeDark,
      storedThemeId: dark,
      normalizedThemeId: darkThemeId,
    );
    return TerminalThemeSettings(
      lightThemeId: lightThemeId,
      darkThemeId: darkThemeId,
    );
  }

  Future<Set<String>> _getCustomTerminalThemeIds(
    SettingsService settings,
  ) async => _parseCustomTerminalThemeIds(
    await settings.getString(SettingKeys.customTerminalThemes),
  );

  Set<String> _parseCustomTerminalThemeIds(String? raw) => {
    for (final item in decodeJsonList(raw))
      if (TerminalThemeData.tryFromJson(item) case final theme?) theme.id,
  };

  String _normalizeThemeId(
    String? themeId, {
    required Brightness brightness,
    required Set<String> customThemeIds,
  }) {
    final defaultThemeId = TerminalThemes.defaultThemeIdForBrightness(
      brightness,
    );
    if (themeId == null || themeId.isEmpty) {
      return defaultThemeId;
    }
    if (customThemeIds.contains(themeId)) {
      return themeId;
    }
    final resolvedThemeId = TerminalThemes.resolveThemeId(themeId);
    if (TerminalThemes.getById(resolvedThemeId) != null) {
      return resolvedThemeId;
    }
    return defaultThemeId;
  }

  Future<void> _persistNormalizedThemeId(
    SettingsService settings, {
    required String key,
    required String? storedThemeId,
    required String normalizedThemeId,
  }) async {
    if (storedThemeId != null && storedThemeId != normalizedThemeId) {
      await settings.replaceString(
        key,
        expected: storedThemeId,
        value: normalizedThemeId,
      );
    }
  }

  /// Set the light mode theme.
  Future<void> setLightTheme(String themeId) async {
    await _settingsService.setString(
      SettingKeys.defaultTerminalThemeLight,
      themeId,
    );
    _setPersistedState(state.copyWith(lightThemeId: themeId));
  }

  /// Set the dark mode theme.
  Future<void> setDarkTheme(String themeId) async {
    await _settingsService.setString(
      SettingKeys.defaultTerminalThemeDark,
      themeId,
    );
    _setPersistedState(state.copyWith(darkThemeId: themeId));
  }
}

/// Provider for terminal theme settings.
final terminalThemeSettingsProvider =
    NotifierProvider<TerminalThemeSettingsNotifier, TerminalThemeSettings>(
      TerminalThemeSettingsNotifier.new,
    );

/// Provider for shared clipboard setting.
final sharedClipboardProvider = _initializedBoolProvider(
  sharedClipboardNotifierProvider,
);

/// Provider for local clipboard read sharing setting.
final sharedClipboardLocalReadProvider = _initializedBoolProvider(
  sharedClipboardLocalReadNotifierProvider,
);

/// Initialized preference: prevents a default-on probe before saved opt-out loads.
final showUsageRingsProvider = _initializedBoolProvider(
  showUsageRingsNotifierProvider,
);

/// Persists the user's choice independently of current Pro entitlement.
class ShowUsageRingsNotifier extends BooleanSettingsNotifier {
  /// Defaults on; access is separately guarded by the Pro feature gate.
  ShowUsageRingsNotifier()
    : super(SettingKeys.showUsageRings, defaultValue: true);
}

/// Writable usage-ring preference.
final showUsageRingsNotifierProvider =
    NotifierProvider<ShowUsageRingsNotifier, bool>(ShowUsageRingsNotifier.new);

/// Provider for shared clipboard setting with write capability.
final sharedClipboardNotifierProvider = _booleanSettingsProvider(
  SettingKeys.sharedClipboard,
  defaultValue: false,
);

/// Provider for local clipboard read sharing with write capability.
final sharedClipboardLocalReadNotifierProvider = _booleanSettingsProvider(
  SettingKeys.sharedClipboardLocalRead,
  defaultValue: false,
);

/// Provider for tap-to-show-keyboard setting with write capability.
final tapToShowKeyboardNotifierProvider = _booleanSettingsProvider(
  SettingKeys.tapToShowKeyboard,
  defaultValue: true,
);

/// Whether the terminal's extended keyboard toolbar starts visible on
/// [platform] when the user has not saved a choice yet.
bool defaultShowKeyboardToolbar(TargetPlatform platform) =>
    platform != TargetPlatform.macOS;

/// Notifier for terminal extended keyboard toolbar visibility with optimistic
/// updates and serialized persistence.
class ShowKeyboardToolbarNotifier extends _AsyncSettingsNotifier<bool> {
  Future<void> _writeChain = Future<void>.value();
  int _latestWriteToken = 0;

  @override
  bool get _defaultValue => defaultShowKeyboardToolbar(defaultTargetPlatform);

  @override
  bool? _tryLoadSync(SettingsService settings) => settings.isPreloaded
      ? settings.peekBool(
          SettingKeys.showKeyboardToolbar,
          defaultValue: _defaultValue,
        )
      : null;

  @override
  Future<bool> _loadValue(SettingsService settings) => settings.getBool(
    SettingKeys.showKeyboardToolbar,
    defaultValue: _defaultValue,
  );

  /// Persists whether the terminal extended keyboard toolbar should be shown.
  Future<void> setVisible({required bool visible}) async {
    _setPersistedState(visible);
    final writeToken = ++_latestWriteToken;
    final nextWrite = _writeChain.catchError((Object _) {}).then((_) async {
      if (_isDisposed || writeToken != _latestWriteToken) {
        return;
      }
      await _settingsService.setBool(
        SettingKeys.showKeyboardToolbar,
        value: visible,
      );
    });
    _writeChain = nextWrite;
    await nextWrite;
  }
}

/// Provider for terminal extended keyboard toolbar visibility with write
/// capability.
final showKeyboardToolbarNotifierProvider =
    NotifierProvider<ShowKeyboardToolbarNotifier, bool>(
      ShowKeyboardToolbarNotifier.new,
    );

/// Whether [platform] offers the "Enter sends message" chat setting.
///
/// Desktop only: a phone's on-screen Return key has no Shift or Alt to add a
/// line with, and Android keyboards can report it as a hardware key event.
bool supportsChatEnterSends(TargetPlatform platform) => switch (platform) {
  TargetPlatform.macOS ||
  TargetPlatform.windows ||
  TargetPlatform.linux => true,
  TargetPlatform.android ||
  TargetPlatform.iOS ||
  TargetPlatform.fuchsia => false,
};

/// Provider for sending a native chat message with a plain Enter.
final chatEnterSendsNotifierProvider = _booleanSettingsProvider(
  SettingKeys.chatEnterSends,
  defaultValue: false,
);

/// Provider for automatically reconnecting open hosts when the app comes back.
final autoReconnectOpenHostsNotifierProvider = _booleanSettingsProvider(
  SettingKeys.autoReconnectOpenHosts,
  defaultValue: true,
);

/// Provider for grouping Home's Hosts tab by project.
final homeGroupsByProjectNotifierProvider = _booleanSettingsProvider(
  SettingKeys.homeGroupsByProject,
  defaultValue: false,
);

/// Notifier for a set of names saved as a JSON array.
class NameSetSettingsNotifier extends _AsyncSettingsNotifier<Set<String>> {
  /// Creates a notifier for the names saved under [_key].
  NameSetSettingsNotifier(this._key);

  final String _key;

  @override
  Set<String> get _defaultValue => const {};

  @override
  Set<String>? _tryLoadSync(SettingsService settings) =>
      settings.isPreloaded ? _decode(settings.peekString(_key)) : null;

  @override
  Future<Set<String>> _loadValue(SettingsService settings) async =>
      _decode(await settings.getString(_key));

  static Set<String> _decode(String? value) {
    if (value == null) return const {};
    try {
      final names = jsonDecode(value);
      return names is List ? names.whereType<String>().toSet() : const {};
    } on FormatException {
      return const {};
    }
  }

  /// Adds [name], or removes it when it is already in the set.
  Future<void> toggle(String name) async {
    // Changing the set before it loads would drop the saved names.
    await initializedValue();
    if (_isDisposed) return;
    final names = {...state};
    if (!names.remove(name)) names.add(name);
    _setPersistedState(names);
    if (names.isEmpty) {
      await _settingsService.delete(_key);
    } else {
      await _settingsService.setString(_key, jsonEncode([...names]));
    }
  }
}

/// Provider for the projects pinned in Home's project view.
final homePinnedProjectsNotifierProvider =
    NotifierProvider<NameSetSettingsNotifier, Set<String>>(
      () => NameSetSettingsNotifier(SettingKeys.homePinnedProjects),
    );

/// Provider for the projects collapsed in Home's project view.
final homeCollapsedProjectsNotifierProvider =
    NotifierProvider<NameSetSettingsNotifier, Set<String>>(
      () => NameSetSettingsNotifier(SettingKeys.homeCollapsedProjects),
    );

/// User preference for covering the app window in the OS app switcher.
enum AppSwitcherPrivacyCoverPreference {
  /// Follow app lock: enabled while app lock is configured, disabled otherwise.
  automatic,

  /// Always hide the app in the app switcher.
  enabled,

  /// Never hide the app in the app switcher.
  disabled;

  /// Parses the persisted setting value.
  static AppSwitcherPrivacyCoverPreference fromStorageValue(String? raw) =>
      switch (raw) {
        'true' => AppSwitcherPrivacyCoverPreference.enabled,
        'false' => AppSwitcherPrivacyCoverPreference.disabled,
        _ => AppSwitcherPrivacyCoverPreference.automatic,
      };
}

/// Notifier for the app-switcher privacy cover preference.
class AppSwitcherPrivacyCoverNotifier
    extends _AsyncSettingsNotifier<AppSwitcherPrivacyCoverPreference> {
  @override
  AppSwitcherPrivacyCoverPreference get _defaultValue =>
      AppSwitcherPrivacyCoverPreference.automatic;

  @override
  AppSwitcherPrivacyCoverPreference? _tryLoadSync(SettingsService settings) =>
      settings.isPreloaded
      ? AppSwitcherPrivacyCoverPreference.fromStorageValue(
          settings.peekString(SettingKeys.appSwitcherPrivacyCover),
        )
      : null;

  @override
  Future<AppSwitcherPrivacyCoverPreference> _loadValue(
    SettingsService settings,
  ) async => AppSwitcherPrivacyCoverPreference.fromStorageValue(
    await settings.getString(SettingKeys.appSwitcherPrivacyCover),
  );

  /// Explicitly enables or disables the app-switcher privacy cover.
  Future<void> setEnabled({required bool enabled}) async {
    await _settingsService.setBool(
      SettingKeys.appSwitcherPrivacyCover,
      value: enabled,
    );
    _setPersistedState(
      enabled
          ? AppSwitcherPrivacyCoverPreference.enabled
          : AppSwitcherPrivacyCoverPreference.disabled,
    );
  }
}

/// Provider for the app-switcher privacy cover preference.
final appSwitcherPrivacyCoverNotifierProvider =
    NotifierProvider<
      AppSwitcherPrivacyCoverNotifier,
      AppSwitcherPrivacyCoverPreference
    >(AppSwitcherPrivacyCoverNotifier.new);
