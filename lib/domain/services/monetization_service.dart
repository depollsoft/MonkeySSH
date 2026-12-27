import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:in_app_purchase/in_app_purchase.dart';
import 'package:in_app_purchase_android/billing_client_wrappers.dart';
import 'package:in_app_purchase_android/in_app_purchase_android.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';
import 'package:in_app_purchase_storekit/store_kit_2_wrappers.dart';
import 'package:in_app_purchase_storekit/store_kit_wrappers.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../models/app_distribution.dart';
import '../models/monetization.dart';
import 'diagnostics_log_service.dart';
import 'settings_service.dart';

const _lifetimeAlreadyActiveMessage =
    'MonkeySSH Pro Lifetime is already active. Manage your subscription in the '
    'store if you need to cancel a monthly or annual renewal.';
const _noActiveStorePurchaseMessage =
    'No active MonkeySSH Pro purchase could be restored.';
const _pendingPlayPurchaseMessage =
    'Your Google Play payment is still pending. MonkeySSH Pro unlocks once '
    'it completes.';
const _actionInProgressMessage =
    'Another purchase or restore is already in progress.';
const _purchaseLaunchFailedMessage = 'Could not start the purchase flow.';
const _purchaseTimeoutMessage =
    'The purchase is taking longer than expected. If it completed, try '
    'restoring purchases.';
const _unreconciledPurchaseMessage =
    'A previous purchase for this subscription is still pending. Restore '
    'purchases to check its status before switching plans.';
const _restoreFailedMessage = 'Could not restore purchases. Try again.';
const _playCheckFailedMessage = 'Could not check Google Play purchases.';
const _catalogFailedMessage = 'Could not load purchase options. Try again.';

// StoreKit may deliver the same reconciliation in multiple batches. Capture
// this object when each update arrives so queued work belongs to that pass.
class _AppleEntitlementCheck {
  bool observedTransaction = false;
  bool verifiedLifetime = false;
}

/// One purchase or Apple restore that the user is waiting for.
///
/// Work that outlives its attempt holds the instance, so it can tell that
/// another attempt has replaced it and must be left alone.
class _StoreAttempt {
  _StoreAttempt.purchase({
    required String this.productId,
    required this.offerId,
  });

  _StoreAttempt.restore() : productId = null, offerId = null;

  /// The product being bought, or null for a restore, which takes any.
  final String? productId;

  /// The offer being bought, or null for a restore.
  final String? offerId;

  final result = Completer<MonetizationActionResult>();

  /// Whether the platform call returned successfully.
  bool storeCallCompleted = false;

  /// Whether the platform call failed or returned false without starting.
  bool launchFailed = false;

  /// Whether the store reported anything about this attempt.
  bool observedUpdate = false;

  /// Whether a purchased or restored transaction arrived for this attempt.
  bool observedTransaction = false;

  bool get isRestore => productId == null;

  bool accepts(PurchaseDetails purchase) =>
      productId == null || productId == purchase.productID;
}

/// Coordinates local premium state and mobile store purchase flows.
class MonetizationService {
  /// Creates a new [MonetizationService].
  MonetizationService(
    this._settings, {
    InAppPurchase? inAppPurchase,
    InAppPurchaseAndroidPlatformAddition? androidPlatformAddition,
    bool? allowDebugUnlock,
    Duration purchaseTimeout = const Duration(seconds: 60),
    Duration restoreTimeout = const Duration(seconds: 45),
    Duration restoreEmptyResultGracePeriod = const Duration(seconds: 2),
    Duration catalogTimeout = const Duration(seconds: 30),
    Future<String> Function()? packageNameLoader,
    DiagnosticsLogger? diagnostics,
  }) : _purchaseOverride = inAppPurchase,
       _androidPlatformAddition = androidPlatformAddition,
       _allowDebugUnlock = allowDebugUnlock ?? kDebugMode,
       _purchaseTimeout = purchaseTimeout,
       _restoreTimeout = restoreTimeout,
       _restoreEmptyResultGracePeriod = restoreEmptyResultGracePeriod,
       _catalogTimeout = catalogTimeout,
       _packageNameLoader = packageNameLoader ?? _loadPackageName,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance;

  final SettingsService _settings;
  final InAppPurchase? _purchaseOverride;
  // Do not initialize a store adapter on a direct download.
  late final InAppPurchase _inAppPurchase =
      _purchaseOverride ?? InAppPurchase.instance;
  final InAppPurchaseAndroidPlatformAddition? _androidPlatformAddition;
  final bool _allowDebugUnlock;
  final Duration _purchaseTimeout;
  final Duration _restoreTimeout;
  // Grace period to wait after an Apple restore finishes before concluding
  // that there was nothing to restore. StoreKit delivers restored
  // transactions through the purchase stream on a channel separate from the
  // `restorePurchases` reply, so this absorbs that cross-channel delivery lag
  // instead of blocking on the full [_restoreTimeout].
  final Duration _restoreEmptyResultGracePeriod;
  final Duration _catalogTimeout;
  final Future<String> Function() _packageNameLoader;
  final DiagnosticsLogger _diagnostics;
  Timer? _restoreEmptyResultTimer;
  Timer? _nearbyExpiry;
  DateTime? _nearbyUntil;

  /// Refresh group access without changing the local store or debug state.
  void setNearbyProUntil(DateTime? until) {
    if (_disposed) return;
    final remaining = until?.difference(DateTime.now());
    final active = remaining != null && remaining > Duration.zero;
    if (active && _nearbyUntil == until && _nearbyExpiry?.isActive == true) {
      return;
    }
    _nearbyExpiry?.cancel();
    _nearbyUntil = active ? until : null;
    if (active) {
      _nearbyExpiry = Timer(remaining, () => setNearbyProUntil(null));
    }
    if (_state.nearbyPro != active) _emit(_state.copyWith(nearbyPro: active));
  }

  final _controller = StreamController<MonetizationState>.broadcast();
  final _purchaseOptionsByOfferId = <String, _MonetizationPurchaseOption>{};

  StreamSubscription<List<PurchaseDetails>>? _purchaseSubscription;
  _StoreAttempt? _pendingAttempt;
  // Timed-out purchase attempts keyed by product ID that have not yet been
  // reconciled by a terminal store update or an explicit Play query. Google
  // Play sells multiple plans under one product ID without identifying the
  // plan on [PurchaseDetails], so keeping the timed-out attempt preserves its
  // offer attribution for late transactions and prevents ambiguous retries for
  // a different plan on the same product until reconciled.
  final _timedOutAttemptsByProductId = <String, _StoreAttempt>{};
  String? _activePurchaseId;
  // Android restores query Google Play directly instead of waiting for the
  // purchase stream, so they need no [_StoreAttempt].
  bool _androidRestoreInFlight = false;
  // Ends every store call that is still running, for [dispose].
  final _abandonStoreCalls = <void Function()>{};
  bool _disposed = false;
  // Whether the last catalog query reached the store and returned products.
  // Apple reconciliation only revokes a cached unlock after such an answer
  // from a query made for that pass.
  bool _storeReachable = false;
  Future<void>? _appleReconciliation;
  _AppleEntitlementCheck? _appleCheck;
  Future<void>? _initializationFuture;
  // Serializes entitlement clears and per-purchase handlers so a batch of restore
  // updates (e.g. an old subscription transaction + a redeemed lifetime
  // transaction delivered together by StoreKit) is processed in order.
  // Without this, multiple `_handleSuccessfulPurchase` calls race and
  // the last finisher overwrites `activeProductId`/`activeOfferId`,
  // which can demote a freshly redeemed lifetime back to a stale
  // subscription label.
  Future<void> _purchaseHandlerChain = Future<void>.value();
  bool _initialized = false;
  MonetizationState _state = MonetizationState.initial(
    debugUnlockAvailable: kDebugMode,
  );

  /// Current monetization state.
  MonetizationState get currentState => _state;

  /// Stream of monetization state updates.
  Stream<MonetizationState> get states async* {
    yield _state;
    yield* _controller.stream;
  }

  bool get _storeActionInProgress =>
      _pendingAttempt != null || _androidRestoreInFlight;

  /// Runs [call], throwing a [TimeoutException] when it has not answered within
  /// [limit] or when the service is disposed first. The platform call itself
  /// cannot be cancelled; whatever it answers later is dropped.
  Future<T> _withinLimit<T>(Future<T> Function() call, Duration limit) async {
    if (_disposed) {
      throw TimeoutException('Store service disposed');
    }
    final expired = Completer<T>();
    void abandon() {
      if (!expired.isCompleted) {
        expired.completeError(TimeoutException('Store did not answer', limit));
      }
    }

    final timer = Timer(limit, abandon);
    _abandonStoreCalls.add(abandon);
    try {
      return await Future.any([Future.sync(call), expired.future]);
    } finally {
      timer.cancel();
      _abandonStoreCalls.remove(abandon);
    }
  }

