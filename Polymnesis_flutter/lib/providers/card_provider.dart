import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import '../models/models.dart';
import '../services/services.dart';
import '../constants.dart';

/// Une question réellement importée (carte créée ou indice ajouté), pour
/// pouvoir afficher le détail des questions importées à l'utilisateur.
/// Nature d'une question rencontrée pendant l'import.
enum ImportKind {
  created, // nouvelle carte créée
  triggerAdded, // indice ajouté à une carte existante
  alreadyPresent, // question déjà présente (rien de nouveau)
}

enum SyncConnectionStatus { disabled, connected, disconnected }

class ImportedQuestion {
  final String answer;
  final String question;
  final ImportKind kind;

  const ImportedQuestion({
    required this.answer,
    required this.question,
    required this.kind,
  });
}

/// Résultat d'un import depuis "La Table des Savoirs".
class LtdsImportResult {
  final int cardsCreated;
  final int triggersAdded;
  final int acceptedAnswersAdded; // variantes ajoutées à des cartes existantes
  final int questionsFound;
  final int daysRequested;
  final List<int> daysWithData;
  final List<int> daysWithoutData; // jours demandés mais sans historique (404)
  final List<String> errors;

  /// Détail des questions importées (carte créée ou indice ajouté).
  final List<ImportedQuestion> imported;

  LtdsImportResult({
    this.cardsCreated = 0,
    this.triggersAdded = 0,
    this.acceptedAnswersAdded = 0,
    this.questionsFound = 0,
    this.daysRequested = 0,
    this.daysWithData = const [],
    this.daysWithoutData = const [],
    this.errors = const [],
    this.imported = const [],
  });

  /// Message à afficher à l'utilisateur, le plus précis possible.
  String get summary {
    final buf = StringBuffer();
    if (questionsFound > 0) {
      buf.write(
        '$cardsCreated carte(s) créée(s), '
        '$triggersAdded indice(s) ajouté(s).',
      );
      if (acceptedAnswersAdded > 0) {
        buf.write(' $acceptedAnswersAdded variante(s) de réponse ajoutée(s).');
      }
    } else {
      buf.write('Aucune question importée.');
    }
    if (daysWithoutData.isNotEmpty) {
      buf.write(
        ' Pas d\'historique pour le(s) jour(s) '
        '${daysWithoutData.join(', ')} — tu ne les as pas (encore) joués.',
      );
    }
    if (errors.isNotEmpty) {
      buf.write(' ${errors.length} erreur(s) : ${errors.first}');
    }
    return buf.toString();
  }
}

/// Provider principal pour la gestion des cartes et de la synchronisation
class CardProvider extends ChangeNotifier with WidgetsBindingObserver {
  CardProvider({
    CardSyncClient? syncClient,
    Future<bool> Function(List<FlashCard>)? upsertPendingReviews,
    Stream<List<ConnectivityResult>>? connectivityChanges,
  }) : _syncClient = syncClient ?? const SupabaseCardSyncClient(),
       _upsertPendingReviews = upsertPendingReviews,
       _connectivityChanges = connectivityChanges;

  final CardSyncClient _syncClient;
  final Future<bool> Function(List<FlashCard>)? _upsertPendingReviews;
  final Stream<List<ConnectivityResult>>? _connectivityChanges;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  bool _observingLifecycle = false;
  int _connectionCheckGeneration = 0;

  List<FlashCard> _cards = [];
  SyncCredentials _syncCredentials = SyncCredentials();
  LeitnerSettings _leitnerSettings = LeitnerSettings();
  LtdsSettings _ltdsSettings = LtdsSettings();
  bool _isSyncing = false;
  bool _syncError = false;
  bool _isInitialized = false;
  SyncConnectionStatus _connectionStatus = SyncConnectionStatus.disabled;
  FlashCard? _editingCard;

  // Tableau "jours importés" (issue #7) — calculé depuis l'archive Supabase.
  List<DayImportStatus> _importedDays = const [];
  int? _importedDaysAt; // date du dernier calcul (ms epoch)
  bool _loadingImportedDays = false;

  // Dates de dernière modification des réglages (ms epoch), pour l'arbitrage
  // « le plus récent gagne » de la sync des réglages (#42). 0 = jamais modifié.
  int _leitnerUpdatedAt = 0;
  int _ltdsUpdatedAt = 0;
  DateTime? _cardsSyncCursor;

  // Getters
  List<FlashCard> get cards =>
      List.unmodifiable(_cards.where((card) => card.deletedAt == null));
  List<CardEvent> get pendingReviewEvents {
    final events =
        _cards
            .expand((card) => card.history)
            .where((event) => event.pendingManualSync)
            .toList()
          ..sort((a, b) => a.at.compareTo(b.at));
    return List.unmodifiable(events);
  }

  int get pendingReviewCount => pendingReviewEvents.length;
  SyncCredentials get syncCredentials => _syncCredentials;
  LeitnerSettings get leitnerSettings => _leitnerSettings;
  LtdsSettings get ltdsSettings => _ltdsSettings;
  bool get isSyncing => _isSyncing;
  bool get syncError => _syncError;
  bool get isInitialized => _isInitialized;
  SyncConnectionStatus get connectionStatus => _connectionStatus;
  FlashCard? get editingCard => _editingCard;
  int get cardCount => _cards.where((card) => card.deletedAt == null).length;
  List<DayImportStatus> get importedDays => List.unmodifiable(_importedDays);
  bool get loadingImportedDays => _loadingImportedDays;
  DateTime? get importedDaysComputedAt => _importedDaysAt == null
      ? null
      : DateTime.fromMillisecondsSinceEpoch(_importedDaysAt!);

