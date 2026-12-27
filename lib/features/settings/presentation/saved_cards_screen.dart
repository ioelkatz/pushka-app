import 'dart:io' show Platform;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_stripe/flutter_stripe.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../app/theme/app_tokens.dart';
import '../../../core/hive_cache.dart';
import '../../../core/keyboard_safe_sheet.dart';
import '../../auth/providers/auth_state_provider.dart';
import '../../payments/stripe_service.dart';
import 'card_brand_box.dart' show cardDisplayBrand;
import '../../tenant/data/tenant_repository.dart';
import '../../users/presentation/user_profile_provider.dart';
import '../../../core/l10n/s.dart';

class SavedCardsScreen extends ConsumerStatefulWidget {
  const SavedCardsScreen({super.key});

  @override
  ConsumerState<SavedCardsScreen> createState() => _SavedCardsScreenState();
}

class _SavedCardsScreenState extends ConsumerState<SavedCardsScreen> {
  bool _loading = true;
  bool _processing = false;
  String? _error;
  List<Map<String, dynamic>> _cards = [];
  String? _defaultPaymentMethodId;

  @override
  void initState() {
    super.initState();
    // Hive cache (10 min TTL) — paint immediately if we have a fresh
    // snapshot, then revalidate via the CF in the background. On first
    // open or when the cache is stale we fall back to the spinner +
    // network round trip.
    final uid = ref.read(currentUserProvider)?.uid;
    // Direct Charges: cards live per-tenant on the connected account. Scope
    // the Hive cache by (uid, tenantId) so switching tenants can't flash the
    // previous tenant's cards (BUG #5/#6/#13).
    final tenantId = ref.read(userProfileProvider).valueOrNull?['tenantId'] as String?;
    final cached = uid == null ? null : HiveCache.instance.loadSavedCards(uid, tenantId: tenantId);
    if (cached != null) {
      _cards = cached.cards;
      _defaultPaymentMethodId = cached.defaultPmId;
      _loading = false;
    }
    // autoSetDefault on initial load: cards added via the Stripe Payment
    // Sheet during a payment (Vaciar Pushka) get attached to the customer
    // but don't auto-set as default — so the user doc lacks
    // stripeDefaultPaymentMethodLast4/Brand and the Settings entry shows
    // "no cards" even though there is one. First open of this screen
    // promotes the first card to default and back-fills those fields.
    _loadCards(
      autoSetDefault: true,
      // Skip the spinner whenever we have ANY cache (fresh or stale). A
      // stale cache is still a better first frame than a blank spinner,
      // and the CF revalidates in the background. Only cold-first-open
      // (no cache) shows the spinner.
      silent: cached != null,
    );
  }