  /// Initializes cached state and starts listening for store purchase updates.
  Future<void> initialize() {
    if (_initialized) {
      return Future.value();
    }
    final initializationFuture = _initializationFuture;
    if (initializationFuture != null) {
      return initializationFuture;
    }
    final future = _initializeInternal();
    _initializationFuture = future;
    return future;
  }

  Future<void> _initializeInternal() async {
    try {
      if (_supportsStoreBilling) {
        _purchaseSubscription ??= _inAppPurchase.purchaseStream.listen(
          _handlePurchaseUpdates,
          onError: (Object error, StackTrace stackTrace) {
            if (kDebugMode) {
              debugPrint('Purchase stream error: $error\n$stackTrace');
            }
            _emit(
              _state.copyWith(
                isLoading: false,
                lastError: 'Could not update purchase status. Try again.',
              ),
            );
          },
        );
      }
      final cachedProUnlocked =
          _supportsStoreBilling &&
          await _settings.getBool(SettingKeys.monetizationProUnlocked);
      var debugUnlocked = false;
      if (_allowDebugUnlock) {
        debugUnlocked = await _settings.getBool(
          SettingKeys.monetizationDebugUnlocked,
        );
      }
      final updatedAt = _parseCachedDate(
        await _settings.getString(SettingKeys.monetizationEntitlementUpdatedAt),
      );
      final activeProductId = await _settings.getString(
        SettingKeys.monetizationActiveProductId,
      );
      final activeOfferId = await _settings.getString(
        SettingKeys.monetizationActiveOfferId,
      );

      _emit(
        _state.copyWith(
          billingAvailability: _supportsStoreBilling
              ? MonetizationBillingAvailability.unknown
              : MonetizationBillingAvailability.unsupported,
          entitlements: cachedProUnlocked || debugUnlocked
              ? const MonetizationEntitlements.pro()
              : const MonetizationEntitlements.free(),
          debugUnlockAvailable: _allowDebugUnlock,
          debugUnlocked: debugUnlocked,
          activeProductId: cachedProUnlocked ? activeProductId : null,
          activeOfferId: cachedProUnlocked ? activeOfferId : null,
          entitlementUpdatedAt: updatedAt,
        ),
      );

      if (_supportsStoreBilling) {
        await _refreshCatalogInternal();
        if (defaultTargetPlatform == TargetPlatform.android &&
            cachedProUnlocked) {
          await _reconcileAndroidStoreEntitlement();
        }
      }
      _initialized = true;
      if (cachedProUnlocked) {
        unawaited(_startAppleReconciliation());
      }
    } finally {
      _initializationFuture = null;
    }
  }

  /// Re-checks Apple entitlements and enrolled Play purchases on resume.
  Future<void> refreshStoreEntitlement() async {
    if (defaultTargetPlatform == TargetPlatform.android) {
      // Recheck enrolled sources on resume too. A long-running phone
      // shouldn't have to restart to renew or withdraw a shared purchase.
      await initialize();
      if (!_storeActionInProgress &&
          await _settings.getString(SettingKeys.nearbySyncKey) != null) {
        await _reconcileAndroidStoreEntitlement();
      }
      return;
    }
    if (!_isApplePlatform) return;
    await initialize();
    // A paired device may regain its subscription after a previous empty
    // query cleared the local cache. Keep checking it on resume.
    if (!await _settings.getBool(SettingKeys.monetizationProUnlocked) &&
        await _settings.getString(SettingKeys.nearbySyncKey) == null) {
      return;
    }
    await _startAppleReconciliation(queryStore: true);
  }

  bool get _isApplePlatform =>
      defaultTargetPlatform == TargetPlatform.iOS ||
      (defaultTargetPlatform == TargetPlatform.macOS && !isDirectMac);

  /// Starts a reconciliation pass, first querying the catalog when
  /// [queryStore] is set; startup passes reuse the query initialization just
  /// made.
  Future<void> _startAppleReconciliation({bool queryStore = false}) {
    if (!_isApplePlatform) {
      return Future.value();
    }
    return _appleReconciliation ??= _reconcileAppleStoreEntitlement(
      queryStore: queryStore,
    ).whenComplete(() => _appleReconciliation = null);
  }

  /// Revokes a cached Apple subscription that StoreKit no longer lists.
  ///
  /// StoreKit 2 restores by replaying `Transaction.currentEntitlements`
  /// (verified, unexpired and unrevoked transactions) through the purchase
  /// stream, so an entitlement that arrives keeps or refreshes the unlock.
  /// Offline grace: the cached unlock is revoked only after verified absence,
  /// meaning this pass's catalog query reached the store, the restore call
  /// succeeded, and no entitlement arrived within the empty-result grace
  /// period. StoreKit answers the restore from its local cache, so a query
  /// that succeeded in an earlier pass does not show the store is reachable
  /// now. An unreachable store, a failed or timed-out restore, or a user
  /// purchase or restore in progress keeps it unlocked. A lifetime unlock is
  /// preserved, as in an explicit restore.
  Future<void> _reconcileAppleStoreEntitlement({
    required bool queryStore,
  }) async {
    if (queryStore) {
      await _refreshCatalogInternal();
    }
    if (!_storeReachable || _storeActionInProgress) {
      return;
    }
    final check = _appleCheck = _AppleEntitlementCheck();
    try {
      try {
        await _withinLimit(_inAppPurchase.restorePurchases, _restoreTimeout);
      } on Exception {
        _diagnostics.warning('billing', 'entitlement_check_failed');
        return;
      }
      await Future<void>.delayed(_restoreEmptyResultGracePeriod);
      await _enqueuePurchaseHandler(() async {
        if (check.observedTransaction || _storeActionInProgress) return;
        await _clearCachedStoreEntitlement(preserveLifetime: true);
      });
    } finally {
      _appleCheck = null;
    }
  }

  /// Refreshes store product metadata.
  Future<void> refreshCatalog() async {
    await initialize();
    await _refreshCatalogInternal();
  }

  Future<void> _refreshCatalogInternal() async {
    if (!_supportsStoreBilling) {
      return;
    }

    _emit(_state.copyWith(isLoading: true, lastError: null));
    _storeReachable = false;
    try {
      await _loadCatalog();
    } on Object catch (error) {
      _diagnostics.warning('billing', 'catalog_load_failed');
      _emit(
        _state.copyWith(
          isLoading: _storeActionInProgress,
          lastError: _catalogFailedMessage,
        ),
      );
      if (error is! Exception) {
        rethrow;
      }
    }
  }

  Future<void> _loadCatalog() async {
    final isAvailable = await _withinLimit(
      _inAppPurchase.isAvailable,
      _catalogTimeout,
    );
    if (!isAvailable) {
      _purchaseOptionsByOfferId.clear();
      _emit(
        _state.copyWith(
          isLoading: _storeActionInProgress,
          billingAvailability: MonetizationBillingAvailability.unavailable,
          offers: const [],
          lastError: null,
        ),
      );
      return;
    }

    final requestedProductIds = await _productIdsForCurrentStorefront();
    final response = await _withinLimit(
      () => _inAppPurchase.queryProductDetails(requestedProductIds),
      _catalogTimeout,
    );
    _storeReachable =
        response.error == null && response.productDetails.isNotEmpty;
    final catalog = _buildMonetizationCatalog(response.productDetails);
    _purchaseOptionsByOfferId
      ..clear()
      ..addAll(catalog.purchaseOptionsByOfferId);
    _logCatalogLoaded(
      requestedProductIds: requestedProductIds,
      response: response,
      offers: catalog.offers,
    );

    _emit(
      _state.copyWith(
        isLoading: _storeActionInProgress,
        billingAvailability: MonetizationBillingAvailability.available,
        offers: catalog.offers,
        lastError: response.error == null ? null : _catalogFailedMessage,
      ),
    );
  }