  /// Initialise le provider avec les données stockées
  Future<void> initialize() async {
    await StorageService.initialize();

    // Charger les cartes
    _cards = StorageService.loadCards();
    if (_cards.isEmpty) {
      _cards = List.from(initialCards);
      await StorageService.saveCards(_cards);
    }

    // Charger les credentials de sync
    _syncCredentials = StorageService.loadSyncCredentials();
    _cardsSyncCursor = StorageService.loadCardsSyncCursor(_syncCredentials.url);
    _startConnectionMonitoring();

    // Charger les paramètres Leitner
    _leitnerSettings = StorageService.loadLeitnerSettings();

    // Charger les paramètres d'import "La Table des Savoirs"
    _ltdsSettings = StorageService.loadLtdsSettings();

    // Charger les horloges des réglages (sync des réglages, #42)
    final (leitnerAt, ltdsAt) = StorageService.loadSettingsStamps();
    _leitnerUpdatedAt = leitnerAt;
    _ltdsUpdatedAt = ltdsAt;

    // Charger le tableau "jours importés" mis en cache (issue #7)
    final (days, at) = StorageService.loadImportedDays();
    _importedDays = days;
    _importedDaysAt = at;

    // Initialiser Supabase si configuré
    if (_syncCredentials.enabled && _syncCredentials.isConfigured) {
      await _syncClient.reinitialize(_syncCredentials);
      await performSync();
    }

    // Reconstituer l'événement d'origine des cartes antérieures à l'historique
    // (après la sync, pour tenir compte des cartes redescendues du cloud).
    await backfillOrigins();

    _isInitialized = true;
    notifyListeners();
  }

  /// Donne à chaque carte un premier événement daté de son [FlashCard.createdAt]
  /// réel, pour les cartes créées avant l'arrivée de l'historique.
  ///
  /// - `acceptedAnswers` non vide ⇒ `imported` (seul l'import LTDS remplit ce
  ///   champ, donc l'origine est certaine) ;
  /// - sinon ⇒ `added`, libellé neutre : des cartes ont été importées AVANT
  ///   l'arrivée des réponses acceptées, les dire « créées à la main » serait faux.
  ///
  /// Si une carte marquée `added` gagne plus tard des réponses acceptées (via un
  /// ré-import), son événement d'origine est **promu** en `imported` sans perdre
  /// sa date. Seul cet événement synthétique est modifiable : le véritable
  /// historique de révisions n'est jamais retouché. Idempotent.
  Future<void> backfillOrigins() async {
    final changed = <FlashCard>[];

    for (var i = 0; i < _cards.length; i++) {
      final card = _cards[i];
      final isImported = card.acceptedAnswers.isNotEmpty;

      if (card.history.isEmpty) {
        _cards[i] = card.copyWith(
          history: [
            CardEvent(
              type: isImported ? CardEventType.imported : CardEventType.added,
              fromBox: 1,
              toBox: 1,
              at: card.createdAt,
            ),
          ],
        );
        changed.add(_cards[i]);
        continue;
      }

      // Promotion `added` -> `imported` quand les variantes arrivent après coup.
      final first = card.history.first;
      if (first.type == CardEventType.added && isImported) {
        final promoted = [
          CardEvent(
            type: CardEventType.imported,
            fromBox: first.fromBox,
            toBox: first.toBox,
            at: first.at, // on conserve la vraie date
          ),
          ...card.history.skip(1),
        ];
        _cards[i] = card.copyWith(history: promoted);
        changed.add(_cards[i]);
      }
    }

    if (changed.isEmpty) return; // rien à faire : aucune écriture inutile

    await StorageService.saveCards(_cards);
    if (_syncCredentials.enabled) {
      final synced = await _syncClient.upsertCards(changed);
      if (!synced) _syncError = true;
    }
    notifyListeners();
  }

  /// Cartes de démo par défaut, indexées par id (pour la détection "pristine").
  static final Map<String, FlashCard> _seedById = {
    for (final c in initialCards) c.id: c,
  };

  /// Vrai si [c] est une carte de démo NON modifiée (à ne pas pousser au cloud).
  bool _isPristineSeed(FlashCard c) {
    if (c.deletedAt != null) return false;
    if (c.history.any((event) => event.pendingManualSync)) return false;
    final seed = _seedById[c.id];
    if (seed == null) return false;
    return seed.answer == c.answer && listEquals(seed.triggers, c.triggers);
  }

  bool _hasPendingReviews(FlashCard card) =>
      card.history.any((event) => event.pendingManualSync);