  /// Returns true when the list was refreshed from the CF successfully,
  /// false when both attempts failed. Callers that need to make decisions
  /// based on the post-load state (e.g. _addCard's duplicate detection)
  /// must respect this — a false reload leaves `_cards` empty and would
  /// otherwise falsely trip the "already saved" branch.
  Future<bool> _loadCards({bool autoSetDefault = false, bool silent = false}) async {
    if (!silent) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    // Cold-start of the listSavedCards CF (and a flaky cellular hop on the
    // S23 we saw in logs as "Unable to resolve host firestore.googleapis.com")
    // were producing intermittent "Error al cargar las tarjetas". Retry once
    // with a short backoff before surfacing the failure to the user — covers
    // both classes of transient failure without making the happy path slower.
    final callable = FirebaseFunctions.instance.httpsCallable('listSavedCards');
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final result = await callable.call({});
        if (!mounted) return true;
        final data = result.data as Map<dynamic, dynamic>;
        final rawCards = data['cards'] as List<dynamic>? ?? [];
        final cards = rawCards
            .map((c) => Map<String, dynamic>.from(c as Map))
            .toList();
        final defaultId = data['defaultPaymentMethodId'] as String?;

        setState(() {
          _cards = cards;
          _defaultPaymentMethodId = defaultId;
          _loading = false;
          // Round-9 regression fix: clear stale error banner on success.
          // Without this, the red banner stays up after a silent refresh
          // recovered — the user thinks cards are still broken.
          _error = null;
        });

        // Persist to Hive so the next open paints instantly.
        final uid = ref.read(currentUserProvider)?.uid;
        final tid = ref.read(userProfileProvider).valueOrNull?['tenantId'] as String?;
        if (uid != null) {
          await HiveCache.instance.saveSavedCards(
            uid: uid,
            tenantId: tid,
            cards: cards,
            defaultPmId: defaultId,
          );
        }

        if (autoSetDefault && defaultId == null && cards.isNotEmpty && mounted) {
          await _setDefault(cards.first['id'] as String);
        }
        return true;
      } catch (e) {
        lastError = e;
        if (attempt == 0 && mounted) {
          // Brief backoff. 800ms is short enough that the user perceives a
          // single "loading" spin, long enough for a CF cold-start container
          // to finish booting and a flaky DNS resolver to retry.
          await Future<void>.delayed(const Duration(milliseconds: 800));
        }
      }
    }
    if (!mounted) return false;
    // Silent refresh failures keep whatever's already on screen — no need
    // to wipe the cache-rendered list just because a background refresh
    // hiccuped.
    if (silent) return false;
    // Treat repeated load errors as empty state — user can still add a card.
    setState(() {
      _cards = [];
      _error = lastError?.toString();
      _loading = false;
    });
    return false;
  }

  /// [applePay]: guarda Apple Pay (solo iPhone, ver
  /// StripeService.setupApplePay) en vez de abrir el formulario de tarjeta.
  /// El resto del flujo (recarga, duplicado, predeterminada, apodo) es igual.
  Future<void> _addCard({bool applePay = false}) async {
    if (_processing) return;
    final tr = S.of(context);
    setState(() => _processing = true);
    // Snapshot count BEFORE the SetupIntent so we can detect a fingerprint
    // collision after the reload. listSavedCards dedupes server-side at list
    // time (matching `card.fingerprint` → detach the newly-attached PM and
    // keep the older / default one), so if the post-add count is unchanged
    // OR the collision flag came back, the user's "new" card was actually
    // a re-save of one they already had.
    final cardCountBefore = _cards.length;
    try {
      final merchantDisplayName =
          ref.read(tenantConfigProvider).valueOrNull?.appName ?? 'Pushka';
      if (applePay) {
        await StripeService.instance.setupApplePay(
          merchantDisplayName: merchantDisplayName,
          currencyCode: ref.read(activeCurrencyProvider),
          tr: tr,
        );
      } else {
        await StripeService.instance.setupCard(
          merchantDisplayName: merchantDisplayName,
          sheetContext: context,
        );
      }
      if (!mounted) return;
      // Capture the reload outcome. If _loadCards fails (e.g. flaky
      // network right after the SetupIntent confirmed), _cards resets to
      // [] which would make `_cards.length <= cardCountBefore` trivially
      // true — falsely telling the donor "esta tarjeta ya estaba guardada"
      // when in reality the card WAS just added on Stripe. In that case
      // we assume success + skip duplicate detection + skip auto-default
      // promotion (both need a trustworthy post-add snapshot).
      final loadOk = await _loadCards(autoSetDefault: true);
      if (!mounted) return;
      if (!loadOk) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(applePay ? tr.applePaySaved : tr.cardAdded)),
        );
        // Round-7 regression fix: without this retry, Hive stays as the
        // pre-add snapshot and the next open of Saved Cards paints as if
        // the new card was never added (silent refresh hydrates from CF
        // eventually — but between the two opens the user sees a stale
        // list). Delayed silent retry gives the transient network hiccup
        // time to clear.
        Future.delayed(const Duration(seconds: 3), () {
          if (mounted) _loadCards(silent: true);
        });
        return;
      }
      final isDuplicate = _cards.length <= cardCountBefore;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(isDuplicate
              ? tr.cardAlreadySaved
              : (applePay ? tr.applePaySaved : tr.cardAdded)),
        ),
      );
      // Post-add: promote the just-added card to default + prompt for an
      // optional nickname. Both skipped on duplicate (the dedupe kept the
      // prior entry, no new card to act on).
      //
      // Auto-default: donors expect the latest-added card to be the one
      // Pushka charges by default (matches Apple Pay / Google Wallet UX
      // where adding a card promotes it to top of stack). Without this
      // promotion, a donor who adds a new card to "use this one going
      // forward" still gets charged on the old default until they
      // manually tap "set as default" — a hidden step many miss.
      //
      // Important: we can't call `_setDefault` here because it short-
      // circuits while `_processing == true` (which we set at the top of
      // _addCard). Call the CF directly + mirror state inline.
      if (!isDuplicate && _cards.isNotEmpty && mounted) {
        final newest = _cards.first;
        final newPmId = newest['id'] as String?;
        if (newPmId != null && _defaultPaymentMethodId != newPmId) {
          try {
            final setDefaultCallable = FirebaseFunctions.instance
                .httpsCallable('setDefaultPaymentMethod');
            await setDefaultCallable.call({'paymentMethodId': newPmId});
            if (!mounted) return;
            setState(() => _defaultPaymentMethodId = newPmId);
            // Mirror the new default into the Hive cache so the next
            // open of this screen paints with the correct indicator.
            final uid = ref.read(currentUserProvider)?.uid;
            final tid = ref.read(userProfileProvider).valueOrNull?['tenantId'] as String?;
            if (uid != null) {
              await HiveCache.instance.saveSavedCards(
                uid: uid,
                tenantId: tid,
                cards: _cards,
                defaultPmId: newPmId,
              );
            }
          } catch (e) {
            // Log silently; the card is added either way and the donor can
            // tap "set as default" manually if needed.
            debugPrint('addCard auto-default failed: $e');
          }
        }
        if (newPmId != null && mounted) {
          await _promptNickname(newPmId, initial: null);
        }
      }
    } on StripeException catch (e) {
      if (!mounted) return;
      if (e.error.code == FailureCode.Canceled) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.error.localizedMessage ?? e.error.message ?? tr.errorLoadingCards)),
      );
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message ?? tr.errorLoadingCards)),
      );
    } on StripeServiceException catch (e) {
      if (!mounted) return;
      if (e.code == 'canceled') return;
      // Web (PWA): setupCard() is not supported via the flutter_stripe
      // Payment Sheet. Instead of a generic "error loading cards" that
      // reads as a bug, tell the donor the exact workaround: donate
      // normally and Stripe will attach + save that card on the customer.
      // TODO(web): implement a Stripe Checkout Session in setup mode
      // (mode='setup') via a new CF `createCheckoutSetupSession` so PWA
      // donors can save a card without a real donation.
      final message = e.code == 'web_add_card_not_available'
          ? tr.webAddCardNotAvailable
          : tr.errorLoadingCards;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr.errorLoadingCards)),
      );
    } finally {
      if (mounted) setState(() => _processing = false);
    }
  }

  Future<void> _setDefault(String pmId) async {
    if (_processing) return;
    if (!mounted) return;
    final tr = S.of(context);
    setState(() => _processing = true);
    try {
      final callable = FirebaseFunctions.instance.httpsCallable('setDefaultPaymentMethod');
      await callable.call({'paymentMethodId': pmId});
      if (!mounted) return;
      setState(() => _defaultPaymentMethodId = pmId);
      // Persist the new default to the local cache so the next open
      // paints with the right indicator instead of the previous default.
      final uid = ref.read(currentUserProvider)?.uid;
      final tid = ref.read(userProfileProvider).valueOrNull?['tenantId'] as String?;
      if (uid != null) {
        await HiveCache.instance.saveSavedCards(
          uid: uid,
          tenantId: tid,
          cards: _cards,
          defaultPmId: pmId,
        );
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr.cardSetAsDefault)),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr.errorLoadingCards)),
      );
    } finally {
      if (mounted) setState(() => _processing = false);
    }
  }

  Future<void> _deleteCard(String pmId) async {
    if (_processing) return;
    final tr = S.of(context);

    // Pre-flight: is this card pinned as the auto-empty PM on the user's
    // CURRENT tenantState? If yes, the cron will silently fail to charge
    // after deletion. Warn the user and clear the pin. We deliberately
    // scope this to the active tenant only — a card might be pinned on
    // some other tenant the user belongs to, but the modal is about the
    // tenant they're configuring right now. Being the user's default PM
    // (`stripeDefaultPaymentMethodId`) does NOT trigger this warning;
    // only an exact match against `autoEmptyPaymentMethodId` does.
    final tenantState = ref.read(tenantStateProvider).valueOrNull;
    final pinnedAutoEmptyPmId =
        (tenantState?['autoEmptyPaymentMethodId'] as String?)?.trim();
    final hasLinkedAutoEmpty =
        pinnedAutoEmptyPmId != null && pinnedAutoEmptyPmId == pmId;
    final currentTenantId = ref
        .read(userProfileProvider)
        .valueOrNull?['tenantId'] as String?;
    final user = ref.read(firebaseAuthProvider).currentUser;

    // Auto-empty consequences split into three buckets:
    //   1. Deleted card is pinned AND there's a survivor → migrate the
    //      pin onto the survivor (silent UX continuity).
    //   2. This delete leaves ZERO cards AND auto-empty is currently
    //      active (frequency != 'manual') — regardless of whether the
    //      deleted card was the pinned one. With no card left, neither
    //      the explicit pin nor the silent fallback to default can work,
    //      so flip frequency to manual + clear the scheduled run. The
    //      donor must reconfigure after adding a new card. This catches
    //      the case where a previous delete already cleared the pin and
    //      now the donor is removing their last card — earlier code
    //      missed this because it only triggered when the deleted card
    //      was directly pinned.
    //   3. Otherwise → plain delete-confirm with no auto-empty mention.
    final autoEmptyFrequencyNow =
        (tenantState?['autoEmptyFrequency'] as String?) ?? 'manual';
    final autoEmptyIsActive = autoEmptyFrequencyNow != 'manual';
    final isLastCard = _cards.length <= 1;
    Map<String, dynamic>? replacementCard;
    if (hasLinkedAutoEmpty) {
      for (final c in _cards) {
        if (c['id'] != pmId) {
          replacementCard = Map<String, dynamic>.from(c);
          break;
        }
      }
    }
    final shouldDisableAutoEmpty = isLastCard && autoEmptyIsActive;
    final shouldSwitchAutoEmpty =
        hasLinkedAutoEmpty && !isLastCard && replacementCard != null;
    final showAutoEmptyDialog =
        shouldDisableAutoEmpty || shouldSwitchAutoEmpty;

    if (!mounted) return;
    final bool confirmed;
    if (showAutoEmptyDialog) {
      final dialogBody = shouldDisableAutoEmpty
          ? tr.deleteCardLinkedAutoEmptyDisableBody
          : tr.deleteCardLinkedAutoEmptySwitchBody(
              '${_brandLabel(replacementCard!['brand'] as String? ?? 'card')}'
              ' •••• ${replacementCard['last4'] as String? ?? '••••'}',
            );
      final result = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
        ),
        builder: (ctx) => SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 16),
                      decoration: BoxDecoration(
                        color: Theme.of(ctx).colorScheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Text(
                    tr.deleteCardLinkedAutoEmptyTitle,
                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 14),
                  Text(
                    dialogBody,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Theme.of(ctx).colorScheme.error,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(tr.deleteConfirm, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    height: 44,
                    child: TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(tr.cancelBtn, style: TextStyle(color: Theme.of(ctx).colorScheme.onSurfaceVariant, fontWeight: FontWeight.w500)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      confirmed = result == true;
    } else {
      if (!mounted) return;
      final result = await showModalBottomSheet<bool>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
        ),
        builder: (ctx) => SafeArea(
          top: false,
          child: Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 16),
                      decoration: BoxDecoration(
                        color: Theme.of(ctx).colorScheme.outlineVariant,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Text(
                    tr.confirmDeleteCard,
                    style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 14),
                  Text(
                    tr.confirmDeleteCardBody,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 14,
                      color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Theme.of(ctx).colorScheme.error,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(tr.deleteConfirm, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    height: 44,
                    child: TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(tr.cancelBtn, style: TextStyle(color: Theme.of(ctx).colorScheme.onSurfaceVariant, fontWeight: FontWeight.w500)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      confirmed = result == true;
    }
    if (!confirmed || !mounted) return;

    setState(() => _processing = true);
    // Snapshot state BEFORE the optimistic removal so we can roll back on
    // CF failure — otherwise the card stays in Stripe but the UI shows it
    // deleted (a silent lie). Declared outside the try block so the catch
    // handlers can restore state.
    final previousCards = List<Map<String, dynamic>>.of(_cards);
    final previousDefault = _defaultPaymentMethodId;
    try {
      // Clear the now-stale autoEmptyPaymentMethodId on the current
      // tenantState BEFORE deleting the PM. If we deleted first and the
      // cron fired in the gap, it would attempt to charge a detached PM
      // and fail loudly. Best-effort — even if the update fails, the
      // actual delete still proceeds.
      if (hasLinkedAutoEmpty && user != null && currentTenantId != null) {
        try {
          await FirebaseFirestore.instance
              .collection('users')
              .doc(user.uid)
              .collection('tenantState')
              .doc(currentTenantId)
              .set({
                'autoEmptyPaymentMethodId': null,
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
        } catch (_) {
          // Swallow — the delete proceeds either way.
        }
      }
      // Optimistic UI: drop the card from the local list immediately so the
      // user sees the deletion land instantly, instead of waiting for the
      // round-trip + re-list. The CF still does the authoritative work.
      setState(() {
        _cards = _cards.where((c) => c['id'] != pmId).toList();
        if (_defaultPaymentMethodId == pmId) {
          // If the deleted card was the default, optimistically promote the
          // first survivor — server will return the authoritative new default
          // (`newDefault`) which we apply on response.
          _defaultPaymentMethodId =
              _cards.isNotEmpty ? _cards.first['id'] as String? : null;
        }
      });
      final callable = FirebaseFunctions.instance.httpsCallable('deletePaymentMethod');
      // CF auto-promotes a survivor to default in the same call (server-side)
      // and returns `newDefault` so the client doesn't need a second
      // setDefaultPaymentMethod round-trip.
      final result = await callable.call({'paymentMethodId': pmId});
      if (!mounted) return;
      final newDefault = (result.data is Map)
          ? (result.data as Map)['newDefault'] as Map<dynamic, dynamic>?
          : null;
      if (newDefault != null) {
        setState(() {
          _defaultPaymentMethodId = newDefault['id'] as String?;
        });
      }
      // Finalize the auto-empty consequence we promised in the dialog:
      //   - shouldSwitchAutoEmpty → pin the server-promoted new default
      //     to autoEmpty so the donor sees it explicitly in Settings →
      //     Vaciado automático instead of relying on the server-side
      //     fallback at cron time (which is invisible until the next
      //     charge).
      //   - shouldDisableAutoEmpty → flip frequency to 'manual' + clear
      //     the scheduled run + clear the pin. Auto-empty stays off
      //     until the donor reconfigures (matches the dialog promise of
      //     "se va a desactivar"). Triggers whether or not the deleted
      //     card was the pinned one — what matters is that no card is
      //     left to charge from.
      if (user != null && currentTenantId != null) {
        final stateRef = FirebaseFirestore.instance
            .collection('users')
            .doc(user.uid)
            .collection('tenantState')
            .doc(currentTenantId);
        try {
          if (shouldDisableAutoEmpty) {
            await stateRef.set({
              'autoEmptyFrequency': 'manual',
              'autoEmptyNextRunAt': FieldValue.delete(),
              'autoEmptyPaymentMethodId': FieldValue.delete(),
              'autoEmptyTopOffEnabled': false,
              'updatedAt': FieldValue.serverTimestamp(),
            }, SetOptions(merge: true));
          } else if (shouldSwitchAutoEmpty) {
            final newDefaultId = newDefault?['id'] as String?;
            if (newDefaultId != null && newDefaultId.isNotEmpty) {
              await stateRef.set({
                'autoEmptyPaymentMethodId': newDefaultId,
                'updatedAt': FieldValue.serverTimestamp(),
              }, SetOptions(merge: true));
            }
          }
        } catch (_) {
          // Swallow — the card was already deleted on Stripe + Firestore.
          // Worst case: state.autoEmpty* fields stay as-is and the cron
          // skips with no_saved_card on the next tick.
        }
      }
      // Round-7 regression fix: sync Hive cache BEFORE the network reload
      // so a failed _loadCards() doesn't leave the deleted card sitting in
      // cache. Optimistic UI already removed it from _cards; mirror to disk.
      final uidForCache = ref.read(firebaseAuthProvider).currentUser?.uid;
      final tidForCache = ref.read(userProfileProvider).valueOrNull?['tenantId'] as String?;
      if (uidForCache != null) {
        await HiveCache.instance.saveSavedCards(
          uid: uidForCache,
          tenantId: tidForCache,
          cards: _cards,
          defaultPmId: _defaultPaymentMethodId,
        );
      }
      // Skip the autoSetDefault round-trip — server already promoted.
      // Round-9 regression fix: silent reload — the optimistic UI already
      // reflects the deleted card, so a full-screen loading flash on top
      // of an already-correct list just looks buggy.
      await _loadCards(silent: true);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr.cardDeleted)),
      );
    } on FirebaseFunctionsException catch (e) {
      if (!mounted) return;
      // Roll back the optimistic UI so the card reappears — otherwise the
      // donor sees a "deleted" card that still exists in Stripe.
      setState(() {
        _cards = previousCards;
        _defaultPaymentMethodId = previousDefault;
      });
      // failed-precondition is thrown by deletePaymentMethod when the user
      // tries to remove their last card while an active subscription /
      // auto-empty still depends on it — the CF's Spanish message is the
      // most helpful thing to show verbatim.
      if (e.code == 'failed-precondition' && (e.message?.isNotEmpty ?? false)) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.message!)),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr.errorLoadingCards)),
        );
        // Resync from the source of truth in case the CF partially succeeded.
        await _loadCards(silent: true);
      }
    } catch (e) {
      if (!mounted) return;
      // Roll back optimistic removal + resync from the CF.
      setState(() {
        _cards = previousCards;
        _defaultPaymentMethodId = previousDefault;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr.errorLoadingCards)),
      );
      await _loadCards(silent: true);
    } finally {
      if (mounted) setState(() => _processing = false);
    }
  }


  // Brand-tinted gradient stops so each card visually matches its issuer
  // (Visa = navy/blue, Mastercard = red→orange, Amex = teal, etc.).
  // Returns (top-left color, bottom-right color).
  // Inline SVGs of the iconic brand marks. Stored as Dart strings so we
  // don't need a separate assets/ folder for 6 small files. Each brand
  // pairs with a bg color so the logo box matches the visual identity
  // (Mastercard black, Visa navy, etc.) — see _brandBg().
  //
  // Visa wordmark — public path-data representation of the Visa logo
  // (single-color white, italic, V-I-S-A). The path comes from a clean
  // single-path rendering of the wordmark; scales perfectly and reads
  // as the real Visa mark.
  static const _svgVisa = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <path fill="#FFFFFF" d="M9.112 8.262L5.97 15.758H3.92L2.374 9.775c-.094-.368-.175-.503-.461-.658C1.447 8.864.677 8.627 0 8.479l.046-.217h3.3a.904.904 0 01.894.764l.817 4.338 2.018-5.102zm8.033 5.049c.008-1.979-2.736-2.088-2.717-2.972.006-.269.262-.555.822-.628a3.66 3.66 0 011.913.336l.34-1.59a5.207 5.207 0 00-1.814-.333c-1.917 0-3.266 1.02-3.278 2.479-.012 1.079.963 1.68 1.698 2.04.756.367 1.01.603 1.006.931-.005.504-.602.725-1.16.734-.975.015-1.54-.263-1.992-.473l-.351 1.642c.453.208 1.289.39 2.156.398 2.037 0 3.37-1.006 3.377-2.564m5.061 2.447H24l-1.565-7.496h-1.656a.883.883 0 00-.826.55l-2.909 6.946h2.036l.405-1.12h2.488zm-2.163-2.656l1.02-2.815.588 2.815zm-8.16-4.84l-1.603 7.496H8.34l1.605-7.496z"/>