  /// Records a safe, primitive breadcrumb describing which store products the
  /// current storefront actually returned.
  ///
  /// This deliberately logs only counts and booleans (never product IDs,
  /// prices, or any user content) so a diagnostics export can reveal cases
  /// where the store omits an expected plan — for example an App Store
  /// subscription that is not in a returnable state, which surfaces in the app
  /// as a paywall that is missing its monthly or annual option.
  void _logCatalogLoaded({
    required Set<String> requestedProductIds,
    required ProductDetailsResponse response,
    required List<MonetizationOffer> offers,
  }) {
    final billingPeriods = offers.map((offer) => offer.billingPeriod).toSet();
    _diagnostics.info(
      'monetization',
      'catalog_loaded',
      fields: {
        'platform': defaultTargetPlatform.name,
        'requestedCount': requestedProductIds.length,
        'loadedProductCount': response.productDetails.length,
        'offerCount': offers.length,
        'notFoundCount': response.notFoundIDs.length,
        'hasError': response.error != null,
        'monthlyLoaded': billingPeriods.contains(
          MonetizationBillingPeriod.monthly,
        ),
        'annualLoaded': billingPeriods.contains(
          MonetizationBillingPeriod.annual,
        ),
      },
    );
  }

  Future<Set<String>> _productIdsForCurrentStorefront() async {
    final packageName = switch (defaultTargetPlatform) {
      TargetPlatform.iOS || TargetPlatform.macOS => await _packageNameLoader(),
      _ => null,
    };
    return MonetizationProductIds.forPlatform(
      defaultTargetPlatform,
      packageName: packageName,
    );
  }

  /// Whether [feature] is currently unlocked.
  Future<bool> canUseFeature(MonetizationFeature feature) async {
    await initialize();
    return _state.allowsFeature(feature);
  }

  /// Starts a purchase flow for the selected MonkeySSH Pro offer.
  Future<MonetizationActionResult> purchaseOffer(String offerId) async {
    await initialize();
    if (!_supportsStoreBilling) {
      return const MonetizationActionResult.failure(
        'Purchases are only available through the App Store and Google Play.',
      );
    }
    if (_state.isLifetimeUnlocked) {
      return const MonetizationActionResult.failure(
        _lifetimeAlreadyActiveMessage,
      );
    }
    await _tryRecoverStaleAndroidPurchaseAttempt();
    if (_state.isLifetimeUnlocked) {
      return const MonetizationActionResult.failure(
        _lifetimeAlreadyActiveMessage,
      );
    }
    if (_storeActionInProgress) {
      return const MonetizationActionResult.failure(_actionInProgressMessage);
    }
    var purchaseOption = _purchaseOptionsByOfferId[offerId];
    if (purchaseOption == null) {
      await refreshCatalog();
      if (_storeActionInProgress) {
        return const MonetizationActionResult.failure(_actionInProgressMessage);
      }
      purchaseOption = _purchaseOptionsByOfferId[offerId];
    }
    if (purchaseOption == null) {
      return const MonetizationActionResult.failure(
        'The subscription is not currently available.',
      );
    }
    final timedOutAttempt =
        _timedOutAttemptsByProductId[purchaseOption.productDetails.id];
    if (timedOutAttempt != null && timedOutAttempt.offerId != offerId) {
      return const MonetizationActionResult.failure(
        _unreconciledPurchaseMessage,
      );
    }

    final attempt = _StoreAttempt.purchase(
      productId: purchaseOption.productDetails.id,
      offerId: offerId,
    );
    _pendingAttempt = attempt;
    _emit(_state.copyWith(isLoading: true, lastError: null));
    final purchaseParam = switch (purchaseOption) {
      _MonetizationPurchaseOption(
        productDetails: final GooglePlayProductDetails productDetails,
        offerToken: final offerToken?,
      ) =>
        GooglePlayPurchaseParam(
          productDetails: productDetails,
          offerToken: offerToken,
        ),
      _MonetizationPurchaseOption(productDetails: final productDetails) =>
        PurchaseParam(productDetails: productDetails),
    };
    unawaited(_launchPurchase(attempt, purchaseParam));
    // The deadline starts before the platform call: StoreKit 2 answers it only
    // once the payment sheet closes, and it may never answer.
    try {
      return await _withinLimit(() => attempt.result.future, _purchaseTimeout);
    } on TimeoutException {
      const result = MonetizationActionResult.failure(_purchaseTimeoutMessage);
      if (_releaseAttempt(attempt)) {
        if (!attempt.launchFailed &&
            !attempt.observedTransaction &&
            attempt.productId != null) {
          _timedOutAttemptsByProductId[attempt.productId!] = attempt;
        }
        attempt.result.complete(result);
      }
      return result;
    }
  }

  Future<void> _launchPurchase(
    _StoreAttempt attempt,
    PurchaseParam purchaseParam,
  ) async {
    var started = false;
    try {
      started = await _inAppPurchase.buyNonConsumable(
        purchaseParam: purchaseParam,
      );
    } on Exception {
      _diagnostics.warning('billing', 'purchase_launch_failed');
    } on Object catch (error, stackTrace) {
      attempt.launchFailed = true;
      _clearTimedOutAttempt(attempt);
      // Release the attempt, then let the programming error reach the caller.
      if (_releaseAttempt(attempt, lastError: _purchaseLaunchFailedMessage)) {
        attempt.result.completeError(error, stackTrace);
      }
      return;
    }
    if (started) {
      attempt.storeCallCompleted = true;
    } else if (!attempt.observedTransaction) {
      attempt.launchFailed = true;
      _clearTimedOutAttempt(attempt);
      _resolveAttempt(
        attempt,
        const MonetizationActionResult.failure(_purchaseLaunchFailedMessage),
        lastError: _purchaseLaunchFailedMessage,
      );
    }
  }

  void _clearTimedOutAttempt(_StoreAttempt attempt) {
    final productId = attempt.productId;
    if (productId != null &&
        identical(_timedOutAttemptsByProductId[productId], attempt)) {
      _timedOutAttemptsByProductId.remove(productId);
    }
  }

  /// Restores previous purchases from the store.
  Future<MonetizationActionResult> restorePurchases() async {
    await initialize();
    if (!_supportsStoreBilling) {
      return const MonetizationActionResult.failure(
        'Restoring purchases is only available through the App Store and Google Play.',
      );
    }
    if (_state.isLifetimeUnlocked) {
      return const MonetizationActionResult.success(
        'MonkeySSH Pro Lifetime is already active.',
      );
    }
    await _tryRecoverStaleAndroidPurchaseAttempt();
    if (_storeActionInProgress) {
      return const MonetizationActionResult.failure(_actionInProgressMessage);
    }
    if (defaultTargetPlatform == TargetPlatform.android) {
      return _restoreAndroidPurchases();
    }

    final attempt = _StoreAttempt.restore();
    _pendingAttempt = attempt;
    _emit(_state.copyWith(isLoading: true, lastError: null));
    unawaited(_launchAppleRestore(attempt));
    try {
      return await _withinLimit(() => attempt.result.future, _restoreTimeout);
    } on TimeoutException {
      return _finishTimedOutRestore(attempt);
    }
  }

  Future<void> _launchAppleRestore(_StoreAttempt attempt) async {
    try {
      await _inAppPurchase.restorePurchases();
    } on Object catch (error, stackTrace) {
      if (kDebugMode) {
        debugPrint('restorePurchases failed: $error\n$stackTrace');
      }
      _diagnostics.warning('billing', 'restore_failed');
      _failRestore(attempt);
      return;
    }
    attempt.storeCallCompleted = true;

    // StoreKit has finished the restore/sync by the time the call above
    // completes. A real subscription restore delivers its transaction through
    // the purchase stream (which resolves [attempt]). When there is nothing
    // to restore, StoreKit1 emits an empty purchase list and StoreKit2 emits
    // nothing at all, so give any in-flight stream event a brief moment to be
    // processed and then finalize as "nothing to restore" instead of blocking
    // on the full restore timeout.
    _scheduleEmptyRestoreFinalization(attempt);
  }

  Future<MonetizationActionResult> _finishTimedOutRestore(
    _StoreAttempt attempt,
  ) async {
    if (_disposed ||
        (!attempt.storeCallCompleted && !attempt.observedTransaction)) {
      // The store never answered, which says nothing about what it holds, so
      // the cached entitlement stays.
      _diagnostics.warning('billing', 'restore_timed_out');
      _failRestore(attempt);
      return attempt.result.future;
    }
    // Both waits go through the purchase handler queue. Bound them, so that a
    // handler that hangs cannot keep the restore waiting.
    await _finishRestoreWithoutPurchases(attempt)
        .timeout(_restoreEmptyResultGracePeriod, onTimeout: () {});
    if (identical(_pendingAttempt, attempt) && attempt.observedTransaction) {
      // A restored transaction arrived just before the deadline and its
      // handler is still applying the entitlement. Let it resolve the
      // restore instead of reporting "no purchase" for a device that is
      // about to become Pro; only give up if the handler itself hangs.
      await _purchaseHandlerChain.timeout(
        _restoreEmptyResultGracePeriod,
        onTimeout: () {},
      );
    }
    _resolveAttempt(
      attempt,
      const MonetizationActionResult.failure(_noActiveStorePurchaseMessage),
    );
    return attempt.result.future;
  }