  /// Réconcilie local ⇄ Supabase sans envoyer les révisions en attente.
  Future<void> performSync() async {
    if (!_syncCredentials.enabled || !_syncCredentials.isConfigured) {
      _setConnectionStatus(SyncConnectionStatus.disabled);
      return;
    }
    if (!_syncClient.isReady) {
      _syncError = true;
      _setConnectionStatus(SyncConnectionStatus.disconnected);
      notifyListeners();
      return;
    }

    _isSyncing = true;
    _syncError = false;
    notifyListeners();

    try {
      // Re-scan from this instant next time so writes arriving during this pass
      // are included by the inclusive remote query.
      final syncStartedAt = DateTime.now().toUtc();
      final cursor = _cardsSyncCursor;
      final remoteCards = await _syncClient.fetchRemoteCards(
        updatedSince: cursor,
      );
      if (remoteCards != null) {
        _setConnectionStatus(SyncConnectionStatus.connected);
        final localSnapshot = List<FlashCard>.from(_cards);
        final isFullSync = cursor == null;
        final remoteById = {for (final card in remoteCards) card.id: card};
        final remoteEventIds = remoteCards
            .expand((card) => card.history)
            .map((event) => event.eventId)
            .whereType<String>()
            .toSet();
        final localCandidates = isFullSync
            ? localSnapshot
            : _incrementalLocalCandidates(localSnapshot, remoteCards, cursor);
        final pendingByCardId = <String, List<CardEvent>>{};
        final localForSync = localCandidates.map((card) {
          final pending = card.history
              .where((event) => event.pendingManualSync)
              .toList();
          if (pending.isEmpty) return card;

          final waiting = pending
              .where((event) => !remoteEventIds.contains(event.eventId))
              .toList();
          final alreadySynced = pending
              .where((event) => remoteEventIds.contains(event.eventId))
              .map((event) => event.copyWith(pendingManualSync: false));
          final history = [
            ...card.history.where((event) => !event.pendingManualSync),
            ...alreadySynced,
          ];
          final remote = remoteById[card.id];

          if (waiting.isEmpty) {
            return card.copyWith(history: history);
          }

          pendingByCardId[card.id] = waiting;
          final firstPending = waiting.first;
          return card.copyWith(
            leitnerBox: remote?.leitnerBox ?? firstPending.fromBox,
            nextReviewAt:
                remote?.nextReviewAt ??
                firstPending.previousNextReviewAt ??
                card.nextReviewAt,
            history: history,
          );
        }).toList();

        bool isPristineSeed(FlashCard card) =>
            !pendingByCardId.containsKey(card.id) && _isPristineSeed(card);
        final result = isFullSync
            ? reconcileCards(
                local: localForSync,
                remote: remoteCards,
                isPristineSeed: isPristineSeed,
              )
            : _reconcileIncrementalCards(
                allLocal: localSnapshot,
                localCandidates: localForSync,
                selectedLocalIds: localCandidates
                    .map((card) => card.id)
                    .toSet(),
                remote: remoteCards,
                isPristineSeed: isPristineSeed,
              );
        _cards = _restorePendingReviews(
          result.merged,
          localSnapshot,
          pendingByCardId,
        );
        await StorageService.saveCards(_cards);

        var writesSucceeded = true;
        if (result.toUpsert.isNotEmpty) {
          writesSucceeded =
              await _syncClient.upsertCards(result.toUpsert) && writesSucceeded;
        }
        // Les réglages suivent le même cycle que les cartes (#42).
        writesSucceeded =
            await _syncSettings() && writesSucceeded && !_syncError;
        if (writesSucceeded) {
          final cursorSaved = await StorageService.saveCardsSyncCursor(
            _syncCredentials.url,
            syncStartedAt,
          );
          if (cursorSaved) {
            _cardsSyncCursor = syncStartedAt;
          } else {
            _syncError = true;
          }
        }
        _syncError = _syncError || !writesSucceeded;
      } else {
        _setConnectionStatus(SyncConnectionStatus.disconnected);
        _syncError = true; // fetch a échoué (Supabase injoignable/en pause ?)
      }
    } catch (e) {
      debugPrint('Sync error: $e');
      _setConnectionStatus(SyncConnectionStatus.disconnected);
      _syncError = true;
    }

    _isSyncing = false;
    notifyListeners();
  }

  List<FlashCard> _incrementalLocalCandidates(
    List<FlashCard> local,
    List<FlashCard> remoteChanges,
    DateTime cursor,
  ) {
    final changedIds = remoteChanges.map((card) => card.id).toSet();
    final changedAnswers = remoteChanges
        .where((card) => card.deletedAt == null)
        .map((card) => FlashCard.normalizeAnswer(card.answer))
        .where((answer) => answer.isNotEmpty)
        .toSet();
    final cursorMillis = cursor.millisecondsSinceEpoch;

    return local.where((card) {
      return changedIds.contains(card.id) ||
          (card.deletedAt == null &&
              changedAnswers.contains(
                FlashCard.normalizeAnswer(card.answer),
              )) ||
          card.updatedAt >= cursorMillis;
    }).toList();
  }

  SyncResult _reconcileIncrementalCards({
    required List<FlashCard> allLocal,
    required List<FlashCard> localCandidates,
    required Set<String> selectedLocalIds,
    required List<FlashCard> remote,
    required bool Function(FlashCard card) isPristineSeed,
  }) {
    final result = reconcileCards(
      local: localCandidates,
      remote: remote,
      isPristineSeed: isPristineSeed,
    );
    final mergedById = {for (final card in result.merged) card.id: card};
    final merged = <FlashCard>[];

    for (final card in allLocal) {
      if (!selectedLocalIds.contains(card.id)) {
        merged.add(card);
        continue;
      }
      final reconciled = mergedById.remove(card.id);
      if (reconciled != null) merged.add(reconciled);
    }
    merged.addAll(mergedById.values);
    return SyncResult(merged: merged, toUpsert: result.toUpsert);
  }

  List<FlashCard> _restorePendingReviews(
    List<FlashCard> reconciled,
    List<FlashCard> localSnapshot,
    Map<String, List<CardEvent>> pendingByCardId,
  ) {
    if (pendingByCardId.isEmpty) return reconciled;
    final localById = {for (final card in localSnapshot) card.id: card};

    return reconciled.map((card) {
      final original = localById[card.id];
      final pending = pendingByCardId[card.id];
      if (original == null || pending == null || pending.isEmpty) return card;

      final events = <String, CardEvent>{
        for (final event in [...card.history, ...pending])
          event.dedupKey: event,
      }.values.toList()..sort((a, b) => a.at.compareTo(b.at));
      return card.copyWith(
        leitnerBox: original.leitnerBox,
        nextReviewAt: original.nextReviewAt,
        history: events,
      );
    }).toList();
  }