</svg>''';
  static const _svgMastercard = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 152 96">
  <circle cx="58" cy="48" r="40" fill="#EB001B"/>
  <circle cx="94" cy="48" r="40" fill="#F79E1B"/>
  <path d="M76,16.5 a40 40 0 0 1 0 63 a40 40 0 0 1 0 -63" fill="#FF5F00"/>
</svg>''';
  static const _svgAmex = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 36">
  <text x="50" y="25" text-anchor="middle" fill="#FFFFFF"
        font-family="Helvetica, Arial, sans-serif" font-weight="900"
        font-size="20" letter-spacing="1">AMEX</text>
</svg>''';
  static const _svgDiscover = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 130 30">
  <text x="65" y="22" text-anchor="middle" fill="#FFFFFF"
        font-family="Helvetica, Arial, sans-serif" font-weight="800"
        font-size="18" letter-spacing="1">DISCOVER</text>
</svg>''';
  static const _svgJcb = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 30">
  <text x="30" y="22" text-anchor="middle" fill="#FFFFFF"
        font-family="Helvetica, Arial, sans-serif" font-weight="900"
        font-size="20" letter-spacing="0.5">JCB</text>
</svg>''';
  static const _svgDinersClub = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 90 30">
  <text x="45" y="22" text-anchor="middle" fill="#FFFFFF"
        font-family="Helvetica, Arial, sans-serif" font-weight="800"
        font-size="16" letter-spacing="0.5">DINERS</text>
</svg>''';

  // Background color for the brand box — matches each brand's primary
  // identity (Visa = navy, Mastercard = black, Amex = blue, etc.).
  Color _brandBg(String brand) {
    switch (brand.toLowerCase()) {
      case 'apple_pay':
        return const Color(0xFF000000);
      case 'visa':
        return const Color(0xFF1A1F71);
      case 'mastercard':
        return const Color(0xFF111827);
      case 'amex':
        return const Color(0xFF016FD0);
      case 'discover':
        return const Color(0xFFFF6000);
      case 'jcb':
        return const Color(0xFF0E4C92);
      case 'dinersclub':
        return const Color(0xFF0079BE);
      default:
        return const Color(0xFF374151);
    }
  }

  // Renders the brand mark inside the box. Visa is a custom Text widget
  // (its iconic italic wordmark looks better in real text than as a
  // text-rendered SVG). Mastercard is the iconic two-circle logo via
  // inline SVG. Other brands use simplified white wordmark SVGs.
  Widget _brandLogoFor(String brand) {
    switch (brand.toLowerCase()) {
      case 'apple_pay':
        return const Icon(Icons.apple, color: Colors.white, size: 18);
      case 'visa':
        return SvgPicture.string(_svgVisa, width: 34, height: 22);
      case 'mastercard':
        return SvgPicture.string(_svgMastercard, width: 24, height: 16);
      case 'amex':
        return SvgPicture.string(_svgAmex, width: 28, height: 12);
      case 'discover':
        return SvgPicture.string(_svgDiscover, width: 32, height: 10);
      case 'jcb':
        return SvgPicture.string(_svgJcb, width: 22, height: 12);
      case 'dinersclub':
        return SvgPicture.string(_svgDinersClub, width: 28, height: 10);
      default:
        return const Icon(Icons.credit_card, color: Colors.white, size: 18);
    }
  }

  String _brandLabel(String brand) {
    const labels = {
      'visa': 'Visa',
      'mastercard': 'Mastercard',
      'amex': 'Amex',
      'discover': 'Discover',
      'jcb': 'JCB',
      'unionpay': 'UnionPay',
      'dinersclub': 'Diners',
      'apple_pay': 'Apple Pay',
    };
    return labels[brand.toLowerCase()] ?? brand;
  }

  /// Informational row for a digital wallet (Google Pay / Apple Pay).
  /// Wallets show automatically inside PaymentSheet at payment time, so the
  /// row exists to tell the donor "yes, this is available too." Tapping
  /// opens a small detail page that explains how the wallet integrates with
  /// the donation flow + the off-session limitation for auto-empty.
  Widget _buildWalletTile(_WalletKind kind) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => _WalletInfoPage(kind: kind)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          children: [
            _walletBadge(kind),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                kind == _WalletKind.applePay ? 'Apple Pay' : 'Google Pay',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: cs.onSurface,
                ),
              ),
            ),
            Icon(Icons.chevron_right, color: cs.onSurfaceVariant),
          ],
        ),
      ),
    );
  }

  static Widget _walletBadge(_WalletKind kind) {
    return Container(
      width: 40,
      height: 28,
      decoration: BoxDecoration(
        color: kind == _WalletKind.applePay ? Colors.black : Colors.white,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: Colors.black.withValues(alpha: 0.18),
          width: 1,
        ),
      ),
      alignment: Alignment.center,
      child: kind == _WalletKind.applePay
          ? const Icon(Icons.apple, color: Colors.white, size: 18)
          : SvgPicture.string(_svgGoogleG, width: 18, height: 18),
    );
  }

  Widget _buildCardTile({
    required String pmId,
    required String brand,
    required String last4,
    required int expMonth,
    required int expYear,
    required bool isDefault,
    required String? nickname,
    required S tr,
  }) {
    final cs = Theme.of(context).colorScheme;
    final mm = expMonth.toString().padLeft(2, '0');
    final yy = expYear.toString().padLeft(4, '0').substring(2);

    return InkWell(
      onTap: () => _showCardActionsSheet(pmId, brand, last4, isDefault, nickname, tr),
      borderRadius: BorderRadius.circular(12),
      child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          // Brand logo box — bg matches the brand identity (Visa navy,
          // Mastercard black, etc.) with the iconic mark inside. The
          // border uses white-with-alpha so it's clearly visible in
          // dark mode against Mastercard/JCB's near-black bg, while
          // staying subtle in light mode (white scrim over a dark box
          // reads as a soft halo, not an outline).
          Container(
            width: 40,
            height: 28,
            decoration: BoxDecoration(
              color: _brandBg(brand),
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.18),
                width: 1,
              ),
            ),
            alignment: Alignment.center,
            child: _brandLogoFor(brand),
          ),
          const SizedBox(width: 12),
          // Title + subtitle
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text.rich(
                  TextSpan(
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                    children: [
                      TextSpan(text: '${_brandLabel(brand)} '),
                      // 4 bullets (U+2022) — same visual weight as a
                      // typical card mask but already vertically centered
                      // in the system font, so we don't need the prior
                      // WidgetSpan + Transform.translate(0, 3) hack that
                      // was correcting for asterisks riding the cap-height.
                      const TextSpan(text: '••••'),
                      TextSpan(
                        text: ' $last4',
                        style: const TextStyle(
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      if (nickname != null && nickname.isNotEmpty)
                        TextSpan(
                          text: ' ($nickname)',
                          style: TextStyle(
                            fontWeight: FontWeight.w500,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$mm/$yy',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: cs.onSurfaceVariant,
                    fontWeight: FontWeight.w400,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          // Default-card indicator → green tick (matches the auto-empty
          // card row treatment; the word "Predeterminada" was eating
          // horizontal space and felt redundant once the visual is set).
          if (isDefault) ...[
            Tooltip(
              message: tr.cardDefault,
              child: Icon(Icons.check, color: AppTokens.primaryBlue, size: 22),
            ),
            const SizedBox(width: 6),
          ],
          Padding(
            // Round-6 audit fix: EdgeInsetsDirectional flips in RTL so the
            // 8px "start" spacing lands on the correct visual side in HE.
            // Chevron is also directional to point the reading way.
            padding: const EdgeInsetsDirectional.only(end: 4, start: 8),
            child: Icon(
              Directionality.of(context) == TextDirection.rtl
                  ? Icons.chevron_left_rounded
                  : Icons.chevron_right_rounded,
              color: cs.onSurfaceVariant,
              size: 22,
            ),
          ),
        ],
      ),
    ),
    );
  }

  /// Prompt the user for a nickname (e.g. "BBVA", "Empresa") to display
  /// alongside this card. Empty input clears any existing nickname.
  Future<void> _promptNickname(String pmId, {required String? initial}) async {
    final tr = S.of(context);
    final ctrl = TextEditingController(text: initial ?? '');
    String? result;
    try {
      result = await showKeyboardSafeSheet<String?>(
        context: context,
        builder: (ctx, _) {
          final cs = Theme.of(ctx).colorScheme;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Text(
                tr.cardNicknameTitle,
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                tr.cardNicknameHint,
                style: TextStyle(color: cs.onSurfaceVariant, fontSize: 14),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: ctrl,
                autofocus: true,
                maxLength: 60,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => Navigator.pop(ctx, ctrl.text.trim()),
                decoration: InputDecoration(
                  hintText: tr.cardNicknamePlaceholder,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(color: AppTokens.primaryBlue, width: 2),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, null),
                    style: TextButton.styleFrom(foregroundColor: cs.onSurfaceVariant),
                    child: Text(tr.skip),
                  ),
                  const Spacer(),
                  ElevatedButton(
                    onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppTokens.primaryBlue,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    child: Text(tr.add),
                  ),
                ],
              ),
            ],
          );
        },
      );
    } finally {
      Future.delayed(const Duration(milliseconds: 400), ctrl.dispose);
    }

    if (result == null || !mounted) return;
    try {
      final callable = FirebaseFunctions.instance
          .httpsCallable('setPaymentMethodNickname');
      await callable.call({'paymentMethodId': pmId, 'nickname': result});
      if (!mounted) return;
      await _loadCards();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(S.of(context).errorLoadingCards)),
      );
    }
  }

  // Bottom sheet with card actions (set as default + delete). Replaces
  // the old kebab popup so the row tap surface is bigger and the chevron
  // pattern matches the wallet-style reference.
  void _showCardActionsSheet(
    String pmId,
    String brand,
    String last4,
    bool isDefault,
    String? currentNickname,
    S tr,
  ) {
    final cs = Theme.of(context).colorScheme;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: cs.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: cs.outlineVariant,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
              child: Row(
                children: [
                  Text(
                    '${_brandLabel(brand)} •••• $last4',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            if (!isDefault)
              ListTile(
                leading: Icon(Icons.star_outline, color: AppTokens.primaryBlue),
                title: Text(tr.setAsDefault),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _setDefault(pmId);
                },
              ),
            ListTile(
              leading: Icon(Icons.edit_outlined, color: AppTokens.primaryBlue),
              title: Text(currentNickname != null && currentNickname.isNotEmpty
                  ? tr.cardNicknameEditAction
                  : tr.cardNicknameAddAction),
              onTap: () {
                Navigator.pop(sheetCtx);
                _promptNickname(pmId, initial: currentNickname);
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.red),
              title: Text(
                tr.deleteCard,
                style: const TextStyle(color: Colors.red),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                _deleteCard(pmId);
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tr = S.of(context);
    const actionColor = AppTokens.primaryBlue;

    // BUG #20 fix: reactively pick up default PM changes from tenantState
    // stream (e.g. another device set a new default, or setDefault CF
    // completed after Hive cache was seeded). Falls back to the local
    // `_defaultPaymentMethodId` field (seeded from CF/Hive) when the
    // tenantState stream hasn't emitted yet.
    final tenantStateStream = ref.watch(tenantStateProvider).valueOrNull;
    final liveDefaultPmId =
        (tenantStateStream?['stripeConnectDefaultPaymentMethodId'] as String?)?.trim();
    final effectiveDefaultPmId =
        (liveDefaultPmId != null && liveDefaultPmId.isNotEmpty)
            ? liveDefaultPmId
            : _defaultPaymentMethodId;

    return Scaffold(
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Error banner — shown only when load failed, non-blocking
            if (!_loading && _error != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: Colors.red.shade50,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.red.shade200),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.error_outline, size: 18, color: Colors.red.shade700),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          tr.errorLoadingCards,
                          style: TextStyle(fontSize: 13, color: Colors.red.shade700),
                        ),
                      ),
                      TextButton(
                        onPressed: _loadCards,
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(tr.retry, style: TextStyle(color: Colors.red.shade700, fontSize: 13)),
                      ),
                    ],
                  ),
                ),
              ),

            // Card list / loading / empty state
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : Builder(builder: (context) {
                          // Show Google Pay only on Android, Apple Pay only
                          // on iOS — those are the only platforms where the
                          // respective wallet actually surfaces inside
                          // PaymentSheet, so listing the wrong one would
                          // mislead the user.
                          //
                          // En iPhone con "Agregar Apple Pay" disponible la
                          // fila informativa de Apple Pay se oculta: el Apple
                          // Pay guardado ya aparece en la lista y la fila
                          // quedaba como un Apple Pay repetido que no hace
                          // nada (feedback de prueba en TestFlight 1.0.19).
                          final wallets = <_WalletKind>[
                            if (!kIsWeb && Platform.isAndroid) _WalletKind.googlePay,
                            if (!kIsWeb &&
                                Platform.isIOS &&
                                !StripeService.canSaveApplePay)
                              _WalletKind.applePay,
                          ];
                          return RefreshIndicator(
                            // silent:true so RefreshIndicator's own spinner is
                            // the only loading affordance — flipping _loading
                            // would swap the ListView for a full-page spinner
                            // and unmount the RefreshIndicator mid-swipe.
                            onRefresh: () async {
                              await _loadCards(silent: true);
                            },
                            child: ListView.separated(
                            physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                          itemCount: _cards.length + wallets.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 18,
                            thickness: 1,
                            color: Theme.of(context).brightness == Brightness.dark
                                ? Colors.white.withValues(alpha: 0.08)
                                : Colors.grey.shade200,
                          ),
                          itemBuilder: (context, index) {
                            if (index >= _cards.length) {
                              return _buildWalletTile(wallets[index - _cards.length]);
                            }
                            final card = _cards[index];
                            final pmId = card['id'] as String;
                            final brand = cardDisplayBrand(card);
                            final last4 = card['last4'] as String? ?? '••••';
                            final expMonth = (card['expMonth'] as num?)?.toInt() ?? 0;
                            final expYear = (card['expYear'] as num?)?.toInt() ?? 0;
                            // BUG #20 fix: use live default from
                            // tenantStateProvider stream (falls back to
                            // local state seeded from CF/Hive) so remote
                            // changes reflect immediately.
                            final isDefault = pmId == effectiveDefaultPmId;
                            final nickname = card['nickname'] as String?;
                            return _buildCardTile(
                              pmId: pmId,
                              brand: brand,
                              last4: last4,
                              expMonth: expMonth,
                              expYear: expYear,
                              isDefault: isDefault,
                              nickname: nickname,
                              tr: tr,
                            );
                          },
                        ),
                      );
                        }),
            ),

            // Add card: reactivated on both platforms in Stage 5.
            //   Native → flutter_stripe PaymentSheet in SetupIntent mode
            //   Web    → Stripe Elements inline via showWebCardSetupSheet
            // iPhone: Apple Pay guardado para el vaciado automático, arriba
            // del botón de tarjeta. Negro con el logo, como pide Apple.
            if (StripeService.canSaveApplePay)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: SizedBox(
                  height: 50,
                  child: ElevatedButton.icon(
                    onPressed: (_processing || _loading)
                        ? null
                        : () => _addCard(applePay: true),
                    icon: const Icon(Icons.apple),
                    label: Text(
                      tr.addApplePay,
                      style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.black,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 20),
              child: SizedBox(
                height: 50,
                child: ElevatedButton.icon(
                  onPressed: (_processing || _loading) ? null : _addCard,
                  icon: _processing
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                        )
                      : const Icon(Icons.add_card_outlined),
                  label: Text(
                    tr.addCard,
                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: actionColor,
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _WalletKind { googlePay, applePay }

/// Detail page shown when the donor taps the Google Pay / Apple Pay row in
/// Métodos de pago. Mirrors the simple Uber/Stripe-style explainer: title,
/// big wallet badge in the top-right, body copy describing how the wallet
/// works in this app + the auto-empty caveat.
class _WalletInfoPage extends StatelessWidget {
  const _WalletInfoPage({required this.kind});

  final _WalletKind kind;

  @override
  Widget build(BuildContext context) {
    final tr = S.of(context);
    final cs = Theme.of(context).colorScheme;
    final title = kind == _WalletKind.applePay ? 'Apple Pay' : 'Google Pay';
    final body = kind == _WalletKind.applePay
        ? tr.walletApplePayBody
        : tr.walletGooglePayBody;
    return Scaffold(
      appBar: AppBar(
        // The Métodos de pago shell already renders a back arrow above this
        // screen; suppress the auto-implied one here to avoid two stacked
        // arrows (Flutter would otherwise inject one because the route can
        // pop).
        automaticallyImplyLeading: false,
        toolbarHeight: 0,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 32,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  // Larger version of the same wallet badge used in the row.
                  Container(
                    width: 60,
                    height: 60,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: cs.surface,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: AppTokens.border),
                    ),
                    child: kind == _WalletKind.applePay
                        ? const Icon(Icons.apple, color: Colors.black, size: 32)
                        : SvgPicture.string(_svgGoogleG, width: 32, height: 32),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              Text(
                body,
                style: TextStyle(
                  fontSize: 15,
                  height: 1.5,
                  color: cs.onSurface,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Official multi-color Google "G" mark — yellow / red / green / blue arcs.
/// Used inside the Google Pay row badge in the saved-cards list.
const String _svgGoogleG = '''
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48">
  <path fill="#FFC107" d="M43.611,20.083H42V20H24v8h11.303c-1.649,4.657-6.08,8-11.303,8c-6.627,0-12-5.373-12-12c0-6.627,5.373-12,12-12c3.059,0,5.842,1.154,7.961,3.039l5.657-5.657C34.046,6.053,29.268,4,24,4C12.955,4,4,12.955,4,24c0,11.045,8.955,20,20,20c11.045,0,20-8.955,20-20C44,22.659,43.862,21.35,43.611,20.083z"/>
  <path fill="#FF3D00" d="M6.306,14.691l6.571,4.819C14.655,15.108,18.961,12,24,12c3.059,0,5.842,1.154,7.961,3.039l5.657-5.657C34.046,6.053,29.268,4,24,4C16.318,4,9.656,8.337,6.306,14.691z"/>
  <path fill="#4CAF50" d="M24,44c5.166,0,9.86-1.977,13.409-5.192l-6.19-5.238C29.211,35.091,26.715,36,24,36c-5.202,0-9.619-3.317-11.283-7.946l-6.522,5.025C9.505,39.556,16.227,44,24,44z"/>
  <path fill="#1976D2" d="M43.611,20.083H42V20H24v8h11.303c-0.792,2.237-2.231,4.166-4.087,5.571c0.001-0.001,0.002-0.001,0.003-0.002l6.19,5.238C36.971,39.205,44,34,44,24C44,22.659,43.862,21.35,43.611,20.083z"/>
</svg>
''';