  void _failRestore(_StoreAttempt attempt) => _resolveAttempt(
    attempt,
    const MonetizationActionResult.failure(_restoreFailedMessage),
    lastError: _restoreFailedMessage,
  );

  void _scheduleEmptyRestoreFinalization(_StoreAttempt attempt) {
    if (!identical(_pendingAttempt, attempt)) {
      return;
    }
    _restoreEmptyResultTimer?.cancel();
    _restoreEmptyResultTimer = Timer(_restoreEmptyResultGracePeriod, () {
      _restoreEmptyResultTimer = null;
      unawaited(_finishRestoreWithoutPurchases(attempt));
    });
  }

  /// Resolves a pending Apple restore that produced no restorable purchases.
  ///
  /// Clears any stale cached subscription entitlement (preserving a lifetime
  /// unlock) and completes the pending action with the no-purchase message.
  /// No-ops if a purchase update was already observed so the normal
  /// purchase-handling path can resolve the restore instead.
  Future<void> _finishRestoreWithoutPurchases(_StoreAttempt? attempt) async {
    bool isWaitingForPurchases() =>
        attempt != null &&
        attempt.isRestore &&
        identical(_pendingAttempt, attempt) &&
        !attempt.observedTransaction;

    if (attempt == null || !isWaitingForPurchases()) {
      return;
    }
    await _enqueuePurchaseHandler(() async {
      if (!isWaitingForPurchases()) {
        return;
      }
      try {
        await _clearCachedStoreEntitlement(preserveLifetime: true);
      } on Object {
        _diagnostics.warning('billing', 'entitlement_clear_failed');
        _failRestore(attempt);
        return;
      }
      // Transactions arriving during clearing run next in the same queue.
      if (isWaitingForPurchases()) {
        _resolveAttempt(
          attempt,
          const MonetizationActionResult.failure(_noActiveStorePurchaseMessage),
        );
      }
    });
  }

  /// Enables or disables the debug-only local unlock.
  Future<void> setDebugUnlocked({required bool unlocked}) async {
    if (!_allowDebugUnlock) {
      return;
    }
    await _settings.setBool(
      SettingKeys.monetizationDebugUnlocked,
      value: unlocked,
    );
    final hasStoreUnlock =
        _supportsStoreBilling &&
        await _settings.getBool(SettingKeys.monetizationProUnlocked);
    _emit(
      _state.copyWith(
        debugUnlocked: unlocked,
        entitlements: unlocked || hasStoreUnlock
            ? const MonetizationEntitlements.pro()
            : const MonetizationEntitlements.free(),
        entitlementUpdatedAt: DateTime.now(),
      ),
    );
  }

  /// Releases store listeners held by this service.
  Future<void> dispose() async {
    _restoreEmptyResultTimer?.cancel();
    _restoreEmptyResultTimer = null;
    _nearbyExpiry?.cancel();
    _timedOutAttemptsByProductId.clear();
    _disposed = true;
    for (final abandon in _abandonStoreCalls.toList()) {
      abandon();
    }
    await _purchaseSubscription?.cancel();
    await _controller.close();
  }

  bool get _supportsStoreBilling =>
      defaultTargetPlatform == TargetPlatform.android || _isApplePlatform;

  void _handlePurchaseUpdates(List<PurchaseDetails> purchases) {
    if (purchases.isEmpty) {
      // StoreKit1 emits an empty list when a restore finishes with no
      // transactions to restore. Resolve the pending restore right away
      // instead of waiting for the restore timeout to elapse.
      unawaited(_finishRestoreWithoutPurchases(_pendingAttempt));
      return;
    }
    for (final purchase in purchases) {
      if (!MonetizationProductIds.allKnown.contains(purchase.productID)) {
        continue;
      }
      // Claimed as the update arrives, so that a slow handler cannot resolve
      // an attempt that started after it. Null when nothing is waiting for
      // this purchase, such as a renewal or an already-owned transaction that
      // arrives during a plan switch on a shared product ID.
      final pending = _pendingAttempt;
      final attempt = _attemptForPurchase(purchase);
      attempt?.observedUpdate = true;

      switch (purchase.status) {
        case PurchaseStatus.pending:
          // Without an attempt, nothing would ever clear the loading state.
          if (attempt != null) {
            _emit(_state.copyWith(isLoading: true, lastError: null));
          }
          break;
        case PurchaseStatus.purchased:
        case PurchaseStatus.restored:
          attempt?.observedTransaction = true;
          final check = _appleCheck;
          check?.observedTransaction = true;
          final timedOutAttempt = !_isActiveTransaction(purchase)
              ? _timedOutAttemptsByProductId.remove(purchase.productID)
              : null;
          unawaited(
            _enqueuePurchaseHandler(
              () => _handleSuccessfulPurchase(
                purchase,
                attempt,
                timedOutAttempt: attempt == null ? timedOutAttempt : null,
                appleCheck: check,
              ),
            ),
          );
          break;
        case PurchaseStatus.error:
          unawaited(_completeFailedPurchase(purchase));
          if (attempt == null) {
            _timedOutAttemptsByProductId.remove(purchase.productID);
            if (pending != null) {
              break;
            }
          }
          const failureMessage = 'Purchase failed. Try again.';
          _emit(_state.copyWith(lastError: failureMessage));
          _resolveAttempt(
            attempt,
            const MonetizationActionResult.failure(failureMessage),
          );
          break;
        case PurchaseStatus.canceled:
          if (attempt == null) {
            _timedOutAttemptsByProductId.remove(purchase.productID);
          }
          _resolveAttempt(
            attempt,
            const MonetizationActionResult.cancelled('Purchase cancelled.'),
          );
          break;
      }
    }
  }

  Future<void> _enqueuePurchaseHandler(Future<void> Function() action) {
    final next = _purchaseHandlerChain.then((_) => action());
    // Swallow errors so one bad handler doesn't break the chain for
    // subsequent purchases. Errors are already surfaced via state.
    _purchaseHandlerChain = next.catchError((Object _) {});
    return next;
  }

  Future<void> _handleSuccessfulPurchase(
    PurchaseDetails purchase,
    _StoreAttempt? attempt, {
    _StoreAttempt? timedOutAttempt,
    _AppleEntitlementCheck? appleCheck,
  }) async {
    final isLifetime = MonetizationProductIds.isLifetime(purchase.productID);
    final successMessage = isLifetime
        ? (purchase.status == PurchaseStatus.restored
              ? 'Restored MonkeySSH Pro Lifetime.'
              : 'MonkeySSH Pro Lifetime activated.')
        : 'MonkeySSH Pro unlocked.';
    final result = await _applySuccessfulPurchase(
      purchase,
      successMessage: successMessage,
      attempt: attempt,
      timedOutAttempt: timedOutAttempt,
      appleCheck: appleCheck,
    );
    _resolveAttempt(attempt, result);
  }