  /// Envoie les révisions après confirmation explicite de l'utilisateur.
  Future<bool> syncPendingReviews() async {
    if (pendingReviewEvents.isEmpty) return true;
    if (!_syncCredentials.enabled ||
        (!_syncClient.isReady && _upsertPendingReviews == null) ||
        _isSyncing) {
      _syncError = true;
      notifyListeners();
      return false;
    }

    _isSyncing = true;
    _syncError = false;
    notifyListeners();

    var succeeded = false;
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      final pendingCards = _cards
          .where((card) => card.history.any((event) => event.pendingManualSync))
          .map(
            (card) => card.copyWith(
              updatedAt: now > card.updatedAt ? now : card.updatedAt,
              history: card.history
                  .map(
                    (event) => event.pendingManualSync
                        ? event.copyWith(pendingManualSync: false)
                        : event,
                  )
                  .toList(),
            ),
          )
          .toList();

      var cardsToPersist = pendingCards;
      var cardsToUpload = pendingCards;
      if (_upsertPendingReviews == null) {
        final remoteCards = await _syncClient.fetchRemoteCardsByIds(
          pendingCards.map((card) => card.id).toList(),
        );
        if (remoteCards == null) {
          _syncError = true;
          return false;
        }

        final reconciliation = reconcileCards(
          local: pendingCards,
          remote: remoteCards,
        );
        cardsToPersist = reconciliation.merged;
        cardsToUpload = reconciliation.toUpsert;
      }

      succeeded = _upsertPendingReviews != null
          ? await _upsertPendingReviews(cardsToUpload)
          : cardsToUpload.isEmpty ||
                await _syncClient.upsertCards(cardsToUpload);
      if (!succeeded) {
        _syncError = true;
        return false;
      }

      final syncedById = {for (final card in cardsToPersist) card.id: card};
      _cards = _cards.map((card) => syncedById[card.id] ?? card).toList();
      await StorageService.saveCards(_cards);
    } catch (e) {
      debugPrint('Pending review sync error: $e');
      _syncError = true;
      return false;
    } finally {
      _isSyncing = false;
      notifyListeners();
    }

