import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:polymnesis/constants.dart';
import 'package:polymnesis/models/models.dart';
import 'package:polymnesis/providers/card_provider.dart';
import 'package:polymnesis/services/storage_service.dart';

import '../helpers/test_helpers.dart';

/// Tests unitaires du [CardProvider].
///
/// Couverture :
/// - INIT : seed des 4 [initialCards] sur prefs vides, chargement des prefs semées,
///   drapeau isInitialized et cardCount.
/// - CRUD : addCard (insertion en tête, uuid non vide, trim de la réponse, drop des
///   indices vides), saveCard (mise à jour en place vs insertion en tête), deleteCard
///   (suppression et no-op sur id inconnu), édition courante (set/get/reset).
/// - QUERIES : filterCards (thème, boîte Leitner, recherche insensible à la casse sur
///   réponse OU indice, combinaison ET, terme vide/null), getCardCountForThemes,
///   getCardsForGame (longueur + appartenance au pool, jamais l'ordre car shuffle).
/// - LEITNER : getDailyCards (dues uniquement, exclusion des maîtrisées), leitnerCorrect
///   (+1, +2 easy, clamp vers maîtrisé avec nextReviewAt > now+9 ans), leitnerIncorrect
///   (recul borné à 1), updateLeitnerSettings (persistance + boxCount).
/// - SYNC : updateSyncCredentials(enabled:false) stocke sans toucher Supabase.
///
/// Convention : seedPrefs(...) AVANT makeInitializedProvider() dans chaque test.
/// provider.cards est non modifiable → on passe toujours par l'API publique.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Tout flux pouvant atteindre les notifications (markDailyCompleted, etc.)
  // exige une fausse plateforme installée, sinon LateInitializationError.
  setUp(() {
    installFakeNotifications();
  });

  group('CardProvider - initialisation', () {
    test(
      'prefs vides => sème les 4 initialCards et passe isInitialized à true',
      () async {
        seedPrefs(); // aucun seed de cartes => premier lancement
        final provider = await makeInitializedProvider();

        expect(provider.isInitialized, isTrue);
        expect(provider.cardCount, initialCards.length);
        expect(provider.cardCount, 4);
        // Les ids des cartes par défaut sont présents.
        final ids = provider.cards.map((c) => c.id).toSet();
        expect(ids, containsAll(<String>{'1', '2', '3', '4'}));
      },
    );

    test('prefs semées => charge exactement les cartes stockées', () async {
      seedPrefs(
        cards: [
          buildCard(id: 'a', answer: 'Alpha'),
          buildCard(id: 'b', answer: 'Beta'),
        ],
      );
      final provider = await makeInitializedProvider();

      expect(provider.isInitialized, isTrue);
      expect(provider.cardCount, 2);
      expect(provider.cards.map((c) => c.id), containsAll(<String>{'a', 'b'}));
    });

    test('sync désactivée par défaut, isSyncing reste false', () async {
      seedPrefs(cards: [buildCard()]);
      final provider = await makeInitializedProvider();

      expect(provider.isSyncing, isFalse);
      expect(provider.syncCredentials.enabled, isFalse);
    });
  });

  group('CardProvider - état de connexion Supabase (#55)', () {
    test(
      'suit la connectivité réseau et confirme l’accès réel à Supabase',
      () async {
        seedPrefs(
          cards: [buildCard(id: 'a')],
          syncCreds: {
            'url': 'https://example.supabase.co',
            'key': 'test-key',
            'enabled': true,
          },
        );
        final connectivity =
            StreamController<List<ConnectivityResult>>.broadcast();
        final client = FakeCardSyncClient();
        final provider = CardProvider(
          syncClient: client,
          connectivityChanges: connectivity.stream,
        );
        addTearDown(() async {
          provider.dispose();
          await connectivity.close();
        });

        await provider.initialize();
        expect(provider.connectionStatus, SyncConnectionStatus.connected);

        connectivity.add([ConnectivityResult.none]);
        await Future<void>.delayed(Duration.zero);
        expect(provider.connectionStatus, SyncConnectionStatus.disconnected);

        client.connectionCheckSucceeds = false;
        connectivity.add([ConnectivityResult.wifi]);
        await Future<void>.delayed(Duration.zero);
        expect(
          provider.connectionStatus,
          SyncConnectionStatus.disconnected,
          reason: 'a network interface does not prove Supabase is reachable',
        );

        client.connectionCheckSucceeds = true;
        connectivity.add([ConnectivityResult.wifi]);
        await Future<void>.delayed(Duration.zero);
        expect(provider.connectionStatus, SyncConnectionStatus.connected);
        expect(
          client.fetchCursors,
          hasLength(1),
          reason: 'a connectivity check must not start a synchronization',
        );

        final callsBeforeResume = client.connectionCheckCalls;
        provider.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await Future<void>.delayed(Duration.zero);
        expect(client.connectionCheckCalls, callsBeforeResume + 1);
      },
    );

    test('treats incomplete sync credentials as not configured', () async {
      seedPrefs(
        cards: [buildCard()],
        syncCreds: {'enabled': true, 'url': '', 'key': ''},
      );
      final provider = await makeInitializedProvider();

      expect(provider.connectionStatus, SyncConnectionStatus.disabled);
      provider.dispose();
    });
  });

  group('CardProvider - CRUD addCard', () {
    test(
      'insère en tête, génère un uuid non vide et incrémente cardCount',
      () async {
        seedPrefs(
          cards: [buildCard(id: 'old', answer: 'Ancienne')],
        );
        final provider = await makeInitializedProvider();

        await provider.addCard(
          theme: FlashCardTheme.sciences,
          answer: 'Nouvelle',
          triggers: const ['indice'],
        );

        expect(provider.cardCount, 2);
        final first = provider.cards.first;
        expect(first.answer, 'Nouvelle');
        expect(first.theme, FlashCardTheme.sciences);
        expect(first.id, isNotEmpty);
        expect(first.id, isNot('old'));
      },
    );

    test(
      'trim la réponse et supprime les indices vides / espaces seuls',
      () async {
        seedPrefs(cards: []);
        final provider = await makeInitializedProvider();

        await provider.addCard(
          theme: FlashCardTheme.histoire,
          answer: '  Napoléon  ',
          triggers: const ['empereur', '', '   ', 'corse'],
        );

        final card = provider.cards.first;
        expect(card.answer, 'Napoléon');
        expect(card.triggers, ['empereur', 'corse']);
      },
    );

    test('chaque addCard génère un id unique', () async {
      seedPrefs(cards: []);
      final provider = await makeInitializedProvider();

      await provider.addCard(
        theme: FlashCardTheme.sport,
        answer: 'A',
        triggers: const ['x'],
      );
      await provider.addCard(
        theme: FlashCardTheme.sport,
        answer: 'B',
        triggers: const ['y'],
      );

      final ids = provider.cards.map((c) => c.id).toList();
      expect(ids.toSet().length, ids.length); // tous distincts
    });
  });

  group('CardProvider - saveCard', () {
    test('id existant => mise à jour en place, cardCount inchangé', () async {
      seedPrefs(
        cards: [
          buildCard(id: 'a', answer: 'Avant'),
          buildCard(id: 'b', answer: 'Beta'),
        ],
      );
      final provider = await makeInitializedProvider();

      await provider.saveCard(buildCard(id: 'a', answer: 'Après'));

      expect(provider.cardCount, 2);
      final updated = provider.cards.firstWhere((c) => c.id == 'a');
      expect(updated.answer, 'Après');
    });

    test('id nouveau => insertion en tête', () async {
      seedPrefs(
        cards: [buildCard(id: 'a', answer: 'Alpha')],
      );
      final provider = await makeInitializedProvider();

      await provider.saveCard(buildCard(id: 'z', answer: 'Zeta'));

      expect(provider.cardCount, 2);
      expect(provider.cards.first.id, 'z');
    });
  });

  group('CardProvider - deleteCard', () {
    test('supprime la carte ciblée', () async {
      seedPrefs(
        cards: [
          buildCard(id: 'a'),
          buildCard(id: 'b'),
        ],
      );
      final provider = await makeInitializedProvider();

      await provider.deleteCard('a');

      expect(provider.cardCount, 1);
      expect(provider.cards.single.id, 'b');
    });

    test('tombstone persistant exclu des vues et des jeux', () async {
      seedPrefs(
        cards: [
          buildCard(id: 'a'),
          buildCard(id: 'b'),
        ],
      );
      final provider = await makeInitializedProvider();

      await provider.deleteCard('a');

      expect(provider.cardCount, 1);
      expect(provider.cards.map((card) => card.id), ['b']);
      expect(provider.filterCards().map((card) => card.id), ['b']);
      expect(provider.getCardsForGame([], 10).map((card) => card.id), ['b']);
      expect(provider.getDailyCards().map((card) => card.id), ['b']);
      expect(
        StorageService.loadCards()
            .singleWhere((card) => card.id == 'a')
            .deletedAt,
        isNotNull,
      );

      final restarted = await makeInitializedProvider();
      expect(restarted.cards.map((card) => card.id), ['b']);
    });

    test('id inconnu => aucune modification', () async {
      seedPrefs(
        cards: [
          buildCard(id: 'a'),
          buildCard(id: 'b'),
        ],
      );
      final provider = await makeInitializedProvider();

      await provider.deleteCard('inexistant');

      expect(provider.cardCount, 2);
    });
  });

  group('CardProvider - carte en édition', () {
    test('setEditingCard puis resetEditingCard', () async {
      seedPrefs(cards: [buildCard(id: 'a')]);
      final provider = await makeInitializedProvider();

      expect(provider.editingCard, isNull);

      final card = buildCard(id: 'a');
      provider.setEditingCard(card);
      expect(provider.editingCard, isNotNull);
      expect(provider.editingCard!.id, 'a');

      provider.resetEditingCard();
      expect(provider.editingCard, isNull);
    });
  });

  group('CardProvider - filterCards', () {
    Future<dynamic> seededProvider() {
      seedPrefs(
        cards: [
          buildCard(
            id: 'h1',
            theme: FlashCardTheme.histoire,
            answer: 'Charles V',
            triggers: const ['Roi sage'],
            leitnerBox: 1,
          ),
          buildCard(
            id: 'g1',
            theme: FlashCardTheme.geographie,
            answer: 'Stromboli',
            triggers: const ['Volcan Italie'],
            leitnerBox: 2,
          ),
          buildCard(
            id: 'h2',
            theme: FlashCardTheme.histoire,
            answer: 'George Sand',
            triggers: const ['Aurore Dupin'],
            leitnerBox: 3,
          ),
        ],
      );
      return makeInitializedProvider();
    }

    test('filtre par thème ne garde que ce thème', () async {
      final provider = await seededProvider();
      final result = provider.filterCards(theme: FlashCardTheme.histoire);
      expect(result.map((c) => c.id), containsAll(<String>{'h1', 'h2'}));
      expect(result.every((c) => c.theme == FlashCardTheme.histoire), isTrue);
      expect(result.length, 2);
    });

    test('filtre par boîte Leitner ne garde que cette boîte', () async {
      final provider = await seededProvider();
      final result = provider.filterCards(leitnerBox: 2);
      expect(result.length, 1);
      expect(result.single.id, 'g1');
    });

    test('recherche insensible à la casse sur la réponse', () async {
      final provider = await seededProvider();
      final result = provider.filterCards(searchTerm: 'CHARLES');
      expect(result.length, 1);
      expect(result.single.id, 'h1');
    });

    test('recherche correspond aussi à un indice', () async {
      final provider = await seededProvider();
      final result = provider.filterCards(searchTerm: 'volcan');
      expect(result.length, 1);
      expect(result.single.id, 'g1');
    });

    test('filtres combinés sont en ET', () async {
      final provider = await seededProvider();
      final result = provider.filterCards(
        theme: FlashCardTheme.histoire,
        searchTerm: 'sand',
      );
      expect(result.length, 1);
      expect(result.single.id, 'h2');
    });

    test('terme vide ou null renvoie toutes les cartes', () async {
      final provider = await seededProvider();
      expect(provider.filterCards(searchTerm: '').length, 3);
      expect(provider.filterCards().length, 3);
    });
  });

  group('CardProvider - getCardCountForThemes', () {
    Future<dynamic> seededProvider() {
      seedPrefs(
        cards: [
          buildCard(id: 'h1', theme: FlashCardTheme.histoire),
          buildCard(id: 'h2', theme: FlashCardTheme.histoire),
          buildCard(id: 'g1', theme: FlashCardTheme.geographie),
        ],
      );
      return makeInitializedProvider();
    }

    test('liste vide => total des cartes', () async {
      final provider = await seededProvider();
      expect(provider.getCardCountForThemes(<String>[]), 3);
    });

    test('un thème => nombre de cartes correspondantes', () async {
      final provider = await seededProvider();
      expect(provider.getCardCountForThemes(['Histoire']), 2);
      expect(provider.getCardCountForThemes(['Géographie']), 1);
    });

    test('plusieurs thèmes => somme des correspondances', () async {
      final provider = await seededProvider();
      expect(provider.getCardCountForThemes(['Histoire', 'Géographie']), 3);
    });
  });

  group(
    'CardProvider - getCardsForGame (shuffle: on teste taille + appartenance)',
    () {
      test(
        'liste vide de thèmes => min(count, total) cartes du pool',
        () async {
          seedPrefs(
            cards: [
              buildCard(id: 'a'),
              buildCard(id: 'b'),
              buildCard(id: 'c'),
            ],
          );
          final provider = await makeInitializedProvider();

          final two = provider.getCardsForGame([], 2);
          expect(two.length, 2);
          // count > total => borné au total
          final tooMany = provider.getCardsForGame([], 99);
          expect(tooMany.length, 3);
          // Toutes proviennent du pool connu.
          final poolIds = {'a', 'b', 'c'};
          expect(tooMany.every((c) => poolIds.contains(c.id)), isTrue);
        },
      );

      test('thème filtré => uniquement les cartes de ce thème', () async {
        seedPrefs(
          cards: [
            buildCard(id: 'h1', theme: FlashCardTheme.histoire),
            buildCard(id: 'h2', theme: FlashCardTheme.histoire),
            buildCard(id: 'g1', theme: FlashCardTheme.geographie),
          ],
        );
        final provider = await makeInitializedProvider();

        final result = provider.getCardsForGame(['Histoire'], 10);
        expect(result.length, 2);
        expect(result.every((c) => c.theme == FlashCardTheme.histoire), isTrue);
        expect(result.map((c) => c.id), containsAll(<String>{'h1', 'h2'}));
      });
    },
  );

  group('CardProvider - getDailyCards', () {
    test('ne garde que les cartes dues et exclut les maîtrisées', () async {
      // boxCount par défaut = 6 ; une carte en boîte 7 est "maîtrisée".
      seedPrefs(
        cards: [
          buildCard(id: 'due1', nextReviewAt: daysFromNowMillis(-1)),
          buildCard(id: 'due2', nextReviewAt: daysFromNowMillis(-10)),
          buildCard(id: 'pasdue', nextReviewAt: daysFromNowMillis(5)),
          buildCard(
            id: 'maitrisee',
            leitnerBox: 7,
            nextReviewAt: daysFromNowMillis(-1),
          ),
        ],
      );
      final provider = await makeInitializedProvider();

      final daily = provider.getDailyCards();
      final ids = daily.map((c) => c.id).toSet();
      expect(ids, containsAll(<String>{'due1', 'due2'}));
      expect(ids.contains('pasdue'), isFalse);
      expect(ids.contains('maitrisee'), isFalse); // exclue car box > boxCount
      expect(provider.dailyCardCount, 2);
    });
  });

  group('CardProvider - historique des cartes (#26)', () {
    // Depuis #34, toute carte reçoit un événement d'ORIGINE au chargement.
    // Ces tests portent sur les événements de révision : on filtre l'origine.
    List<CardEvent> reviews(FlashCard c) =>
        c.history.where((e) => !e.type.isOrigin).toList();

    test(
      'leitnerCorrect ajoute un événement correct (+1) avec from/to',
      () async {
        seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 2)]);
        final provider = await makeInitializedProvider();

        await provider.leitnerCorrect(provider.cards.single);

        final history = reviews(provider.cards.single);
        expect(history.length, 1);
        expect(history.single.type, CardEventType.correct);
        expect(history.single.fromBox, 2);
        expect(history.single.toBox, 3);
        expect(history.single.at, greaterThan(0));
      },
    );

    test('leitnerCorrect easy ajoute correctFast (+2)', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 2)]);
      final provider = await makeInitializedProvider();

      await provider.leitnerCorrect(provider.cards.single, easy: true);

      final e = reviews(provider.cards.single).single;
      expect(e.type, CardEventType.correctFast);
      expect(e.fromBox, 2);
      expect(e.toBox, 4);
    });

    test(
      'leitnerIncorrect ajoute wrong ; skipped: true ajoute skipped',
      () async {
        seedPrefs(
          cards: [
            buildCard(id: 'a', leitnerBox: 4),
            buildCard(id: 'b', answer: 'Autre', leitnerBox: 4),
          ],
        );
        final provider = await makeInitializedProvider();

        await provider.leitnerIncorrect(
          provider.cards.firstWhere((c) => c.id == 'a'),
        );
        await provider.leitnerIncorrect(
          provider.cards.firstWhere((c) => c.id == 'b'),
          skipped: true,
        );

        expect(
          reviews(provider.cards.firstWhere((c) => c.id == 'a')).single.type,
          CardEventType.wrong,
        );
        expect(
          reviews(provider.cards.firstWhere((c) => c.id == 'b')).single.type,
          CardEventType.skipped,
        );
      },
    );

    test(
      'les révisions répétées restent en attente après redémarrage',
      () async {
        seedPrefs(
          cards: [
            buildCard(
              id: 'a',
              answer: 'Réponse',
              triggers: const ['Indice A', 'Indice B'],
              leitnerBox: 2,
              nextReviewAt: 1000,
            ),
          ],
        );
        final provider = await makeInitializedProvider();

        await provider.leitnerCorrect(
          provider.cards.single,
          reviewedTriggers: const ['Indice B'],
        );
        await provider.leitnerIncorrect(
          provider.cards.single,
          reviewedTriggers: const ['Indice B', 'Indice A'],
        );

        final card = provider.cards.single;
        final pending = reviews(card);
        expect(pending, hasLength(2));
        expect(pending.map((event) => event.eventId).toSet(), hasLength(2));
        expect(pending.first.cardId, 'a');
        expect(pending.first.reviewedTriggers, ['Indice B']);
        expect(pending.first.expectedAnswer, 'Réponse');
        expect(pending.first.previousNextReviewAt, 1000);
        expect(pending.last.reviewedTriggers, ['Indice B', 'Indice A']);
        expect(provider.pendingReviewCount, 2);

        final restarted = await makeInitializedProvider();
        expect(restarted.pendingReviewCount, 2);
        expect(reviews(restarted.cards.single), hasLength(2));
      },
    );

    test(
      'une révision locale redevient due après son échéance et redémarrage',
      () async {
        seedPrefs(cards: [buildCard(id: 'a', nextReviewAt: 1000)]);
        final provider = await makeInitializedProvider();
        await provider.leitnerCorrect(provider.cards.single);
        await provider.saveCard(
          provider.cards.single.copyWith(nextReviewAt: daysFromNowMillis(-1)),
        );

        final restarted = await makeInitializedProvider();

        expect(restarted.getDailyCards().map((card) => card.id), ['a']);
        expect(restarted.pendingReviewCount, 1);
      },
    );

    test(
      'les révisions partent uniquement après confirmation explicite',
      () async {
        var uploadCalls = 0;
        var succeed = false;
        List<FlashCard> uploaded = const [];
        seedPrefs(cards: [buildCard(id: 'a')]);
        final provider = await makeInitializedProvider(
          upsertPendingReviews: (cards) async {
            uploadCalls++;
            uploaded = cards;
            return succeed;
          },
        );
        await provider.updateSyncCredentials(SyncCredentials(enabled: true));

        await provider.leitnerCorrect(
          provider.cards.single,
          reviewedTriggers: const ['Indice 1'],
        );

        expect(uploadCalls, 0);
        expect(provider.pendingReviewCount, 1);

        expect(await provider.syncPendingReviews(), isFalse);
        expect(uploadCalls, 1);
        expect(provider.pendingReviewCount, 1);
        expect(provider.syncError, isTrue);
        expect(
          StorageService.loadCards().single.history
              .singleWhere((event) => event.pendingManualSync)
              .eventId,
          isNotNull,
        );

        succeed = true;
        expect(await provider.syncPendingReviews(), isTrue);
        expect(uploadCalls, 2);
        expect(provider.pendingReviewCount, 0);
        expect(
          uploaded.single.history
              .singleWhere((event) => !event.type.isOrigin)
              .pendingManualSync,
          isFalse,
        );
        expect(
          provider.cards.single.history
              .singleWhere((event) => !event.type.isOrigin)
              .pendingManualSync,
          isFalse,
        );
      },
    );

    test(
      'la confirmation fusionne les révisions déjà envoyées par un autre appareil',
      () async {
        final baseCard = buildCard(id: 'a', leitnerBox: 1);
        final remoteReview = CardEvent(
          type: CardEventType.correct,
          fromBox: 1,
          toBox: 2,
          at: 2000,
          eventId: 'remote-review',
          cardId: 'a',
        );
        final client = FakeCardSyncClient()..remoteCards = [baseCard];
        seedPrefs(cards: [baseCard]);
        final provider = await makeInitializedProvider(syncClient: client);
        await provider.updateSyncCredentials(
          SyncCredentials(
            url: 'https://example.supabase.co',
            key: 'test-key',
            enabled: true,
          ),
        );

        final otherDeviceBase = provider.cards.single;
        await provider.leitnerCorrect(provider.cards.single);
        final localReview = provider.pendingReviewEvents.single;
        client.remoteCards = [
          otherDeviceBase.copyWith(
            leitnerBox: 2,
            nextReviewAt: 3000,
            updatedAt: 2000,
            history: [...otherDeviceBase.history, remoteReview],
          ),
        ];

        expect(await provider.syncPendingReviews(), isTrue);

        expect(client.requestedCardIds.last, ['a']);
        final uploaded = client.upsertedCards.last.single;
        expect(
          uploaded.history.map((event) => event.eventId),
          containsAll(['remote-review', localReview.eventId]),
        );
        expect(
          uploaded.history.where((event) => event.pendingManualSync),
          isEmpty,
        );
        expect(
          provider.cards.single.history.map((event) => event.eventId),
          containsAll(['remote-review', localReview.eventId]),
        );
        expect(provider.pendingReviewCount, 0);
      },
    );

    test('un échec de lecture distante conserve la file locale', () async {
      final client = FakeCardSyncClient();
      seedPrefs(cards: [buildCard(id: 'a')]);
      final provider = await makeInitializedProvider(syncClient: client);
      await provider.updateSyncCredentials(
        SyncCredentials(
          url: 'https://example.supabase.co',
          key: 'test-key',
          enabled: true,
        ),
      );
      await provider.leitnerCorrect(provider.cards.single);
      client.fetchSelectedCardsSucceeds = false;
      final upsertCallsBefore = client.upsertedCards.length;

      expect(await provider.syncPendingReviews(), isFalse);
      expect(provider.pendingReviewCount, 1);
      expect(client.upsertedCards, hasLength(upsertCallsBefore));
      expect(provider.syncError, isTrue);
    });

    test('addCard ajoute un événement created', () async {
      seedPrefs(cards: [buildCard(id: 'seed')]);
      final provider = await makeInitializedProvider();

      await provider.addCard(
        theme: FlashCardTheme.sport,
        answer: 'Zidane',
        triggers: const ['numéro 10'],
      );

      final card = provider.cards.firstWhere((c) => c.answer == 'Zidane');
      expect(card.history.single.type, CardEventType.created);
      expect(card.history.single.at, card.createdAt);
    });

    test(
      'snapshot périmé : les événements de la même session survivent',
      () async {
        // Simule le daily game : la carte échoue puis est rejouée depuis un
        // SNAPSHOT pris avant l'échec (ré-insertion dans la queue).
        seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 3)]);
        final provider = await makeInitializedProvider();

        final staleSnapshot = provider.cards.single; // box 3, history vide
        await provider.leitnerIncorrect(
          staleSnapshot,
        ); // box 3 -> 2, event wrong

        // Rejouée depuis le snapshot périmé (box 3, sans l'événement wrong).
        await provider.leitnerCorrect(staleSnapshot); // doit repartir du LIVE

        final card = provider.cards.single;
        // Les DEUX événements sont là (le wrong n'a pas été écrasé)...
        expect(reviews(card).map((e) => e.type).toList(), [
          CardEventType.wrong,
          CardEventType.correct,
        ]);
        // ...et la boîte repart de l'état à jour : 3 -> 2 (wrong), puis 2 -> 3.
        expect(card.history.last.fromBox, 2);
        expect(card.leitnerBox, 3);
      },
    );
  });

  group('CardProvider - sync des réglages (#42)', () {
    test('applyRemoteSettings : le distant plus récent est appliqué', () async {
      seedPrefs(cards: [buildCard(id: 'a')]);
      final provider = await makeInitializedProvider();

      await provider.applyRemoteSettings(
        SyncedSettings(
          leitner: LeitnerSettings(
            intervals: const [2, 4, 8, 16, 32, 64],
            goldenSeconds: 9,
          ),
          leitnerUpdatedAt: 1000,
          ltds: LtdsSettings(token: 'jeton-distant'),
          ltdsUpdatedAt: 2000,
        ),
      );

      expect(provider.leitnerSettings.goldenSeconds, 9);
      expect(provider.leitnerSettings.intervals, [2, 4, 8, 16, 32, 64]);
      expect(provider.ltdsSettings.token, 'jeton-distant');
      // Persisté : un nouveau provider relit les mêmes valeurs + horloges.
      final reloaded = await makeInitializedProvider();
      expect(reloaded.leitnerSettings.goldenSeconds, 9);
      expect(reloaded.ltdsSettings.token, 'jeton-distant');
    });

    test(
      'un pull Leitner qui réduit boxCount REMAPPE les cartes (#23)',
      () async {
        seedPrefs(
          cards: [
            buildCard(id: 'haut', leitnerBox: 6),
            buildCard(id: 'maitre', answer: 'M', leitnerBox: 7), // maîtrisée
          ],
        );
        final provider = await makeInitializedProvider();

        await provider.applyRemoteSettings(
          SyncedSettings(
            leitner: LeitnerSettings(
              intervals: const [1, 3, 7, 14, 30],
            ), // 5 boîtes
            leitnerUpdatedAt: 1000,
            ltds: LtdsSettings(),
            ltdsUpdatedAt: 0,
          ),
        );

        // Boîte 6 n'existe plus -> dernière boîte ; maîtrisée le reste (6 = 5+1).
        expect(provider.cards.firstWhere((c) => c.id == 'haut').leitnerBox, 5);
        expect(
          provider.cards.firstWhere((c) => c.id == 'maitre').leitnerBox,
          6,
        );
        // Et le déplacement est tracé.
        expect(
          provider.cards.firstWhere((c) => c.id == 'haut').history.last.type,
          CardEventType.boxesResized,
        );
      },
    );

    test('applyRemoteSettings : un distant PLUS VIEUX est ignoré', () async {
      seedPrefs(cards: [buildCard(id: 'a')]);
      final provider = await makeInitializedProvider();

      // Le local prend de vraies modifications (horloges > 0)...
      await provider.updateLeitnerSettings(LeitnerSettings(goldenSeconds: 12));
      await provider.updateLtdsSettings(LtdsSettings(token: 'récent'));
      // ...un distant daté d'avant ne doit rien écraser.
      await provider.applyRemoteSettings(
        SyncedSettings(
          leitner: LeitnerSettings(goldenSeconds: 3),
          leitnerUpdatedAt: 1, // très vieux
          ltds: LtdsSettings(token: 'vieux'),
          ltdsUpdatedAt: 1,
        ),
      );

      expect(provider.leitnerSettings.goldenSeconds, 12);
      expect(provider.ltdsSettings.token, 'récent');
    });

    test(
      'ré-enregistrer des réglages IDENTIQUES n\'avance pas l\'horloge',
      () async {
        seedPrefs(cards: [buildCard(id: 'a')]);
        final provider = await makeInitializedProvider();

        // Sauvegarde à l'identique (le modal re-sauve tout à chaque Enregistrer).
        await provider.updateLeitnerSettings(LeitnerSettings());
        await provider.updateLtdsSettings(LtdsSettings());

        // Horloges toujours à 0 => un distant à 1 ms gagnerait encore.
        await provider.applyRemoteSettings(
          SyncedSettings(
            leitner: LeitnerSettings(goldenSeconds: 7),
            leitnerUpdatedAt: 1,
            ltds: LtdsSettings(token: 't'),
            ltdsUpdatedAt: 1,
          ),
        );
        expect(provider.leitnerSettings.goldenSeconds, 7);
        expect(provider.ltdsSettings.token, 't');
      },
    );
  });

  group('CardProvider - sync incrémentale (#53)', () {
    const projectUrl = 'https://sync.example.supabase.co';
    final credentials = SyncCredentials(
      url: projectUrl,
      key: 'test-anon-key',
      enabled: true,
    );

    CardEvent origin(int at) =>
        CardEvent(type: CardEventType.created, fromBox: 1, toBox: 1, at: at);

    test(
      'première sync complète puis seuls les changements sont fusionnés',
      () async {
        final firstA = buildCard(
          id: 'a',
          answer: 'Alpha',
          createdAt: 100,
          updatedAt: 100,
          history: [origin(100)],
        );
        final firstB = buildCard(
          id: 'b',
          answer: 'Beta',
          createdAt: 200,
          updatedAt: 200,
          history: [origin(200)],
        );
        final changedB = firstB.copyWith(
          leitnerBox: 3,
          updatedAt: DateTime.now()
              .add(const Duration(seconds: 1))
              .millisecondsSinceEpoch,
        );
        final syncClient = FakeCardSyncClient()
          ..onFetchRemoteCards = (cursor) =>
              cursor == null ? [firstA, firstB] : [changedB];
        seedPrefs(cards: [firstA, firstB]);
        final provider = await makeInitializedProvider(syncClient: syncClient);

        await provider.updateSyncCredentials(credentials);
        final firstCursor = StorageService.loadCardsSyncCursor(projectUrl);
        expect(firstCursor, isNotNull);
        syncClient.remoteSettings = SyncedSettings(
          leitner: LeitnerSettings(goldenSeconds: 9),
          leitnerUpdatedAt: DateTime.now()
              .add(const Duration(seconds: 1))
              .millisecondsSinceEpoch,
          ltds: LtdsSettings(),
        );

        await provider.performSync();

        expect(syncClient.fetchCursors, [null, firstCursor]);
        expect(syncClient.upsertedCards, isEmpty);
        expect(syncClient.settingsFetchCalls, 2);
        expect(
          provider.cards.firstWhere((card) => card.id == 'b').leitnerBox,
          3,
        );
        expect(provider.leitnerSettings.goldenSeconds, 9);
        expect(StorageService.loadCardsSyncCursor(projectUrl), isNotNull);
      },
    );

    test('un échec d’écriture ne valide pas le curseur', () async {
      final local = buildCard(
        id: 'local',
        answer: 'Locale',
        createdAt: 100,
        updatedAt: 100,
        history: [origin(100)],
      );
      final syncClient = FakeCardSyncClient()..upsertCardsSucceeds = false;
      seedPrefs(cards: [local]);
      final provider = await makeInitializedProvider(syncClient: syncClient);

      await provider.updateSyncCredentials(credentials);

      expect(syncClient.fetchCursors, [null]);
      expect(StorageService.loadCardsSyncCursor(projectUrl), isNull);
      expect(provider.syncError, isTrue);

      syncClient.upsertCardsSucceeds = true;
      await provider.performSync();

      expect(syncClient.fetchCursors, [null, null]);
      expect(StorageService.loadCardsSyncCursor(projectUrl), isNotNull);
      expect(provider.syncError, isFalse);
    });

    test(
      'une écriture locale échouée est retentée sans delta distant',
      () async {
        final local = buildCard(
          id: 'a',
          answer: 'Avant',
          createdAt: 100,
          updatedAt: 100,
          history: [origin(100)],
        );
        final syncClient = FakeCardSyncClient()
          ..onFetchRemoteCards = (cursor) => cursor == null ? [local] : [];
        seedPrefs(cards: [local]);
        final provider = await makeInitializedProvider(syncClient: syncClient);
        await provider.updateSyncCredentials(credentials);

        syncClient.upsertCardsSucceeds = false;
        await provider.saveCard(local.copyWith(answer: 'Après'));
        expect(provider.syncError, isTrue);

        syncClient.upsertCardsSucceeds = true;
        await provider.performSync();

        expect(syncClient.fetchCursors, hasLength(2));
        expect(syncClient.upsertedCards.last.map((card) => card.id), ['a']);
        expect(provider.syncError, isFalse);
      },
    );

    test('un échec de lecture des réglages ne valide pas le curseur', () async {
      final local = buildCard(
        id: 'local',
        answer: 'Locale',
        createdAt: 100,
        updatedAt: 100,
        history: [origin(100)],
      );
      final syncClient = FakeCardSyncClient()..fetchSettingsSucceeds = false;
      seedPrefs(cards: [local]);
      final provider = await makeInitializedProvider(syncClient: syncClient);

      await provider.updateSyncCredentials(credentials);

      expect(StorageService.loadCardsSyncCursor(projectUrl), isNull);
      expect(provider.syncError, isTrue);

      syncClient.fetchSettingsSucceeds = true;
      await provider.performSync();

      expect(syncClient.fetchCursors, [null, null]);
      expect(StorageService.loadCardsSyncCursor(projectUrl), isNotNull);
      expect(provider.syncError, isFalse);
    });

    test(
      'un tombstone distant reçu incrémentalement ne ressuscite pas la carte',
      () async {
        final local = buildCard(
          id: 'a',
          answer: 'Alpha',
          createdAt: 100,
          updatedAt: 100,
          history: [origin(100)],
        );
        final deletedRemote = local.copyWith(
          deletedAt: DateTime.now().millisecondsSinceEpoch,
          updatedAt: DateTime.now()
              .add(const Duration(seconds: 1))
              .millisecondsSinceEpoch,
        );
        final syncClient = FakeCardSyncClient()
          ..onFetchRemoteCards = (cursor) =>
              cursor == null ? [local] : [deletedRemote];
        seedPrefs(cards: [local]);
        final provider = await makeInitializedProvider(syncClient: syncClient);
        await provider.updateSyncCredentials(credentials);

        await provider.performSync();

        expect(provider.cards, isEmpty);
        expect(
          StorageService.loadCards()
              .singleWhere((card) => card.id == 'a')
              .deletedAt,
          isNotNull,
        );
      },
    );
  });

  group('CardProvider - boîtes dynamiques (#23)', () {
    // Réglages par défaut : 6 boîtes (maîtrisé = 7).
    LeitnerSettings fiveBoxes() =>
        LeitnerSettings(intervals: const [1, 3, 7, 14, 30]);
    LeitnerSettings eightBoxes() =>
        LeitnerSettings(intervals: const [1, 3, 7, 14, 30, 90, 180, 365]);

    test('boîte supprimée => carte ramenée à la dernière boîte', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 6)]);
      final provider = await makeInitializedProvider();

      await provider.updateLeitnerSettings(fiveBoxes());

      // Boîte 6 n'existe plus (5 boîtes) => dernière boîte avant maîtrisé.
      expect(provider.cards.single.leitnerBox, 5);
    });

    test('une carte maîtrisée le reste après réduction', () async {
      // Boîte 7 avec 6 boîtes = maîtrisée.
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 7)]);
      final provider = await makeInitializedProvider();

      await provider.updateLeitnerSettings(fiveBoxes());

      // Maîtrisé = boxCount + 1 = 6 : elle ne redescend pas en révision.
      expect(provider.cards.single.leitnerBox, 6);
      expect(
        provider.cards.single.leitnerBox,
        greaterThan(provider.leitnerSettings.boxCount),
      );
    });

    test('une carte maîtrisée le reste après ajout de boîtes', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 7)]);
      final provider = await makeInitializedProvider();

      await provider.updateLeitnerSettings(eightBoxes());

      // Sans remap, la boîte 7 serait devenue une boîte ordinaire.
      expect(provider.cards.single.leitnerBox, 9); // 8 boîtes + 1
      expect(
        provider.cards.single.leitnerBox,
        greaterThan(provider.leitnerSettings.boxCount),
      );
    });

    test('les cartes dans des boîtes encore valides ne bougent pas', () async {
      seedPrefs(
        cards: [
          buildCard(id: 'a', leitnerBox: 1),
          buildCard(id: 'b', answer: 'B', leitnerBox: 3),
        ],
      );
      final provider = await makeInitializedProvider();

      await provider.updateLeitnerSettings(fiveBoxes());

      expect(provider.cards.firstWhere((c) => c.id == 'a').leitnerBox, 1);
      expect(provider.cards.firstWhere((c) => c.id == 'b').leitnerBox, 3);
    });

    test('le déplacement est tracé dans l\'historique', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 6)]);
      final provider = await makeInitializedProvider();

      await provider.updateLeitnerSettings(fiveBoxes());

      final e = provider.cards.single.history.last;
      expect(e.type, CardEventType.boxesResized);
      expect(e.fromBox, 6);
      expect(e.toBox, 5);
    });

    test('la carte déplacée est replanifiée sur sa nouvelle boîte', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 6)]);
      final provider = await makeInitializedProvider();

      await provider.updateLeitnerSettings(fiveBoxes());

      // Boîte 5 => intervalle 30 jours dans fiveBoxes().
      final expected = daysFromNowMillis(30);
      expect(
        (provider.cards.single.nextReviewAt - expected).abs(),
        lessThan(const Duration(minutes: 1).inMilliseconds),
      );
    });

    test('changer seulement les intervalles ne déplace aucune carte', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 6)]);
      final provider = await makeInitializedProvider();
      final before = provider.cards.single.history.length;

      // Même nombre de boîtes, durées différentes.
      await provider.updateLeitnerSettings(
        LeitnerSettings(intervals: const [2, 4, 8, 16, 32, 64]),
      );

      expect(provider.cards.single.leitnerBox, 6);
      expect(provider.cards.single.history.length, before); // aucun événement
    });
  });

  group('CardProvider - backfill de l\'origine (#34)', () {
    /// Carte avec des variantes (donc issue de l'import LTDS).
    FlashCard importedCard({
      required String id,
      required String answer,
      int createdAt = 5000,
      List<CardEvent> history = const [],
    }) => FlashCard(
      id: id,
      theme: FlashCardTheme.cultureG,
      answer: answer,
      triggers: const ['indice'],
      createdAt: createdAt,
      acceptedAnswers: const ['variante'],
      history: history,
    );

    test('carte avec variantes => imported daté du createdAt réel', () async {
      seedPrefs(
        cards: [importedCard(id: 'a', answer: 'Alpha', createdAt: 4242)],
      );
      final provider = await makeInitializedProvider();

      final e = provider.cards.single.history.single;
      expect(e.type, CardEventType.imported);
      expect(e.at, 4242); // la VRAIE date, pas aujourd'hui
    });

    test('carte sans variantes => added (neutre, jamais faux)', () async {
      // Cas réel : cartes importées AVANT l'arrivée des réponses acceptées.
      seedPrefs(
        cards: [buildCard(id: 'b', answer: 'Beta', createdAt: 777)],
      );
      final provider = await makeInitializedProvider();

      final e = provider.cards.single.history.single;
      expect(e.type, CardEventType.added);
      expect(e.at, 777);
    });

    test('carte déjà historisée : inchangée', () async {
      final existing = buildEvent(type: CardEventType.correct, at: 9000);
      seedPrefs(
        cards: [
          buildCard(id: 'c', answer: 'Gamma', history: [existing]),
        ],
      );
      final provider = await makeInitializedProvider();

      // Aucun événement d'origine n'est inséré a posteriori.
      expect(provider.cards.single.history.length, 1);
      expect(provider.cards.single.history.single.type, CardEventType.correct);
    });

    test(
      'promotion added -> imported quand les variantes arrivent après coup',
      () async {
        // La carte a été backfillée en `added`, puis un ré-import lui a apporté
        // ses réponses acceptées : l'origine doit être corrigée, date conservée.
        seedPrefs(
          cards: [
            importedCard(
              id: 'd',
              answer: 'Delta',
              createdAt: 1234,
              history: [
                buildEvent(
                  type: CardEventType.added,
                  fromBox: 1,
                  toBox: 1,
                  at: 1234,
                ),
                buildEvent(
                  type: CardEventType.correct,
                  fromBox: 1,
                  toBox: 2,
                  at: 8000,
                ),
              ],
            ),
          ],
        );
        final provider = await makeInitializedProvider();

        final h = provider.cards.single.history;
        expect(h.first.type, CardEventType.imported); // promu
        expect(h.first.at, 1234); // date d'origine conservée
        expect(h.length, 2); // le vrai historique n'est pas touché
        expect(h.last.type, CardEventType.correct);
      },
    );

    test('idempotent : relancer le backfill ne change plus rien', () async {
      seedPrefs(
        cards: [buildCard(id: 'e', answer: 'Epsilon', createdAt: 300)],
      );
      final provider = await makeInitializedProvider();
      final after = provider.cards.single.history;

      await provider.backfillOrigins();

      expect(provider.cards.single.history.length, after.length);
      expect(provider.cards.single.history.single.at, 300);
    });
  });

  group('CardProvider - Leitner réponses', () {
    test('leitnerCorrect normal => boîte +1', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 2)]);
      final provider = await makeInitializedProvider();

      await provider.leitnerCorrect(provider.cards.single);

      expect(provider.cards.single.leitnerBox, 3);
    });

    test('leitnerCorrect easy => boîte +2', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 2)]);
      final provider = await makeInitializedProvider();

      await provider.leitnerCorrect(provider.cards.single, easy: true);

      expect(provider.cards.single.leitnerBox, 4);
    });

    test('leitnerCorrect près du sommet => maîtrisée (clamp boxCount+1) avec '
        'nextReviewAt très lointain', () async {
      // box 6 + 2 (easy) clampé à boxCount+1 = 7 => maîtrisée.
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 6)]);
      final provider = await makeInitializedProvider();

      await provider.leitnerCorrect(provider.cards.single, easy: true);

      final card = provider.cards.single;
      expect(card.leitnerBox, 7); // boxCount(6) + 1
      // nextReviewAt ~ now + 10 ans => bien au-delà de now + 9 ans.
      expect(card.nextReviewAt, greaterThan(daysFromNowMillis(365 * 9)));
    });

    // NOTE : le bonus "rapide" (+2) du jeu dépend du temps réel écoulé et ne peut
    // pas être piloté par pump/fakeAsync. Ici on cible directement l'API publique
    // leitnerCorrect(easy:...) pour couvrir les deux chemins de façon déterministe.

    test('leitnerIncorrect => boîte -1', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 4)]);
      final provider = await makeInitializedProvider();

      await provider.leitnerIncorrect(provider.cards.single);

      expect(provider.cards.single.leitnerBox, 3);
    });

    test('leitnerIncorrect depuis la boîte 1 reste à 1', () async {
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 1)]);
      final provider = await makeInitializedProvider();

      await provider.leitnerIncorrect(provider.cards.single);

      expect(provider.cards.single.leitnerBox, 1);
    });

    test('leitnerCorrect (non maîtrisée) reprogramme nextReviewAt selon '
        'l\'intervalle de la nouvelle boîte', () async {
      // box 1 -> 2 ; intervalle par défaut de la boîte 2 = 3 jours (intervals[1]).
      seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 1)]);
      final provider = await makeInitializedProvider();

      await provider.leitnerCorrect(provider.cards.single);

      final card = provider.cards.single;
      expect(card.leitnerBox, 2);
      // Tolérance large car computeNextReview s'appuie sur DateTime.now().
      expect(
        card.nextReviewAt,
        closeTo(daysFromNowMillis(3), const Duration(hours: 2).inMilliseconds),
      );
    });

    test(
      'leitnerCorrect normal peut atteindre la boîte maîtrisée (6 -> 7)',
      () async {
        seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 6)]);
        final provider = await makeInitializedProvider();

        await provider.leitnerCorrect(provider.cards.single); // +1

        final card = provider.cards.single;
        expect(card.leitnerBox, 7); // boxCount(6) + 1 => maîtrisée
        expect(card.nextReviewAt, greaterThan(daysFromNowMillis(365 * 9)));
      },
    );

    test(
      'leitnerIncorrect reprogramme nextReviewAt (bientôt) selon la boîte',
      () async {
        // box 4 -> 3 ; intervalle par défaut de la boîte 3 = 7 jours (intervals[2]).
        seedPrefs(
          cards: [
            buildCard(
              id: 'a',
              leitnerBox: 4,
              nextReviewAt: daysFromNowMillis(30),
            ),
          ],
        );
        final provider = await makeInitializedProvider();

        await provider.leitnerIncorrect(provider.cards.single);

        final card = provider.cards.single;
        expect(card.leitnerBox, 3);
        expect(
          card.nextReviewAt,
          closeTo(
            daysFromNowMillis(7),
            const Duration(hours: 2).inMilliseconds,
          ),
        );
      },
    );

    test(
      'leitnerIncorrect depuis une carte maîtrisée (7) revient à la dernière '
      'boîte (6)',
      () async {
        seedPrefs(cards: [buildCard(id: 'a', leitnerBox: 7)]);
        final provider = await makeInitializedProvider();

        await provider.leitnerIncorrect(provider.cards.single);

        // (7 - 1).clamp(1, boxCount=6) => 6.
        expect(provider.cards.single.leitnerBox, 6);
      },
    );
  });

  // Vérifie que CHAQUE boîte suit le bon « workflow » de révision espacée :
  // la période d'attente (nextReviewAt) doit correspondre à l'intervalle de la
  // boîte d'arrivée, aussi bien en cas de bonne que de mauvaise réponse.
  group('CardProvider - planification des intervalles par boîte', () {
    // Intervalles par défaut [1,3,7,14,30,90] => getIntervalDays(box) = intervals[box-1].
    const daysForBox = {1: 1, 2: 3, 3: 7, 4: 14, 5: 30, 6: 90};
    const tolMs = 2 * 60 * 60 * 1000; // 2 h de tolérance (DateTime.now()).

    for (final startBox in [1, 2, 3, 4, 5]) {
      final newBox = startBox + 1;
      test('bonne réponse en boîte $startBox => boîte $newBox planifiée à '
          '${daysForBox[newBox]} jours', () async {
        seedPrefs(
          cards: [buildCard(id: 'a', leitnerBox: startBox)],
        );
        final provider = await makeInitializedProvider();

        await provider.leitnerCorrect(provider.cards.single); // +1 (normal)

        final card = provider.cards.single;
        expect(card.leitnerBox, newBox);
        expect(
          card.nextReviewAt,
          closeTo(daysFromNowMillis(daysForBox[newBox]!), tolMs),
          reason:
              'boîte $newBox doit être revue dans ${daysForBox[newBox]} jours',
        );
      });
    }

    for (final startBox in [2, 3, 4, 5, 6]) {
      final newBox = startBox - 1;
      test('mauvaise réponse en boîte $startBox => boîte $newBox planifiée à '
          '${daysForBox[newBox]} jours', () async {
        // nextReviewAt initial lointain pour bien voir qu'il est avancé.
        seedPrefs(
          cards: [
            buildCard(
              id: 'a',
              leitnerBox: startBox,
              nextReviewAt: daysFromNowMillis(100),
            ),
          ],
        );
        final provider = await makeInitializedProvider();

        await provider.leitnerIncorrect(provider.cards.single); // -1

        final card = provider.cards.single;
        expect(card.leitnerBox, newBox);
        expect(
          card.nextReviewAt,
          closeTo(daysFromNowMillis(daysForBox[newBox]!), tolMs),
          reason:
              'boîte $newBox doit être revue dans ${daysForBox[newBox]} jours',
        );
      });
    }

    test('session mixte : une boîte 2 et une boîte 5 réussies suivent chacune '
        'leur propre période (7 j et 90 j)', () async {
      // Scénario décrit : dans un même jeu quotidien, des cartes de boîtes
      // différentes ; chacune doit être replanifiée selon SA boîte d'arrivée.
      seedPrefs(
        cards: [
          buildCard(id: 'recente', leitnerBox: 2, nextReviewAt: 1000),
          buildCard(id: 'ancienne', leitnerBox: 5, nextReviewAt: 1000),
        ],
      );
      final provider = await makeInitializedProvider();

      // Les deux sont dues aujourd'hui.
      expect(provider.getDailyCards().map((c) => c.id).toSet(), {
        'recente',
        'ancienne',
      });

      final b2 = provider.cards.firstWhere((c) => c.id == 'recente');
      final b5 = provider.cards.firstWhere((c) => c.id == 'ancienne');
      await provider.leitnerCorrect(b2); // 2 -> 3 (7 j)
      await provider.leitnerCorrect(b5); // 5 -> 6 (90 j)

      final r = provider.cards.firstWhere((c) => c.id == 'recente');
      final a = provider.cards.firstWhere((c) => c.id == 'ancienne');
      expect(r.leitnerBox, 3);
      expect(
        r.nextReviewAt,
        closeTo(daysFromNowMillis(7), const Duration(hours: 2).inMilliseconds),
      );
      expect(a.leitnerBox, 6);
      expect(
        a.nextReviewAt,
        closeTo(daysFromNowMillis(90), const Duration(hours: 2).inMilliseconds),
      );

      // Elles ne sont plus dues aujourd'hui (replanifiées dans le futur).
      expect(provider.getDailyCards(), isEmpty);
    });
  });

  group('CardProvider - updateLeitnerSettings', () {
    test('persiste les nouveaux paramètres et change boxCount', () async {
      seedPrefs(cards: [buildCard()]);
      final provider = await makeInitializedProvider();
      expect(provider.leitnerSettings.boxCount, 6); // défaut

      await provider.updateLeitnerSettings(
        LeitnerSettings(intervals: const [1, 5, 10]),
      );

      expect(provider.leitnerSettings.boxCount, 3);
      expect(provider.leitnerSettings.intervals, [1, 5, 10]);

      // Persistance dans les prefs.
      final raw = await readRawPref(kLeitnerSettingsKey);
      expect(raw, isNotNull);
      expect(raw, contains('10'));
    });
  });

  group('CardProvider - sync', () {
    test(
      'updateSyncCredentials(enabled:false) stocke sans toucher Supabase',
      () async {
        seedPrefs(cards: [buildCard()]);
        final provider = await makeInitializedProvider();

        await provider.updateSyncCredentials(
          SyncCredentials(url: 'https://x', key: 'k', enabled: false),
        );

        expect(provider.syncCredentials.enabled, isFalse);
        expect(provider.syncCredentials.url, 'https://x');
        expect(provider.isSyncing, isFalse);

        final raw = await readRawPref(kSyncCredsKey);
        expect(raw, isNotNull);
        expect(raw, contains('https://x'));
      },
    );

    test(
      'échec d’upsert conserve la carte locale et signale la sync',
      () async {
        seedPrefs(
          cards: [buildCard(id: 'a', answer: 'Avant')],
        );
        final provider = await makeInitializedProvider();
        await provider.updateSyncCredentials(SyncCredentials(enabled: true));

        await provider.saveCard(buildCard(id: 'a', answer: 'Après'));

        expect(provider.cards.single.answer, 'Après');
        expect(provider.syncError, isTrue);
      },
    );

    test(
      'échec de suppression conserve le tombstone local et signale la sync',
      () async {
        seedPrefs(cards: [buildCard(id: 'a')]);
        final provider = await makeInitializedProvider();
        await provider.updateSyncCredentials(SyncCredentials(enabled: true));

        await provider.deleteCard('a');

        expect(provider.cards, isEmpty);
        expect(
          StorageService.loadCards()
              .singleWhere((card) => card.id == 'a')
              .deletedAt,
          isNotNull,
        );
        expect(provider.syncError, isTrue);
      },
    );

    test('échec de sync des réglages conserve les réglages locaux', () async {
      seedPrefs(cards: [buildCard()]);
      final provider = await makeInitializedProvider();
      await provider.updateSyncCredentials(SyncCredentials(enabled: true));

      await provider.updateLeitnerSettings(
        LeitnerSettings(intervals: const [1, 5, 10]),
      );

      expect(provider.leitnerSettings.intervals, [1, 5, 10]);
      expect(provider.syncError, isTrue);
    });
  });
}