  /// Unlocks Pro for [purchase], which belongs to [attempt] when one is given.
  ///
  /// The loading state stays on while a different attempt is still waiting.
  Future<MonetizationActionResult> _applySuccessfulPurchase(
    PurchaseDetails purchase, {
    required String successMessage,
    _StoreAttempt? attempt,
    _StoreAttempt? timedOutAttempt,
    _AppleEntitlementCheck? appleCheck,
  }) async {
    bool isStillLoading() =>
        _pendingAttempt != null && !identical(_pendingAttempt, attempt);
    try {
      if (!await _completePurchaseIfNeeded(purchase)) {
        throw StateError('Store rejected the purchase acknowledgement');
      }
      final timestamp =
          _parsePurchaseDate(purchase.transactionDate) ?? DateTime.now();
      await _settings.setBool(SettingKeys.monetizationProUnlocked, value: true);
      final isLifetime = MonetizationProductIds.isLifetime(purchase.productID);
      // Lifetime always wins: never let a (possibly older or expiring)
      // subscription transaction overwrite a lifetime entitlement that
      // is already active. StoreKit replays every historical transaction
      // through the purchase stream during a restore, so the chronological
      // order in which they arrive is not meaningful for entitlement
      // precedence.
      final currentIsLifetime = MonetizationProductIds.isLifetime(
        _state.activeProductId,
      );
      if (currentIsLifetime && !isLifetime) {
        // An individual replay cannot displace a verified lifetime purchase.
        // A fresh reconciliation can, unless it also confirmed lifetime.
        if (appleCheck?.verifiedLifetime ?? _state.storeVerifiedLifetime) {
          return MonetizationActionResult.success(successMessage);
        }
        // Keep the local lifetime purchase, but share only the subscription
        // StoreKit actually returned, with its original verification deadline.
        _emit(
          _state.copyWith(
            isLoading: isStillLoading(),
            storeVerifiedAt: DateTime.now(),
            storeVerifiedLifetime: false,
            storeWithdrawn: false,
            lastError: null,
          ),
        );
        return MonetizationActionResult.success(successMessage);
      }

      await _settings.setString(
        SettingKeys.monetizationActiveProductId,
        purchase.productID,
      );
      // For lifetime purchases there is no concept of an offer ID — the
      // product is non-recurring and isn't surfaced as a paywall offer.
      // Force-clear any stale offer ID that may have been carried over
      // from a previous subscription so the UI doesn't render
      // "Current plan" / "Switch to ..." against a defunct sub offer.
      final activeOfferId = isLifetime
          ? null
          : _resolveOfferIdForPurchase(
              purchase,
              attempt,
              timedOutAttempt: timedOutAttempt,
            );
      if (activeOfferId != null) {
        await _settings.setString(
          SettingKeys.monetizationActiveOfferId,
          activeOfferId,
        );
      } else {
        await _settings.delete(SettingKeys.monetizationActiveOfferId);
      }
      await _settings.setString(
        SettingKeys.monetizationEntitlementUpdatedAt,
        timestamp.toUtc().toIso8601String(),
      );
      _activePurchaseId = _normalizedPurchaseId(purchase.purchaseID);
      if (isLifetime) appleCheck?.verifiedLifetime = true;
      _emit(
        _state.copyWith(
          isLoading: isStillLoading(),
          entitlements: const MonetizationEntitlements.pro(),
          activeProductId: purchase.productID,
          activeOfferId: activeOfferId,
          entitlementUpdatedAt: timestamp,
          storeWithdrawn: false,
          storeVerifiedAt: DateTime.now(),
          storeVerifiedLifetime: isLifetime,
          lastError: null,
        ),
      );
      return MonetizationActionResult.success(successMessage);
    } on Object catch (error, stackTrace) {
      if (timedOutAttempt != null) {
        _timedOutAttemptsByProductId.putIfAbsent(
          purchase.productID,
          () => timedOutAttempt,
        );
      }
      const message = 'Could not finalize purchase. Try again.';
      _diagnostics.warning('billing', 'purchase_finalize_failed');
      if (kDebugMode) {
        debugPrint('Failed to finalize purchase: $error\n$stackTrace');
      }
      _emit(_state.copyWith(isLoading: isStillLoading(), lastError: message));
      return const MonetizationActionResult.failure(message);
    }
  }

  /// Completes [purchase] when required and returns whether the store accepted
  /// it. Google Play reports its acknowledgement outcome through the
  /// platform-interface future; an unacknowledged purchase is refunded.
  ///
  /// Throws a [TimeoutException] when the store does not answer, since the
  /// transactions queued behind this one would otherwise wait forever.
  Future<bool> _completePurchaseIfNeeded(PurchaseDetails purchase) async {
    if (!purchase.pendingCompletePurchase) {
      return true;
    }
    final Future<Object?> completion = _inAppPurchase.completePurchase(
      purchase,
    );
    final result = await _withinLimit(() => completion, _purchaseTimeout);
    return result is! BillingResultWrapper ||
        result.responseCode == BillingResponse.ok;
  }

  Future<void> _completeFailedPurchase(PurchaseDetails purchase) async {
    try {
      await _completePurchaseIfNeeded(purchase);
    } on Object {
      _diagnostics.warning('billing', 'failed_purchase_completion_failed');
    }
  }

  Future<void> _clearCachedStoreEntitlement({
    bool preserveLifetime = false,
  }) async {
    if (preserveLifetime && _state.isLifetimeUnlocked) {
      _emit(
        _state.copyWith(
          isLoading: false,
          lastError: null,
          storeVerifiedAt: null,
          storeVerifiedLifetime: false,
          storeWithdrawn: true,
        ),
      );
      return;
    }
    await _settings.setBool(SettingKeys.monetizationProUnlocked, value: false);
    await _settings.delete(SettingKeys.monetizationActiveProductId);
    await _settings.delete(SettingKeys.monetizationActiveOfferId);
    await _settings.delete(SettingKeys.monetizationEntitlementUpdatedAt);
    _activePurchaseId = null;
    _emit(
      _state.copyWith(
        isLoading: false,
        entitlements: _state.debugUnlocked
            ? const MonetizationEntitlements.pro()
            : const MonetizationEntitlements.free(),
        activeProductId: null,
        activeOfferId: null,
        entitlementUpdatedAt: null,
        storeVerifiedAt: null,
        storeVerifiedLifetime: false,
        storeWithdrawn: true,
        lastError: null,
      ),
    );
  }

  /// Completes [attempt] with [result], unless it has already ended.
  void _resolveAttempt(
    _StoreAttempt? attempt,
    MonetizationActionResult result, {
    String? lastError,
  }) {
    if (attempt != null && _releaseAttempt(attempt, lastError: lastError)) {
      attempt.result.complete(result);
    }
  }

  /// Ends [attempt] without completing it, and returns whether it was still
  /// the pending one. A late call for an earlier attempt changes nothing.
  bool _releaseAttempt(_StoreAttempt attempt, {String? lastError}) {
    if (!identical(_pendingAttempt, attempt)) {
      return false;
    }
    _pendingAttempt = null;
    _restoreEmptyResultTimer?.cancel();
    _restoreEmptyResultTimer = null;
    _emit(
      _state.copyWith(
        isLoading: false,
        lastError: lastError ?? _state.lastError,
      ),
    );
    return true;
  }

  /// The paywall offer that [purchase] pays for, or null when unknown.
  ///
  /// Google Play sells every plan as one product and does not say which plan
  /// a transaction is for, so the plan is only known from the attempt that
  /// bought it, a timed-out attempt waiting on that product, or what was
  /// recorded for the same transaction before.
  String? _resolveOfferIdForPurchase(
    PurchaseDetails purchase,
    _StoreAttempt? attempt, {
    _StoreAttempt? timedOutAttempt,
  }) {
    final activeOfferId = _state.activeProductId == purchase.productID
        ? _state.activeOfferId
        : null;
    if (activeOfferId != null && _isActiveTransaction(purchase)) {
      return activeOfferId;
    }
    if (attempt?.productId == purchase.productID) {
      return attempt?.offerId;
    }
    if (timedOutAttempt?.productId == purchase.productID) {
      return timedOutAttempt?.offerId;
    }
    final matches = _purchaseOptionsByOfferId.entries
        .where((entry) => entry.value.productDetails.id == purchase.productID)
        .map((entry) => entry.key)
        .toList(growable: false);
    return matches.length == 1 ? matches.first : activeOfferId;
  }

  _StoreAttempt? _attemptForPurchase(PurchaseDetails purchase) {
    final pending = _pendingAttempt;
    if (pending == null || !pending.accepts(purchase)) {
      return null;
    }
    if (pending.isRestore) {
      return pending;
    }
    final isTransactionStatus =
        purchase.status == PurchaseStatus.purchased ||
        purchase.status == PurchaseStatus.restored;
    if (!isTransactionStatus) {
      return pending;
    }
    if (_isActiveTransaction(purchase)) {
      return null;
    }
    if (purchase.status == PurchaseStatus.restored &&
        _isSwitchingOffersOnSameProduct(purchase, pending)) {
      return null;
    }
    final timedOutOfferId =
        _timedOutAttemptsByProductId[purchase.productID]?.offerId;
    if (pending.offerId != null &&
        timedOutOfferId != null &&
        timedOutOfferId != pending.offerId) {
      return null;
    }
    return pending;
  }

  bool _isSwitchingOffersOnSameProduct(
    PurchaseDetails purchase,
    _StoreAttempt attempt,
  ) =>
      _state.isProUnlocked &&
      _state.activeProductId == purchase.productID &&
      _state.activeOfferId != null &&
      attempt.offerId != null &&
      _state.activeOfferId != attempt.offerId;

  String? _normalizedPurchaseId(String? purchaseId) =>
      purchaseId == null || purchaseId.isEmpty ? null : purchaseId;

