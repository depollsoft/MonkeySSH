import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../models/monetization.dart';

/// An authenticated group replied, but has no current source of Pro.
class NoNearbyPro implements Exception {
  /// A local purchase or a more recent reply is required.
  const NoNearbyPro();
}

/// Optional protocol extension. An unpaired reader only accepts grants after
/// the corresponding preview receipt. It never publishes its own purchases.
typedef NearbyProExchange = ({
  Future<NearbyProSources> Function() read,
  Future<void> Function(NearbyProSources) receive,
  bool Function() allowed,
});

typedef _Source = ({int revision, int until});

/// Versioned sightings of direct purchases in one trusted sync group.
///
/// Only the original writer advances its revision. A relay can shorten the
/// remaining time but can never restart the month. Zero is a withdrawal.
/// Keep the revision after expiry so stale devices cannot resurrect a source.
class NearbyProSources {
  /// Empty while sampling an unpaired group.
  NearbyProSources();

  /// Restore absolute local deadlines, scoped to the encrypted enrollment.
  factory NearbyProSources.restore(
    Map<String, dynamic> data,
    String enrollment,
  ) {
    if (data
        case {
          'group': final String group,
          'clock': final int clock,
          'sources': final Map<String, dynamic> sources,
        }
        when group == _group(enrollment)) {
      return NearbyProSources()
        .._clock = clock
        .._savedClock = clock
        .._decode(sources, null);
    }
    throw const FormatException('Invalid local Pro state');
  }

  /// Translate relative lifetimes once, before waiting for a library receipt.
  factory NearbyProSources.fromWire(
    Map<String, dynamic> data,
    DateTime start,
  ) => NearbyProSources()
    ..observe(start)
    .._decode(data, start.millisecondsSinceEpoch);

  static const _month = Duration(days: 30);
  static const _limit = 128;
  static final _writerId = RegExp(
    r'^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$',
  );
  static String _group(String enrollment) =>
      sha256.convert(utf8.encode(enrollment)).toString();

  final _sources = <String, _Source>{};
  int _clock = 0;
  int _savedClock = 0;
  bool _changed = false;

  /// Persist every revision and withdrawal. During a burst of unchanged
  /// exchanges, checkpoint the clock at most once a minute.
  bool get needsSave =>
      _changed ||
      _clock - _savedClock >= const Duration(minutes: 1).inMilliseconds;

  /// A paused member can still invalidate another preview's stale sources.
  NearbyProSources get withdrawals => NearbyProSources()
    .._sources.addEntries(_sources.entries.where((e) => e.value.until == 0));

  void _decode(Map<String, dynamic> data, int? start) {
    if (data.length > _limit) throw const FormatException('Too many sources');
    for (final MapEntry(:key, :value) in data.entries) {
      if (value case [final int revision, final int time]
          when _writerId.hasMatch(key) &&
              revision > 0 &&
              revision <= 0x1fffffffffffff &&
              time >= 0 &&
              time <=
                  (start == null ? 8640000000000000 : _month.inMilliseconds)) {
        _sources[key] = (
          revision: revision,
          until: time == 0 ? 0 : (start ?? 0) + time,
        );
      } else {
        throw const FormatException('Invalid Pro source');
      }
    }
  }

  /// A backward clock jump invalidates outstanding leases until renewed.
  void observe(DateTime now) {
    final ms = now.millisecondsSinceEpoch;
    if (ms < _clock) {
      _changed = true;
      _sources.updateAll((_, source) => (revision: source.revision, until: 0));
    }
    _clock = ms;
  }

  /// Record a store check independently of the transaction's original date.
  /// A cold start or debug unlock alone is never a new sighting.
  void publish(String writer, MonetizationState state, {bool leaving = false}) {
    final previous = _sources[writer];
    final withdrawn =
        leaving ||
        state.storeWithdrawn ||
        (state.billingAvailability != MonetizationBillingAvailability.unknown &&
            state.activeProductId == null);
    final verified = state.storeVerifiedAt;
    if (!withdrawn && verified == null) return;
    // A verified lifetime purchase cannot lapse. Its owner still has to be
    // present at least once a month, just like a subscription source.
    final until = withdrawn
        ? 0
        : state.storeVerifiedLifetime
        ? _clock + _month.inMilliseconds
        : verified!.add(_month).millisecondsSinceEpoch;
    if (until == (previous?.until ?? 0) ||
        until > _clock + _month.inMilliseconds) {
      return;
    }
    if (previous == null && _sources.length >= _limit) {
      throw const FormatException('Too many sources');
    }
    _changed = true;
    _sources[writer] = (revision: (previous?.revision ?? 0) + 1, until: until);
  }

  /// Merge independent sources, ignoring all claims about our own purchase.
  void merge(NearbyProSources peer, {String? writer}) {
    final reserve = writer != null && !_sources.containsKey(writer) ? 1 : 0;
    for (final MapEntry(:key, value: incoming) in peer._sources.entries) {
      if (key == writer) continue;
      final local = _sources[key];
      if (local == null && _sources.length >= _limit - reserve) {
        throw const FormatException('Too many sources');
      }
      if (local == null ||
          incoming.revision > local.revision ||
          (incoming.revision == local.revision &&
              incoming.until < local.until)) {
        _changed = true;
        _sources[key] = incoming;
      }
    }
  }

  /// Local store access has its own lifetime and never depends on this map.
  DateTime? sharedUntil({String? writer}) {
    var latest = _clock;
    for (final MapEntry(:key, :value) in _sources.entries) {
      if (key != writer && value.until > latest) latest = value.until;
    }
    return latest == _clock
        ? null
        : DateTime.fromMillisecondsSinceEpoch(latest);
  }

  /// No product, receipt, account information or wall clock crosses the wire.
  Map<String, dynamic> toWire(DateTime now) {
    observe(now);
    return {
      for (final MapEntry(:key, :value) in _sources.entries)
        key: [
          value.revision,
          (value.until - _clock).clamp(0, _month.inMilliseconds),
        ],
    };
  }

  /// Device-only state, encrypted alongside the enrollment by the repository.
  Map<String, dynamic> save(String enrollment) => {
    'group': _group(enrollment),
    'clock': _clock,
    'sources': {
      for (final MapEntry(:key, :value) in _sources.entries)
        key: [value.revision, value.until],
    },
  };
}
