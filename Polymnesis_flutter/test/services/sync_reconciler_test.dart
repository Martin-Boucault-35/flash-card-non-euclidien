import 'package:flutter_test/flutter_test.dart';

import 'package:polymnesis/models/card_event.dart';
import 'package:polymnesis/models/card_model.dart';
import 'package:polymnesis/services/sync_reconciler.dart';

/// Tests de [reconcileCards] — le cœur de la sync sans perte ni doublon.
void main() {
  FlashCard card({
    required String id,
    required String answer,
    List<String> triggers = const ['t'],
    List<String> acceptedAnswers = const [],
    int leitnerBox = 1,
    int createdAt = 100,
    int? updatedAt,
    int? deletedAt,
    FlashCardTheme theme = FlashCardTheme.cultureG,
    List<CardEvent> history = const [],
  }) =>
      FlashCard(
        id: id,
        theme: theme,
        answer: answer,
        triggers: triggers,
        acceptedAnswers: acceptedAnswers,
        leitnerBox: leitnerBox,
        createdAt: createdAt,
        updatedAt: updatedAt ?? createdAt,
        deletedAt: deletedAt,
        history: history,
      );

  CardEvent event(int at, {CardEventType type = CardEventType.correct, int to = 2}) =>
      CardEvent(type: type, fromBox: to - 1, toBox: to, at: at);

  group('déduplication par réponse', () {
    test('même réponse, ids différents → 1 carte fusionnée', () {
      final local = [
        card(id: 'L', answer: 'Mozart', triggers: ['indice A'], createdAt: 50, updatedAt: 100, leitnerBox: 1),
      ];
      final remote = [
        card(id: 'R', answer: 'mozart', triggers: ['indice B'], acceptedAnswers: ['mozart', 'mozzart'], createdAt: 60, updatedAt: 200, leitnerBox: 4),
      ];

      final r = reconcileCards(local: local, remote: remote);

      expect(r.merged.where((card) => card.deletedAt == null).length, 1);
      final m = r.merged.singleWhere((card) => card.deletedAt == null);
      expect(m.id, 'L'); // plus ancienne createdAt → id stable
      expect(m.triggers, ['indice A', 'indice B']); // union, ordre préservé
      expect(m.acceptedAnswers, ['mozart', 'mozzart']);
      expect(m.leitnerBox, 4); // updatedAt le plus récent (200) gagne
      expect(m.updatedAt, 200);
      expect(m.createdAt, 50);
      // R devient un tombstone distant au lieu d'être définitivement supprimé.
      expect(r.merged.singleWhere((card) => card.id == 'R').deletedAt,
          isNotNull);
      expect(r.toUpsert.map((c) => c.id), containsAll(['L', 'R']));
    });

    test('même id des deux côtés, distant plus frais → pas de ré-écriture', () {
      final local = [card(id: 'X', answer: 'Foo', leitnerBox: 1, updatedAt: 100)];
      final remote = [card(id: 'X', answer: 'Foo', leitnerBox: 5, updatedAt: 300)];

      final r = reconcileCards(local: local, remote: remote);

      expect(r.merged.single.leitnerBox, 5);
      expect(r.toUpsert, isEmpty); // rien n'a changé vs le distant
    });

    test('même id avec réponse modifiée fusionne en une carte', () {
      final local = [
        card(
          id: 'X',
          answer: 'Nouvelle réponse',
          triggers: ['indice local'],
          updatedAt: 300,
          history: [event(20)],
        ),
      ];
      final remote = [
        card(
          id: 'X',
          answer: 'Ancienne réponse',
          triggers: ['indice distant'],
          updatedAt: 200,
          history: [event(10)],
        ),
      ];

      final result = reconcileCards(local: local, remote: remote);

      expect(result.merged, hasLength(1));
      expect(result.merged.single.answer, 'Nouvelle réponse');
      expect(result.merged.single.triggers, ['indice local', 'indice distant']);
      expect(result.merged.single.history.map((item) => item.at), [10, 20]);
      expect(result.toUpsert.map((item) => item.id), ['X']);
    });
  });

  group('poussée du local manquant', () {
    test('carte locale absente du distant → à upserter', () {
      final r = reconcileCards(
        local: [card(id: 'X', answer: 'Alpha')],
        remote: const [],
      );
      expect(r.merged.length, 1);
      expect(r.toUpsert.map((c) => c.id), ['X']);
    });

    test('restauration : local vide + distant plein → tout redescend', () {
      final remote = [
        card(id: 'A', answer: 'Alpha'),
        card(id: 'B', answer: 'Beta'),
      ];
      final r = reconcileCards(local: const [], remote: remote);
      expect(r.merged.map((c) => c.answer).toSet(), {'Alpha', 'Beta'});
      expect(r.toUpsert, isEmpty); // déjà identiques au distant
    });
  });

  group('cartes de démo pristines', () {
    test('écartées quand le distant a du contenu', () {
      final local = [
        card(id: 'seed', answer: 'Demo'),
        card(id: 'L', answer: 'Alpha'),
      ];
      final remote = [card(id: 'R', answer: 'Beta')];

      final r = reconcileCards(
        local: local,
        remote: remote,
        isPristineSeed: (c) => c.id == 'seed',
      );

      expect(r.merged.map((c) => c.answer).toSet(), {'Alpha', 'Beta'});
      expect(r.merged.any((c) => c.answer == 'Demo'), isFalse);
    });

    test('conservées si le distant est vide (premier envoi)', () {
      final r = reconcileCards(
        local: [card(id: 'seed', answer: 'Demo')],
        remote: const [],
        isPristineSeed: (c) => c.id == 'seed',
      );
      expect(r.merged.single.answer, 'Demo');
    });
  });

  group('union de l\'historique (#26)', () {
    test('les ids d’événement préservent les révisions rapprochées', () {
      final first = CardEvent(
        type: CardEventType.correct,
        fromBox: 1,
        toBox: 2,
        at: 1234,
        eventId: 'review-1',
      );
      final second = CardEvent(
        type: CardEventType.correct,
        fromBox: 2,
        toBox: 3,
        at: 1234,
        eventId: 'review-2',
      );
      final duplicateFirst = first;

      final result = reconcileCards(
        local: [card(id: 'X', answer: 'Alpha', history: [first, second])],
        remote: [
          card(id: 'X', answer: 'Alpha', history: [duplicateFirst]),
        ],
      );

      expect(result.merged.single.history, hasLength(2));
      expect(result.merged.single.history.map((event) => event.eventId),
          ['review-1', 'review-2']);
    });

    test('fusion : les historiques des 2 appareils sont réunis, triés, dédupliqués',
        () {
      final local = [
        card(id: 'L', answer: 'Mozart', createdAt: 50, updatedAt: 100, history: [
          event(10, type: CardEventType.created, to: 1),
          event(30, type: CardEventType.correct, to: 2),
        ]),
      ];
      final remote = [
        card(id: 'R', answer: 'Mozart', createdAt: 60, updatedAt: 200, history: [
          event(30, type: CardEventType.correct, to: 2), // doublon exact
          event(20, type: CardEventType.wrong, to: 1), // événement propre au remote
        ]),
      ];

      final r = reconcileCards(local: local, remote: remote);
      final h = r.merged.singleWhere((card) => card.deletedAt == null).history;

      // 3 événements uniques, triés par date croissante.
      expect(h.length, 3);
      expect(h.map((e) => e.at).toList(), [10, 20, 30]);
      expect(h[1].type, CardEventType.wrong);
    });

    test('un historique plus long déclenche le push (dirty check)', () {
      // Même carte des 2 côtés (même id, mêmes scalaires), mais le local a un
      // événement de plus → la carte doit être re-poussée vers Supabase.
      final base = card(id: 'X', answer: 'Foo', createdAt: 50, updatedAt: 100);
      final localWithEvent = base.copyWith(history: [event(60)]);

      final r = reconcileCards(local: [localWithEvent], remote: [base]);

      expect(r.merged.single.history.length, 1);
      expect(r.toUpsert.map((c) => c.id), ['X']);
    });
  });

  group('idempotence', () {
    test('rejouer la réconciliation ne change plus rien', () {
      final local = [card(id: 'L', answer: 'Mozart', triggers: ['a'], updatedAt: 100)];
      final remote = [card(id: 'R', answer: 'Mozart', triggers: ['b'], updatedAt: 200)];

      final first = reconcileCards(local: local, remote: remote);
      // Après application : local ET remote deviennent l'état fusionné.
      final second = reconcileCards(local: first.merged, remote: first.merged);

      expect(second.toUpsert, isEmpty);
      expect(second.merged.length, 2);
      expect(second.merged.singleWhere((card) => card.id == 'R').deletedAt,
          isNotNull);
    });
  });

  group('suppressions logiques', () {
    test('le tombstone local gagne contre une ancienne copie distante', () {
      final deleted = card(
        id: 'X',
        answer: 'Alpha',
        updatedAt: 300,
        deletedAt: 300,
      );
      final staleRemote = card(id: 'X', answer: 'Alpha', updatedAt: 900);

      final result = reconcileCards(local: [deleted], remote: [staleRemote]);

      expect(result.merged.single.deletedAt, 300);
      expect(result.toUpsert.single.deletedAt, 300);
    });

    test('le tombstone distant empêche une carte locale de réapparaître', () {
      final staleLocal = card(id: 'X', answer: 'Alpha', updatedAt: 900);
      final deletedRemote = card(
        id: 'X',
        answer: 'Alpha',
        updatedAt: 300,
        deletedAt: 300,
      );

      final result = reconcileCards(local: [staleLocal], remote: [deletedRemote]);

      expect(result.merged.single.deletedAt, 300);
      expect(result.toUpsert, isEmpty);
    });

    test('un tombstone ne supprime pas une autre carte au même nom', () {
      final deleted = card(
        id: 'old',
        answer: 'Alpha',
        updatedAt: 200,
        deletedAt: 200,
      );
      final replacement = card(id: 'new', answer: 'Alpha', updatedAt: 300);

      final result = reconcileCards(local: [deleted, replacement], remote: []);

      expect(result.merged, hasLength(2));
      expect(result.merged.singleWhere((c) => c.id == 'old').deletedAt, 200);
      expect(result.merged.singleWhere((c) => c.id == 'new').deletedAt, isNull);
    });
  });
}