  /// Whether [purchase] is the transaction that already unlocked Pro.
  bool _isActiveTransaction(PurchaseDetails purchase) {
    if (_state.activeProductId != purchase.productID) {
      return false;
    }
    final incomingId = _normalizedPurchaseId(purchase.purchaseID);
    final activeId = _activePurchaseId;
    if (incomingId != null && activeId != null) {
      return incomingId == activeId;
    }
    final purchasedAt = _parsePurchaseDate(purchase.transactionDate);
    final activeSince = _state.entitlementUpdatedAt;
    return purchasedAt != null &&
        activeSince != null &&
        purchasedAt.isAtSameMomentAs(activeSince);
  }

  void _emit(MonetizationState state) {
    _state = state;
    if (!_controller.isClosed) {
      _controller.add(state);
    }
  }

  InAppPurchaseAndroidPlatformAddition get _playBillingAddition =>
      _androidPlatformAddition ??
      _inAppPurchase
          .getPlatformAddition<InAppPurchaseAndroidPlatformAddition>();

  /// Asks Google Play for the purchases it holds, or returns null when it
  /// reports an error, throws or does not answer in time.
  Future<QueryPurchaseDetailsResponse?> _queryPlayPurchases() async {
    try {
      final response = await _withinLimit(
        () => _playBillingAddition.queryPastPurchases(),
        _restoreTimeout,
      );
      if (response.error == null) {
        return response;
      }
    } on Object catch (error, stackTrace) {
      if (kDebugMode) {
        debugPrint('queryPastPurchases failed: $error\n$stackTrace');
      }
    }
    _diagnostics.warning('billing', 'play_purchase_query_failed');
    return null;
  }

  Future<MonetizationActionResult> _restoreAndroidPurchases() async {
    _androidRestoreInFlight = true;
    _emit(_state.copyWith(isLoading: true, lastError: null));
    try {
      final response = await _queryPlayPurchases();
      if (response == null) {
        _emit(_state.copyWith(lastError: _playCheckFailedMessage));
        return const MonetizationActionResult.failure(_playCheckFailedMessage);
      }

      final (selected: selectedPurchase, :hasPending) =
          _selectAndroidEntitlement(response);
      if (selectedPurchase == null) {
        if (!hasPending) {
          _timedOutAttemptsByProductId.clear();
        }
        await _clearCachedStoreEntitlement();
        return MonetizationActionResult.failure(
          hasPending
              ? _pendingPlayPurchaseMessage
              : _noActiveStorePurchaseMessage,
        );
      }

      final isActive = _isActiveTransaction(selectedPurchase);
      final timedOutAttempt = !isActive
          ? _timedOutAttemptsByProductId.remove(selectedPurchase.productID)
          : null;
      if (isActive && !hasPending) {
        _timedOutAttemptsByProductId.remove(selectedPurchase.productID);
      }
      final isLifetime = MonetizationProductIds.isLifetime(
        selectedPurchase.productID,
      );
      return await _applySuccessfulPurchase(
        selectedPurchase,
        successMessage: isLifetime
            ? 'Restored MonkeySSH Pro Lifetime.'
            : 'Restored MonkeySSH Pro subscription.',
        timedOutAttempt: timedOutAttempt,
      );
    } finally {
      _androidRestoreInFlight = false;
      _emit(_state.copyWith(isLoading: false));
    }
  }

  Future<void> _reconcileAndroidStoreEntitlement() async {
    final before = _state;
    final response = await _queryPlayPurchases();
    if (response == null) return;
    await _enqueuePurchaseHandler(() async {
      if (_disposed ||
          _storeActionInProgress ||
          _state.storeVerifiedAt != before.storeVerifiedAt ||
          _state.activeProductId != before.activeProductId) {
        return;
      }
      final selected = _selectAndroidEntitlement(response).selected;
      if (selected == null) {
        if (_state.activeProductId != null ||
            _state.entitlements.proUnlocked && !_state.debugUnlocked) {
          await _clearCachedStoreEntitlement();
        }
        return;
      }
      if (_state.activeProductId == null) {
        await _applySuccessfulPurchase(
          selected,
          successMessage: 'MonkeySSH Pro restored.',
        );
        return;
      }

      _activePurchaseId = _normalizedPurchaseId(selected.purchaseID);
      final isLifetime = MonetizationProductIds.isLifetime(selected.productID);
      if (_state.activeProductId == selected.productID &&
          (!isLifetime || _state.activeOfferId == null)) {
        _emit(
          _state.copyWith(
            storeWithdrawn: false,
            storeVerifiedAt: DateTime.now(),
            storeVerifiedLifetime: isLifetime,
          ),
        );
        return;
      }

      await _settings.setString(
        SettingKeys.monetizationActiveProductId,
        selected.productID,
      );
      if (isLifetime) {
        await _settings.delete(SettingKeys.monetizationActiveOfferId);
      }
      _emit(
        _state.copyWith(
          activeProductId: selected.productID,
          storeWithdrawn: false,
          storeVerifiedAt: DateTime.now(),
          storeVerifiedLifetime: isLifetime,
          activeOfferId: isLifetime ? null : _state.activeOfferId,
        ),
      );
    });
  }

  Future<void> _tryRecoverStaleAndroidPurchaseAttempt() async {
    final attempt = _pendingAttempt;
    if (defaultTargetPlatform != TargetPlatform.android ||
        attempt == null ||
        !attempt.storeCallCompleted ||
        attempt.observedUpdate) {
      return;
    }

    final response = await _queryPlayPurchases();
    if (response == null ||
        !identical(_pendingAttempt, attempt) ||
        attempt.observedUpdate) {
      return;
    }

    final (selected: selectedPurchase, :hasPending) = _selectAndroidEntitlement(
      response,
    );
    // Google Play also lists the plan the user already had. Finding only that
    // one means the checkout for the new plan was dismissed.
    if (selectedPurchase == null || _isActiveTransaction(selectedPurchase)) {
      _emit(_state.copyWith(lastError: null));
      _resolveAttempt(
        attempt,
        hasPending
            ? const MonetizationActionResult.failure(
                _pendingPlayPurchaseMessage,
              )
            : const MonetizationActionResult.cancelled('Purchase cancelled.'),
      );
      return;
    }

    _timedOutAttemptsByProductId.remove(selectedPurchase.productID);
    final isLifetime = MonetizationProductIds.isLifetime(
      selectedPurchase.productID,
    );
    final result = await _applySuccessfulPurchase(
      selectedPurchase,
      successMessage: isLifetime
          ? 'MonkeySSH Pro Lifetime activated.'
          : 'MonkeySSH Pro unlocked.',
      attempt: attempt,
    );
    _resolveAttempt(attempt, result);
  }

  /// Picks the Play purchase that grants Pro: lifetime first, then the newest
  /// subscription. Only completed purchases are eligible; pending payments
  /// are reported through [hasPending] and never activate the entitlement.
  ({GooglePlayPurchaseDetails? selected, bool hasPending})
  _selectAndroidEntitlement(QueryPurchaseDetailsResponse response) {
    final known = response.pastPurchases.where(
      (purchase) =>
          MonetizationProductIds.allKnown.contains(purchase.productID),
    );
    final completed = known
        .where(
          (purchase) =>
              purchase.billingClientPurchase.purchaseState ==
              PurchaseStateWrapper.purchased,
        )
        .toList(growable: false);
    final hasPending = known.any(
      (purchase) =>
          purchase.billingClientPurchase.purchaseState ==
          PurchaseStateWrapper.pending,
    );
    final selected =
        completed.firstWhereOrNull(
          (purchase) => MonetizationProductIds.isLifetime(purchase.productID),
        ) ??
        maxBy(
          completed,
          (purchase) => purchase.billingClientPurchase.purchaseTime,
        );
    return (selected: selected, hasPending: hasPending);
  }

  DateTime? _parseCachedDate(String? rawValue) =>
      rawValue == null ? null : DateTime.tryParse(rawValue)?.toLocal();

  DateTime? _parsePurchaseDate(String? rawValue) {
    if (rawValue == null || rawValue.isEmpty) {
      return null;
    }
    final milliseconds = int.tryParse(rawValue);
    if (milliseconds == null) {
      return DateTime.tryParse(rawValue)?.toLocal();
    }
    return DateTime.fromMillisecondsSinceEpoch(milliseconds);
  }
}

/// Provider for [MonetizationService].
final monetizationServiceProvider = Provider<MonetizationService>((ref) {
  ref.watch(settingsGenerationProvider);
  final service = MonetizationService(ref.watch(settingsServiceProvider));
  ref.onDispose(() => unawaited(service.dispose()));
  unawaited(service.initialize());
  return service;
});