    return succeeded;
  }

  /// Enveloppe locale des réglages synchronisés (#42).
  SyncedSettings get _localSettings => SyncedSettings(
    leitner: _leitnerSettings,
    leitnerUpdatedAt: _leitnerUpdatedAt,
    ltds: _ltdsSettings,
    ltdsUpdatedAt: _ltdsUpdatedAt,
  );

  /// Synchronise les réglages avec la table `user_settings` : chaque section
  /// (Leitner / jeton LTDS) suit sa propre horloge, la plus récente gagne.
  Future<bool> _syncSettings() async {
    // Rétro-compat : les réglages existaient avant leurs timestamps. Un réglage
    // NON PAR DÉFAUT sans timestamp est revendiqué « modifié maintenant », pour
    // que l'appareil historique pousse ses vrais réglages au premier passage.
    // (Un état 100 % par défaut reste à 0 : rien à revendiquer — c'est ce qui
    // évite qu'une install neuve écrase les réglages d'un appareil historique.)
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_leitnerUpdatedAt == 0 && !_isDefaultLeitner(_leitnerSettings)) {
      _leitnerUpdatedAt = now;
      await StorageService.saveLeitnerStamp(now);
    }
    if (_ltdsUpdatedAt == 0 && _ltdsSettings.isConfigured) {
      _ltdsUpdatedAt = now;
      await StorageService.saveLtdsStamp(now);
    }

    final remoteResult = await _syncClient.fetchUserSettings();
    if (!remoteResult.succeeded) return false;
    final remote = remoteResult.settings;
    final local = _localSettings;

    if (remote == null) {
      // Ligne absente (première sync) : ne pousser que s'il y a quelque chose.
      if (local.leitnerUpdatedAt > 0 || local.ltdsUpdatedAt > 0) {
        return _syncClient.upsertUserSettings(local);
      }
      return true;
    }

    await applyRemoteSettings(remote);

    // Pousse le résultat si au moins une section locale était plus récente.
    if (local.newerThan(remote)) {
      return _syncClient.upsertUserSettings(local.merge(remote));
    }
    return true;
  }

  /// Applique les sections de [remote] plus récentes que l'état local.
  /// Séparé de [_syncSettings] pour être testable sans réseau.
  @visibleForTesting
  Future<void> applyRemoteSettings(SyncedSettings remote) async {
    if (remote.leitnerUpdatedAt > _leitnerUpdatedAt) {
      // Même chemin qu'une saisie : persiste + remappe les boîtes si besoin.
      await _applyLeitnerSettings(
        remote.leitner,
        stamp: remote.leitnerUpdatedAt,
      );
    }
    if (remote.ltdsUpdatedAt > _ltdsUpdatedAt) {
      _ltdsSettings = remote.ltds;
      _ltdsUpdatedAt = remote.ltdsUpdatedAt;
      await StorageService.saveLtdsSettings(remote.ltds);
      await StorageService.saveLtdsStamp(remote.ltdsUpdatedAt);
    }
  }

  static bool _isDefaultLeitner(LeitnerSettings s) =>
      listEquals(s.intervals, LeitnerSettings.defaultIntervals) &&
      s.goldenSeconds == LeitnerSettings.defaultGoldenSeconds;

  /// Ajoute ou met à jour une carte
  Future<void> saveCard(FlashCard card) async {
    final existingIndex = _cards.indexWhere((c) => c.id == card.id);
    if (existingIndex != -1 && _cards[existingIndex].deletedAt != null) return;

    // Toute écriture utilisateur horodate la carte (arbitre de sync).
    final stamped = card.copyWith(
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );

    if (existingIndex != -1) {
      _cards[existingIndex] = stamped;
    } else {
      _cards.insert(0, stamped);
    }

    await StorageService.saveCards(_cards);

    if (_syncCredentials.enabled) {
      if (_hasPendingReviews(stamped)) {
        await performSync();
      } else {
        _isSyncing = true;
        notifyListeners();
        final synced = await _syncClient.upsertCard(stamped);
        if (!synced) _syncError = true;
        _isSyncing = false;
      }
    }

    notifyListeners();
  }

  /// Crée une nouvelle carte
  Future<void> addCard({
    required FlashCardTheme theme,
    required String answer,
    required List<String> triggers,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final card = FlashCard(
      id: const Uuid().v4(),
      theme: theme,
      answer: answer.trim(),
      triggers: triggers.where((t) => t.trim().isNotEmpty).toList(),
      createdAt: now,
      history: [
        CardEvent(type: CardEventType.created, fromBox: 1, toBox: 1, at: now),
      ],
    );

    await saveCard(card);
  }

  /// Supprime une carte
  Future<void> deleteCard(String id) async {
    final index = _cards.indexWhere((card) => card.id == id);
    if (index == -1 || _cards[index].deletedAt != null) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    final deleted = _cards[index].copyWith(deletedAt: now, updatedAt: now);
    _cards[index] = deleted;
    await StorageService.saveCards(_cards);

    if (_syncCredentials.enabled) {
      if (_hasPendingReviews(deleted)) {
        await performSync();
      } else {
        _isSyncing = true;
        notifyListeners();
        final synced = await _syncClient.upsertCard(deleted);
        _isSyncing = false;
        if (!synced) _syncError = true;
      }
    }

    notifyListeners();
  }

  /// Définit la carte en cours d'édition
  void setEditingCard(FlashCard? card) {
    _editingCard = card;
    notifyListeners();
  }

  /// Réinitialise l'état d'édition
  void resetEditingCard() {
    _editingCard = null;
    notifyListeners();
  }

  /// Met à jour les credentials de synchronisation
  Future<void> updateSyncCredentials(SyncCredentials creds) async {
    _connectionCheckGeneration++;
    _syncCredentials = creds;
    _cardsSyncCursor = StorageService.loadCardsSyncCursor(creds.url);
    await StorageService.saveSyncCredentials(creds);

    if (creds.enabled && creds.isConfigured) {
      _startConnectionMonitoring();
      await _syncClient.reinitialize(creds);
      await performSync();
    } else {
      await _stopConnectionMonitoring();
      _setConnectionStatus(SyncConnectionStatus.disabled);
    }

    notifyListeners();
  }

  void _startConnectionMonitoring() {
    if (!_syncCredentials.enabled || !_syncCredentials.isConfigured) {
      _setConnectionStatus(SyncConnectionStatus.disabled);
      return;
    }

    if (!_observingLifecycle) {
      WidgetsBinding.instance.addObserver(this);
      _observingLifecycle = true;
    }
    _connectivitySubscription ??=
        (_connectivityChanges ?? Connectivity().onConnectivityChanged).listen(
          _handleConnectivityChanged,
          onError: (Object error, StackTrace stackTrace) {
            debugPrint('Connectivity monitoring error: $error');
          },
        );
  }

  void _handleConnectivityChanged(List<ConnectivityResult> results) {
    if (!_syncCredentials.enabled || !_syncCredentials.isConfigured) {
      _setConnectionStatus(SyncConnectionStatus.disabled);
      return;
    }

    final hasNetwork = results.any(
      (result) => result != ConnectivityResult.none,
    );
    if (!hasNetwork) {
      _setConnectionStatus(SyncConnectionStatus.disconnected);
      return;
    }

    unawaited(_checkSupabaseConnection());
  }

  void _setConnectionStatus(SyncConnectionStatus status) {
    if (_connectionStatus == status) return;
    _connectionStatus = status;
    notifyListeners();
  }

  Future<void> _checkSupabaseConnection() async {
    if (!_syncCredentials.enabled || !_syncCredentials.isConfigured) {
      _setConnectionStatus(SyncConnectionStatus.disabled);
      return;
    }

    final generation = ++_connectionCheckGeneration;
    final connected =
        _syncClient.isReady && await _syncClient.checkConnection();
    if (generation != _connectionCheckGeneration) return;
    _setConnectionStatus(
      connected
          ? SyncConnectionStatus.connected
          : SyncConnectionStatus.disconnected,
    );
  }

  Future<void> _stopConnectionMonitoring() async {
    if (_observingLifecycle) {
      WidgetsBinding.instance.removeObserver(this);
      _observingLifecycle = false;
    }
    await _connectivitySubscription?.cancel();
    _connectivitySubscription = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _syncCredentials.enabled &&
        _syncCredentials.isConfigured) {
      unawaited(_checkSupabaseConnection());
    }
  }

  @override
  void dispose() {
    if (_observingLifecycle) {
      WidgetsBinding.instance.removeObserver(this);
    }
    unawaited(_connectivitySubscription?.cancel());
    super.dispose();
  }

  /// Filtre les cartes par thème, boîte Leitner et terme de recherche
  List<FlashCard> filterCards({
    String? searchTerm,
    FlashCardTheme? theme,
    int? leitnerBox,
  }) {
    return _cards.where((card) {
      if (card.deletedAt != null) return false;

      // Filtre par thème
      if (theme != null && card.theme != theme) {
        return false;
      }

      // Filtre par boîte Leitner
      if (leitnerBox != null && card.leitnerBox != leitnerBox) {
        return false;
      }

      // Filtre par recherche
      if (searchTerm != null && searchTerm.isNotEmpty) {
        final search = searchTerm.toLowerCase();
        final matchesAnswer = card.answer.toLowerCase().contains(search);
        final matchesTrigger = card.triggers.any(
          (t) => t.toLowerCase().contains(search),
        );
        return matchesAnswer || matchesTrigger;
      }

      return true;
    }).toList();
  }

  /// Récupère les cartes pour une partie selon la config
  List<FlashCard> getCardsForGame(List<String> themes, int count) {
    var pool = themes.isEmpty
        ? List<FlashCard>.from(cards)
        : cards.where((c) => themes.contains(c.theme.displayName)).toList();

    pool.shuffle();
    return pool.take(count).toList();
  }

  /// Compte le nombre de cartes disponibles selon les thèmes sélectionnés
  int getCardCountForThemes(List<String> themes) {
    if (themes.isEmpty) {
      return cardCount;
    }
    return cards.where((c) => themes.contains(c.theme.displayName)).length;
  }

  // ==================== Leitner System ====================

  /// Récupère les cartes à réviser aujourd'hui (nextReviewAt <= maintenant)
  List<FlashCard> getDailyCards() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return _cards
        .where(
          (c) =>
              c.deletedAt == null &&
              c.nextReviewAt <= now &&
              c.leitnerBox <= _leitnerSettings.boxCount,
        )
        .toList()
      ..shuffle();
  }

  /// Nombre de cartes à réviser aujourd'hui
  int get dailyCardCount => getDailyCards().length;

  /// Version À JOUR de [card] depuis l'état du provider. Le daily game peut
  /// repasser une carte déjà mutée dans la même session (ré-insertion après
  /// échec) avec un snapshot périmé : muter ce snapshot écraserait la boîte ET
  /// l'historique déjà enregistrés. On repart donc toujours de la carte vivante.
  FlashCard _liveCard(FlashCard card) =>
      _cards.firstWhere((c) => c.id == card.id, orElse: () => card);

  Future<void> _saveReviewLocally(FlashCard card) async {
    final index = _cards.indexWhere((current) => current.id == card.id);
    if (index == -1 || _cards[index].deletedAt != null) return;
    _cards[index] = card;
    await StorageService.saveCards(_cards);
    notifyListeners();
  }

  CardEvent _pendingReviewEvent({
    required FlashCard card,
    required CardEventType type,
    required int toBox,
    required int at,
    List<String>? reviewedTriggers,
  }) {
    return CardEvent(
      type: type,
      fromBox: card.leitnerBox,
      toBox: toBox,
      at: at,
      eventId: const Uuid().v4(),
      cardId: card.id,
      reviewedTriggers: List.unmodifiable(reviewedTriggers ?? card.triggers),
      expectedAnswer: card.answer,
      previousNextReviewAt: card.nextReviewAt,
      pendingManualSync: true,
    );
  }

  /// Met à jour une carte après une bonne réponse
  /// [easy] = true si répondu en <10s → +2 boîtes, sinon +1
  Future<void> leitnerCorrect(
    FlashCard card, {
    bool easy = false,
    List<String>? reviewedTriggers,
  }) async {
    final live = _liveCard(card);
    if (live.deletedAt != null) return;
    final step = easy ? 2 : 1;
    final newBox = (live.leitnerBox + step).clamp(
      1,
      _leitnerSettings.boxCount + 1,
    );
    final nextReview = newBox > _leitnerSettings.boxCount
        ? DateTime.now()
              .add(const Duration(days: 365 * 10))
              .millisecondsSinceEpoch
        : _leitnerSettings.computeNextReview(newBox);

    final updated = live.copyWith(
      leitnerBox: newBox,
      nextReviewAt: nextReview,
      history: [
        ...live.history,
        _pendingReviewEvent(
          card: live,
          type: easy ? CardEventType.correctFast : CardEventType.correct,
          toBox: newBox,
          at: DateTime.now().millisecondsSinceEpoch,
          reviewedTriggers: reviewedTriggers,
        ),
      ],
    );
    await _saveReviewLocally(updated);
  }

  /// Met à jour une carte après une mauvaise réponse (recule d'une boîte).
  /// [skipped] = true si la question a été passée (plutôt que mal répondue).
  Future<void> leitnerIncorrect(
    FlashCard card, {
    bool skipped = false,
    List<String>? reviewedTriggers,
  }) async {
    final live = _liveCard(card);
    if (live.deletedAt != null) return;
    final newBox = (live.leitnerBox - 1).clamp(1, _leitnerSettings.boxCount);
    final updated = live.copyWith(
      leitnerBox: newBox,
      nextReviewAt: _leitnerSettings.computeNextReview(newBox),
      history: [
        ...live.history,
        _pendingReviewEvent(
          card: live,
          type: skipped ? CardEventType.skipped : CardEventType.wrong,
          toBox: newBox,
          at: DateTime.now().millisecondsSinceEpoch,
          reviewedTriggers: reviewedTriggers,
        ),
      ],
    );
    await _saveReviewLocally(updated);
  }

  /// Met à jour les paramètres Leitner
  Future<void> updateLeitnerSettings(LeitnerSettings settings) async {
    // Rien n'a changé : ne pas avancer l'horloge de sync pour un simple
    // ré-enregistrement (sinon il « gagnerait » contre une vraie modification
    // faite sur un autre appareil).
    final changed =
        !listEquals(settings.intervals, _leitnerSettings.intervals) ||
        settings.goldenSeconds != _leitnerSettings.goldenSeconds;

    if (changed) {
      await _applyLeitnerSettings(
        settings,
        stamp: DateTime.now().millisecondsSinceEpoch,
      );
      await _pushSettings();
    }
    notifyListeners();
  }

  /// Applique des réglages Leitner (saisie locale OU pull distant) : persiste,
  /// horodate, et REMAPPE les cartes si le nombre de boîtes change — un pull
  /// doit suivre exactement le même chemin qu'une saisie (#23), sinon des
  /// cartes resteraient dans des boîtes qui n'existent plus.
  Future<void> _applyLeitnerSettings(
    LeitnerSettings settings, {
    required int stamp,
  }) async {
    final oldCount = _leitnerSettings.boxCount;
    final newCount = settings.boxCount;

    _leitnerSettings = settings;
    _leitnerUpdatedAt = stamp;
    await StorageService.saveLeitnerSettings(settings);
    await StorageService.saveLeitnerStamp(stamp);

    if (newCount != oldCount) {
      await _remapCardsToBoxes(oldCount: oldCount, newCount: newCount);
    }
  }

  /// Pousse l'état local des réglages vers Supabase (si la sync est prête).
  Future<void> _pushSettings() async {
    if (!_syncCredentials.enabled) return;
    final synced = await _syncClient.upsertUserSettings(_localSettings);
    if (!synced) _syncError = true;
  }

  /// Replace les cartes quand le nombre de boîtes change.
  ///
  /// - Une carte **maîtrisée** le reste (elle était au-delà de l'ancienne
  ///   dernière boîte, elle passe au-delà de la nouvelle) : on ne remet jamais
  ///   en révision une carte déjà acquise.
  /// - Une carte dont la boîte **disparaît** atterrit sur la dernière boîte
  ///   avant « Maîtrisé » (ex. boîte 6 alors qu'il n'en reste que 5 -> boîte 5).
  /// - Les autres ne bougent pas.
  ///
  /// Le déplacement est tracé dans l'historique pour que le graphe reste
  /// cohérent (sinon la boîte courante ne correspondrait plus au dernier
  /// événement). La date de prochaine révision est recalculée sur la nouvelle
  /// boîte, sauf pour les cartes maîtrisées qui gardent leur échéance lointaine.
  Future<void> _remapCardsToBoxes({
    required int oldCount,
    required int newCount,
  }) async {
    final changed = <FlashCard>[];
    final now = DateTime.now().millisecondsSinceEpoch;

    for (var i = 0; i < _cards.length; i++) {
      final card = _cards[i];
      final wasMastered = card.leitnerBox > oldCount;

      final int target;
      if (wasMastered) {
        target = newCount + 1; // reste maîtrisée
      } else if (card.leitnerBox > newCount) {
        target = newCount; // sa boîte n'existe plus
      } else {
        continue; // rien à faire
      }
      if (target == card.leitnerBox) continue;

      final updated = card.copyWith(
        leitnerBox: target,
        nextReviewAt: target > newCount
            ? card
                  .nextReviewAt // maîtrisée : on garde l'échéance lointaine
            : _leitnerSettings.computeNextReview(target),
        updatedAt: now,
        history: [
          ...card.history,
          CardEvent(
            type: CardEventType.boxesResized,
            fromBox: card.leitnerBox,
            toBox: target,
            at: now,
          ),
        ],
      );
      _cards[i] = updated;
      changed.add(updated);
    }

    if (changed.isEmpty) return;

    await StorageService.saveCards(_cards);
    if (_syncCredentials.enabled) {
      if (changed.any(_hasPendingReviews) && !_isSyncing) {
        await performSync();
      } else {
        final safeChanged = changed
            .where((card) => !_hasPendingReviews(card))
            .toList();
        if (safeChanged.isNotEmpty) {
          final synced = await _syncClient.upsertCards(safeChanged);
          if (!synced) _syncError = true;
        }
      }
    }
  }

  // ==================== Import La Table des Savoirs ====================

  /// Met à jour les paramètres d'import (jeton).
  Future<void> updateLtdsSettings(LtdsSettings settings) async {
    // Le jeton est re-sauvé avant chaque import : n'avancer l'horloge de sync
    // que s'il a réellement changé.
    final changed = settings.token.trim() != _ltdsSettings.token.trim();

    _ltdsSettings = settings;
    await StorageService.saveLtdsSettings(settings);

    if (changed) {
      _ltdsUpdatedAt = DateTime.now().millisecondsSinceEpoch;
      await StorageService.saveLtdsStamp(_ltdsUpdatedAt);
      await _pushSettings();
    }
    notifyListeners();
  }

  /// (Re)calcule le tableau « jours importés » à partir de l'archive Supabase
  /// et des cartes locales, puis le met en cache. Nécessite la sync active
  /// (l'archive vit dans Supabase) ; ne touche PAS à l'API LTDS.
  Future<void> refreshImportedDays() async {
    if (!_syncCredentials.enabled || !_syncClient.isReady) return;

    _loadingImportedDays = true;
    notifyListeners();
    try {
      final archive = await SupabaseService.fetchArchiveAnswersByDay();
      if (archive == null) return; // erreur réseau : on garde le cache existant

      final local = <String>{for (final c in cards) ...c.allAcceptedNormalized};
      _importedDays = computeDayStatuses(
        archiveAnswersByDay: archive,
        localNormalizedAnswers: local,
      );
      _importedDaysAt = DateTime.now().millisecondsSinceEpoch;
      await StorageService.saveImportedDays(_importedDays, _importedDaysAt!);
    } finally {
      _loadingImportedDays = false;
      notifyListeners();
    }
  }

  /// Importe le **dernier jour** = jour courant − 1. On vise la veille plutôt
  /// que le jour même pour un résultat déterministe (le quiz d'hier est terminé
  /// et joué, alors que celui du jour peut être « trop tôt »). Récupère le jour
  /// courant via `/info` puis réutilise [importFromLtds].
  Future<LtdsImportResult> importLastDay({http.Client? client}) async {
    final day = await LtdsImportService.getCurrentDay(client: client) - 1;
    return importFromLtds(days: [day], client: client);
  }

  /// Importe les cartes des quiz "La Table des Savoirs" pour les [days] donnés.
  ///
  /// Récupère les deux niveaux (abordable + expert). Chaque question devient une
  /// carte (réponse = réponse attendue, indice = énoncé). Si une carte avec la
  /// même réponse existe déjà, l'énoncé est ajouté comme indice supplémentaire —
  /// l'import est donc idempotent (rejouer un jour ne crée pas de doublons).
  ///
  /// [client] permet d'injecter un faux client HTTP dans les tests.
  /// Lève [LtdsAuthException] si le jeton est absent, invalide ou expiré.
  Future<LtdsImportResult> importFromLtds({
    required List<int> days,
    http.Client? client,
  }) async {
    final token = _ltdsSettings.token.trim();
    if (token.isEmpty) {
      throw LtdsAuthException('Aucun jeton configuré.');
    }

    var cardsCreated = 0;
    var triggersAdded = 0;
    var acceptedAnswersAdded = 0;
    var questionsFound = 0;
    final daysWithData = <int>{};
    final errors = <String>[];
    final imported = <ImportedQuestion>[]; // questions réellement importées
    final changed = <String, FlashCard>{}; // id -> dernière version à syncer

    for (final day in days) {
      for (final level in LtdsImportService.levels.keys) {
        List<LtdsQuestion> questions;
        try {
          questions = await LtdsImportService.fetchDay(
            token: token,
            day: day,
            level: level,
            client: client,
          );
        } on LtdsAuthException {
          rethrow; // problème de jeton : on arrête tout
        } catch (e) {
          errors.add('Jour $day ($level) : $e');
          continue;
        }

        if (questions.isNotEmpty) daysWithData.add(day);

        for (final q in questions) {
          questionsFound++;
          final normAnswer = q.answer.toLowerCase().trim();
          final idx = _cards.indexWhere(
            (c) =>
                c.deletedAt == null &&
                c.answer.toLowerCase().trim() == normAnswer,
          );

          if (idx == -1) {
            final now = DateTime.now().millisecondsSinceEpoch;
            final card = FlashCard(
              id: const Uuid().v4(),
              theme: q.theme,
              answer: q.answer,
              triggers: [q.question],
              createdAt: now,
              acceptedAnswers: q.validAnswers,
              history: [
                CardEvent(
                  type: CardEventType.imported,
                  fromBox: 1,
                  toBox: 1,
                  at: now,
                ),
              ],
            );
            _cards.insert(0, card);
            changed[card.id] = card;
            cardsCreated++;
            imported.add(
              ImportedQuestion(
                answer: q.answer,
                question: q.question,
                kind: ImportKind.created,
              ),
            );
          } else {
            final existing = _cards[idx];
            final normQuestion = q.question.toLowerCase().trim();
            final hasTrigger = existing.triggers.any(
              (t) => t.toLowerCase().trim() == normQuestion,
            );

            // Question déjà connue -> "déjà présente" ; sinon "indice ajouté".
            imported.add(
              ImportedQuestion(
                answer: q.answer,
                question: q.question,
                kind: hasTrigger
                    ? ImportKind.alreadyPresent
                    : ImportKind.triggerAdded,
              ),
            );

            // Fusionne les nouvelles réponses acceptées (dédup insensible à la casse).
            final existingAccepted = existing.acceptedAnswers
                .map((a) => a.toLowerCase().trim())
                .toSet();
            final newAccepted = q.validAnswers
                .where(
                  (a) => !existingAccepted.contains(a.toLowerCase().trim()),
                )
                .toList();

            if (!hasTrigger || newAccepted.isNotEmpty) {
              final updated = existing.copyWith(
                triggers: hasTrigger
                    ? existing.triggers
                    : [...existing.triggers, q.question],
                acceptedAnswers: [...existing.acceptedAnswers, ...newAccepted],
                updatedAt: DateTime.now().millisecondsSinceEpoch,
              );
              _cards[idx] = updated;
              changed[updated.id] = updated;
              if (!hasTrigger) triggersAdded++;
              acceptedAnswersAdded += newAccepted.length;
            }
          }
        }
      }
    }

    if (changed.isNotEmpty) {
      await StorageService.saveCards(_cards);
      if (_syncCredentials.enabled) {
        if (changed.values.any(_hasPendingReviews)) {
          await performSync();
        } else {
          _isSyncing = true;
          notifyListeners();
          var writesSucceeded = true;
          for (final card in changed.values) {
            final synced = await _syncClient.upsertCard(card);
            writesSucceeded = synced && writesSucceeded;
          }
          if (!writesSucceeded) _syncError = true;
          _isSyncing = false;
        }
      }
    }

    notifyListeners();

    final withoutData = days.where((d) => !daysWithData.contains(d)).toList()
      ..sort();

    return LtdsImportResult(
      cardsCreated: cardsCreated,
      triggersAdded: triggersAdded,
      acceptedAnswersAdded: acceptedAnswersAdded,
      questionsFound: questionsFound,
      daysRequested: days.length,
      daysWithData: daysWithData.toList()..sort(),
      daysWithoutData: withoutData,
      errors: errors,
      imported: imported,
    );
  }

  /// Appelé quand le jeu quotidien est terminé — annule les notifs du jour
  Future<void> markDailyCompleted() async {
    await NotificationService.cancelTodayReminder();
  }
}