Future<String> _loadPackageName() async {
  final packageInfo = await PackageInfo.fromPlatform();
  return packageInfo.packageName;
}

/// Stream provider for the latest [MonetizationState].
final monetizationStateProvider = StreamProvider<MonetizationState>((ref) {
  final service = ref.watch(monetizationServiceProvider);
  unawaited(service.initialize());
  return service.states;
});

/// Builds normalized MonkeySSH Pro offers from raw store product details.
@visibleForTesting
List<MonetizationOffer> buildMonetizationOffers(
  Iterable<ProductDetails> productDetails,
) => _buildMonetizationCatalog(productDetails).offers;

_MonetizationCatalog _buildMonetizationCatalog(
  Iterable<ProductDetails> productDetails,
) {
  final selectedByGroupKey = <String, _CatalogOfferCandidate>{};
  for (final details in productDetails) {
    final candidate = _buildCatalogOfferCandidate(details);
    if (candidate == null) {
      continue;
    }
    final existing = selectedByGroupKey[candidate.groupKey];
    if (existing == null ||
        candidate.preferenceRank > existing.preferenceRank ||
        (candidate.preferenceRank == existing.preferenceRank &&
            candidate.offer.rawPrice < existing.offer.rawPrice)) {
      selectedByGroupKey[candidate.groupKey] = candidate;
    }
  }

  final selectedCandidates = selectedByGroupKey.values.toList(growable: false)
    ..sort(_compareCatalogOfferCandidates);

  return _MonetizationCatalog(
    offers: selectedCandidates.map((candidate) => candidate.offer).toList(),
    purchaseOptionsByOfferId: {
      for (final candidate in selectedCandidates)
        candidate.offer.id: candidate.purchaseOption,
    },
  );
}

_CatalogOfferCandidate? _buildCatalogOfferCandidate(ProductDetails details) {
  // Lifetime products are intentionally never displayed in the paywall.
  // They are distributed exclusively via store promo/offer codes redeemed
  // outside the app and surface in the app via the purchase / restore
  // flow, where they update the entitlement directly without going
  // through `MonetizationState.offers`.
  if (MonetizationProductIds.isLifetime(details.id)) {
    return null;
  }
  return switch (details) {
    final GooglePlayProductDetails googlePlayDetails =>
      _buildGooglePlayOfferCandidate(googlePlayDetails),
    final AppStoreProductDetails appStoreDetails =>
      _buildAppStoreOfferCandidate(appStoreDetails),
    final AppStoreProduct2Details appStore2Details =>
      _buildAppStore2OfferCandidate(appStore2Details),
    _ => _buildFallbackOfferCandidate(details),
  };
}

_CatalogOfferCandidate _buildOfferCandidate({
  required ProductDetails details,
  required String groupKey,
  required int preferenceRank,
  required MonetizationBillingPeriod billingPeriod,
  String? id,
  String? priceLabel,
  double? rawPrice,
  String? currencyCode,
  String? currencySymbol,
  String? introductoryOfferLabel,
  String? offerToken,
}) {
  final effectivePriceLabel = priceLabel ?? details.price;
  return _CatalogOfferCandidate(
    groupKey: groupKey,
    preferenceRank: preferenceRank,
    offer: MonetizationOffer(
      id: id ?? details.id,
      productId: details.id,
      billingPeriod: billingPeriod,
      planLabel: billingPeriod.label,
      priceLabel: effectivePriceLabel,
      displayPriceLabel: _buildDisplayPriceLabel(
        effectivePriceLabel,
        billingPeriod,
      ),
      rawPrice: rawPrice ?? details.rawPrice,
      currencyCode: currencyCode ?? details.currencyCode,
      currencySymbol: currencySymbol ?? details.currencySymbol,
      detailLabel: _defaultOfferDetailLabel(billingPeriod),
      introductoryOfferLabel: introductoryOfferLabel,
    ),
    purchaseOption: _MonetizationPurchaseOption(
      productDetails: details,
      offerToken: offerToken,
    ),
  );
}

_CatalogOfferCandidate? _buildGooglePlayOfferCandidate(
  GooglePlayProductDetails details,
) {
  final subscriptionIndex = details.subscriptionIndex;
  final offerDetails = subscriptionIndex == null
      ? null
      : details.productDetails.subscriptionOfferDetails?[subscriptionIndex];
  if (offerDetails == null || offerDetails.pricingPhases.isEmpty) {
    return null;
  }

  final recurringPhase = _findRecurringPricingPhase(offerDetails.pricingPhases);
  final billingPeriod = _billingPeriodFromIdentifiers(
    productId: details.id,
    planId: offerDetails.basePlanId,
    recurringIsoPeriod: recurringPhase.billingPeriod,
  );
  final groupKey = '${details.id}:${offerDetails.basePlanId}';
  final priceLabel = recurringPhase.formattedPrice;

  return _buildOfferCandidate(
    details: details,
    groupKey: groupKey,
    preferenceRank: _googlePlayOfferPriority(offerDetails),
    billingPeriod: billingPeriod,
    id: '$groupKey:${offerDetails.offerId ?? 'base'}',
    priceLabel: priceLabel,
    rawPrice: recurringPhase.priceAmountMicros / 1000000,
    currencyCode: recurringPhase.priceCurrencyCode,
    currencySymbol: _extractCurrencySymbol(
      priceLabel,
      recurringPhase.priceCurrencyCode,
    ),
    introductoryOfferLabel: _buildGooglePlayIntroductoryOfferLabel(
      offerDetails.pricingPhases,
    ),
    offerToken: details.offerToken,
  );
}

_CatalogOfferCandidate _buildAppStoreOfferCandidate(
  AppStoreProductDetails details,
) => _buildOfferCandidate(
  details: details,
  groupKey: details.id,
  preferenceRank: details.skProduct.introductoryPrice == null ? 0 : 1,
  billingPeriod: _billingPeriodFromIdentifiers(
    productId: details.id,
    storeKitPeriod: details.skProduct.subscriptionPeriod,
  ),
  introductoryOfferLabel: _buildStoreKitIntroductoryOfferLabel(
    details.skProduct.introductoryPrice,
  ),
);

_CatalogOfferCandidate _buildAppStore2OfferCandidate(
  AppStoreProduct2Details details,
) {
  final subscription = details.sk2Product.subscription;
  final introductoryOffer = subscription?.promotionalOffers.firstWhereOrNull(
    (offer) => offer.type == SK2SubscriptionOfferType.introductory,
  );
  return _buildOfferCandidate(
    details: details,
    groupKey: details.id,
    preferenceRank: introductoryOffer == null ? 0 : 1,
    billingPeriod: _billingPeriodFromIdentifiers(
      productId: details.id,
      storeKit2Period: subscription?.subscriptionPeriod,
    ),
    introductoryOfferLabel: _buildStoreKit2IntroductoryOfferLabel(
      introductoryOffer,
      details.currencySymbol,
    ),
  );
}

_CatalogOfferCandidate _buildFallbackOfferCandidate(ProductDetails details) =>
    _buildOfferCandidate(
      details: details,
      groupKey: details.id,
      preferenceRank: 0,
      billingPeriod: _billingPeriodFromIdentifiers(productId: details.id),
    );

int _compareCatalogOfferCandidates(
  _CatalogOfferCandidate left,
  _CatalogOfferCandidate right,
) {
  final billingComparison = _billingPeriodSortOrder(left.offer.billingPeriod)
      .compareTo(_billingPeriodSortOrder(right.offer.billingPeriod));
  if (billingComparison != 0) {
    return billingComparison;
  }
  return left.offer.rawPrice.compareTo(right.offer.rawPrice);
}

int _billingPeriodSortOrder(MonetizationBillingPeriod billingPeriod) =>
    switch (billingPeriod) {
      MonetizationBillingPeriod.monthly => 0,
      MonetizationBillingPeriod.annual => 1,
      MonetizationBillingPeriod.lifetime => 2,
      MonetizationBillingPeriod.unknown => 3,
    };

PricingPhaseWrapper _findRecurringPricingPhase(
  List<PricingPhaseWrapper> phases,
) =>
    phases.lastWhereOrNull(
      (phase) => phase.recurrenceMode == RecurrenceMode.infiniteRecurring,
    ) ??
    phases.last;

int _googlePlayOfferPriority(SubscriptionOfferDetailsWrapper offerDetails) {
  if (offerDetails.pricingPhases.isEmpty) {
    return 0;
  }
  final firstPhase = offerDetails.pricingPhases.first;
  if (firstPhase.priceAmountMicros == 0) {
    return 2;
  }
  return offerDetails.offerId == null ? 0 : 1;
}

MonetizationBillingPeriod _billingPeriodFromIdentifiers({
  required String productId,
  String? planId,
  String? recurringIsoPeriod,
  SKProductSubscriptionPeriodWrapper? storeKitPeriod,
  SK2SubscriptionPeriod? storeKit2Period,
}) {
  for (final value in [planId, productId]) {
    final normalized = value?.toLowerCase();
    if (normalized == null || normalized.isEmpty) {
      continue;
    }
    if (normalized.contains('annual') || normalized.contains('year')) {
      return MonetizationBillingPeriod.annual;
    }
    if (normalized.contains('monthly') || normalized.contains('month')) {
      return MonetizationBillingPeriod.monthly;
    }
  }
  if (recurringIsoPeriod != null) {
    return _billingPeriodFromIsoPeriod(recurringIsoPeriod);
  }
  if (storeKitPeriod != null) {
    return _billingPeriodFromStoreKitPeriod(
      units: storeKitPeriod.numberOfUnits,
      unitName: storeKitPeriod.unit.name,
    );
  }
  if (storeKit2Period != null) {
    return _billingPeriodFromStoreKitPeriod(
      units: storeKit2Period.value,
      unitName: storeKit2Period.unit.name,
    );
  }
  return MonetizationBillingPeriod.unknown;
}

MonetizationBillingPeriod _billingPeriodFromIsoPeriod(String isoPeriod) {
  final normalized = isoPeriod.toUpperCase();
  if (normalized.contains('Y')) {
    return MonetizationBillingPeriod.annual;
  }
  if (normalized.contains('M')) {
    return MonetizationBillingPeriod.monthly;
  }
  return MonetizationBillingPeriod.unknown;
}

MonetizationBillingPeriod _billingPeriodFromStoreKitPeriod({
  required int units,
  required String unitName,
}) {
  final normalizedUnit = unitName.toLowerCase();
  if (normalizedUnit == 'year' && units >= 1) {
    return MonetizationBillingPeriod.annual;
  }
  if (normalizedUnit == 'month' && units >= 1) {
    return MonetizationBillingPeriod.monthly;
  }
  return MonetizationBillingPeriod.unknown;
}

String _buildDisplayPriceLabel(
  String priceLabel,
  MonetizationBillingPeriod billingPeriod,
) => switch (billingPeriod) {
  MonetizationBillingPeriod.monthly => '$priceLabel / month',
  MonetizationBillingPeriod.annual => '$priceLabel / year',
  MonetizationBillingPeriod.lifetime => '$priceLabel — one-time',
  MonetizationBillingPeriod.unknown => priceLabel,
};

String? _defaultOfferDetailLabel(MonetizationBillingPeriod billingPeriod) =>
    switch (billingPeriod) {
      MonetizationBillingPeriod.monthly => 'Billed monthly',
      MonetizationBillingPeriod.annual => 'Billed yearly',
      MonetizationBillingPeriod.lifetime => 'One-time purchase',
      MonetizationBillingPeriod.unknown => null,
    };

String? _buildGooglePlayIntroductoryOfferLabel(
  List<PricingPhaseWrapper> pricingPhases,
) {
  if (pricingPhases.isEmpty) {
    return null;
  }
  final firstPhase = pricingPhases.first;
  final recurringPhase = _findRecurringPricingPhase(pricingPhases);
  final duration = _formatPricingPhaseDuration(firstPhase);
  if (firstPhase.priceAmountMicros == 0) {
    return duration == null
        ? 'Free trial for eligible new customers'
        : '$duration free trial for eligible new customers';
  }
  if (firstPhase.priceAmountMicros < recurringPhase.priceAmountMicros) {
    return duration == null
        ? 'Introductory pricing available'
        : '${firstPhase.formattedPrice} for $duration';
  }
  return null;
}

String? _buildStoreKitIntroductoryOfferLabel(
  SKProductDiscountWrapper? introductoryPrice,
) {
  if (introductoryPrice == null) {
    return null;
  }
  final duration = _formatStoreKitDuration(
    introductoryPrice.subscriptionPeriod.numberOfUnits,
    introductoryPrice.subscriptionPeriod.unit.name,
    repeatCount: introductoryPrice.numberOfPeriods,
  );
  if (introductoryPrice.paymentMode == SKProductDiscountPaymentMode.freeTrail) {
    return duration == null
        ? 'Free trial for eligible new customers'
        : '$duration free trial for eligible new customers';
  }
  final priceLabel =
      '${introductoryPrice.priceLocale.currencySymbol}${introductoryPrice.price}';
  return duration == null
      ? 'Introductory pricing available'
      : '$priceLabel for $duration';
}

String? _buildStoreKit2IntroductoryOfferLabel(
  SK2SubscriptionOffer? introductoryOffer,
  String currencySymbol,
) {
  if (introductoryOffer == null) {
    return null;
  }
  final duration = _formatStoreKitDuration(
    introductoryOffer.period.value,
    introductoryOffer.period.unit.name,
    repeatCount: introductoryOffer.periodCount,
  );
  if (introductoryOffer.paymentMode ==
      SK2SubscriptionOfferPaymentMode.freeTrial) {
    return duration == null
        ? 'Free trial for eligible new customers'
        : '$duration free trial for eligible new customers';
  }
  final priceLabel =
      '$currencySymbol${introductoryOffer.price.toStringAsFixed(2)}';
  return duration == null
      ? 'Introductory pricing available'
      : '$priceLabel for $duration';
}

String? _formatPricingPhaseDuration(PricingPhaseWrapper pricingPhase) =>
    _formatIsoDuration(
      pricingPhase.billingPeriod,
      repeatCount: pricingPhase.billingCycleCount == 0
          ? 1
          : pricingPhase.billingCycleCount,
    );

String? _formatStoreKitDuration(
  int unitCount,
  String unitName, {
  required int repeatCount,
}) {
  final totalUnits = unitCount * repeatCount;
  return switch (unitName.toLowerCase()) {
    'day' => _pluralize(totalUnits, 'day'),
    'week' => _pluralize(totalUnits, 'week'),
    'month' => _pluralize(totalUnits, 'month'),
    'year' => _pluralize(totalUnits, 'year'),
    _ => null,
  };
}

String? _formatIsoDuration(String isoDuration, {required int repeatCount}) {
  final match = RegExp(r'^P(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)W)?(?:(\d+)D)?$')
      .firstMatch(isoDuration.toUpperCase());
  if (match == null) {
    return null;
  }
  final years = (int.tryParse(match.group(1) ?? '') ?? 0) * repeatCount;
  final months = (int.tryParse(match.group(2) ?? '') ?? 0) * repeatCount;
  final weeks = (int.tryParse(match.group(3) ?? '') ?? 0) * repeatCount;
  final days = (int.tryParse(match.group(4) ?? '') ?? 0) * repeatCount;
  final parts = <String>[
    if (years > 0) _pluralize(years, 'year'),
    if (months > 0) _pluralize(months, 'month'),
    if (weeks > 0) _pluralize(weeks, 'week'),
    if (days > 0) _pluralize(days, 'day'),
  ];
  if (parts.isEmpty) {
    return null;
  }
  return parts.join(' ');
}

String _pluralize(int count, String unit) =>
    count == 1 ? '1 $unit' : '$count ${unit}s';

String _extractCurrencySymbol(
  String formattedPrice,
  String fallbackCurrencyCode,
) {
  final currencySymbol = RegExp(r'^[^\d ]+|[^\d ]+$')
      .firstMatch(formattedPrice)
      ?.group(0);
  if (currencySymbol == null || currencySymbol.isEmpty) {
    return fallbackCurrencyCode;
  }
  return currencySymbol;
}

class _MonetizationCatalog {
  const _MonetizationCatalog({
    required this.offers,
    required this.purchaseOptionsByOfferId,
  });

  final List<MonetizationOffer> offers;
  final Map<String, _MonetizationPurchaseOption> purchaseOptionsByOfferId;
}

class _MonetizationPurchaseOption {
  const _MonetizationPurchaseOption({
    required this.productDetails,
    this.offerToken,
  });

  final ProductDetails productDetails;
  final String? offerToken;
}

class _CatalogOfferCandidate {
  const _CatalogOfferCandidate({
    required this.groupKey,
    required this.preferenceRank,
    required this.offer,
    required this.purchaseOption,
  });

  final String groupKey;
  final int preferenceRank;
  final MonetizationOffer offer;
  final _MonetizationPurchaseOption purchaseOption;
}
