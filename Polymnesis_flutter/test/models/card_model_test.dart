import 'package:flutter_test/flutter_test.dart';
import 'package:polymnesis/models/card_event.dart';
import 'package:polymnesis/models/card_model.dart';

void main() {
  group('FlashCardTheme', () {
    test('chaque thème expose un displayName non vide', () {
      for (final theme in FlashCardTheme.values) {
        expect(theme.displayName, isNotEmpty);
      }
    });

    test('fromString reconnaît le displayName', () {
      expect(FlashCardTheme.fromString('Géographie'),
          FlashCardTheme.geographie);
      expect(FlashCardTheme.fromString('Culture Générale'),
          FlashCardTheme.cultureG);
    });

    test('fromString reconnaît le name technique de l\'enum', () {
      expect(FlashCardTheme.fromString('geographie'),
          FlashCardTheme.geographie);
      expect(FlashCardTheme.fromString('cultureG'), FlashCardTheme.cultureG);
    });

    test('fromString retombe sur cultureG pour une valeur inconnue', () {
      expect(FlashCardTheme.fromString('inexistant'), FlashCardTheme.cultureG);
      expect(FlashCardTheme.fromString(''), FlashCardTheme.cultureG);
    });
  });

  group('FlashCard - construction', () {
    test('nextReviewAt vaut createdAt par défaut', () {
      final card = FlashCard(
        id: '1',
        theme: FlashCardTheme.histoire,
        answer: 'A',
        triggers: const ['t'],
        createdAt: 4242,
      );
      expect(card.nextReviewAt, 4242);
      expect(card.leitnerBox, 1);
    });

    test('nextReviewAt explicite est respecté', () {
      final card = FlashCard(
        id: '1',
        theme: FlashCardTheme.histoire,
        answer: 'A',
        triggers: const ['t'],
        createdAt: 1000,
        nextReviewAt: 9999,
      );
      expect(card.nextReviewAt, 9999);
    });
  });

  group('FlashCard.copyWith', () {
    final base = FlashCard(
      id: '1',
      theme: FlashCardTheme.histoire,
      answer: 'Charles V',
      triggers: const ['roi sage'],
      createdAt: 1000,
      leitnerBox: 2,
      nextReviewAt: 2000,
    );

    test('sans argument renvoie une copie équivalente', () {
      final copy = base.copyWith();
      expect(copy.id, base.id);
      expect(copy.theme, base.theme);
      expect(copy.answer, base.answer);
      expect(copy.triggers, base.triggers);
      expect(copy.createdAt, base.createdAt);
      expect(copy.leitnerBox, base.leitnerBox);
      expect(copy.nextReviewAt, base.nextReviewAt);
    });

    test('surcharge uniquement les champs fournis', () {
      final copy = base.copyWith(answer: 'Charles VI', leitnerBox: 3);
      expect(copy.answer, 'Charles VI');
      expect(copy.leitnerBox, 3);
      // inchangés
      expect(copy.id, '1');
      expect(copy.theme, FlashCardTheme.histoire);
      expect(copy.nextReviewAt, 2000);
    });

    test('copie défensive de la liste de triggers', () {
      final copy = base.copyWith();
      expect(identical(copy.triggers, base.triggers), isFalse);
    });
  });

  group('FlashCard.toJson / fromJson', () {
    test('round-trip toJson -> fromJson préserve les champs', () {
      final card = FlashCard(
        id: 'abc',
        theme: FlashCardTheme.geographie,
        answer: 'Stromboli',
        triggers: const ['Volcan', 'Italie'],
        createdAt: 1234,
        leitnerBox: 4,
        nextReviewAt: 5678,
      );
      final restored = FlashCard.fromJson(card.toJson());
      expect(restored.id, card.id);
      expect(restored.theme, card.theme);
      expect(restored.answer, card.answer);
      expect(restored.triggers, card.triggers);
      expect(restored.createdAt, card.createdAt);
      expect(restored.leitnerBox, card.leitnerBox);
      expect(restored.nextReviewAt, card.nextReviewAt);
      expect(restored.deletedAt, isNull);
    });

    test('toJson sérialise le thème via displayName', () {
      final json = buildJsonCard(theme: FlashCardTheme.moderne).toJson();
      expect(json['theme'], 'Moderne');
    });

    test('fromJson supporte le format imbriqué "data" de Supabase', () {
      final json = {
        'id': 'remote-1',
        'data': {
          'theme': 'Histoire',
          'answer': 'Napoléon',
          'triggers': ['empereur'],
          'createdAt': 111,
          'leitnerBox': 3,
          'nextReviewAt': 222,
        },
      };
      final card = FlashCard.fromJson(json);
      expect(card.id, 'remote-1');
      expect(card.theme, FlashCardTheme.histoire);
      expect(card.answer, 'Napoléon');
      expect(card.leitnerBox, 3);
      expect(card.nextReviewAt, 222);
    });

    test('fromJson applique les valeurs par défaut sur champs manquants', () {
      final card = FlashCard.fromJson({'id': 'x'});
      expect(card.id, 'x');
      expect(card.theme, FlashCardTheme.cultureG);
      expect(card.answer, '');
      expect(card.triggers, isEmpty);
      expect(card.leitnerBox, 1);
      // createdAt défaut = now ; nextReviewAt défaut = createdAt
      expect(card.nextReviewAt, card.createdAt);
    });

    test('fromJson : nextReviewAt absent retombe sur createdAt', () {
      final card = FlashCard.fromJson({
        'id': 'x',
        'answer': 'a',
        'createdAt': 777,
      });
      expect(card.createdAt, 777);
      expect(card.nextReviewAt, 777);
    });
  });

  group('FlashCard - égalité', () {
    test('deux cartes de même id sont égales (et même hashCode)', () {
      final a = buildJsonCard(id: 'same', answer: 'A');
      final b = buildJsonCard(id: 'same', answer: 'B différent');
      expect(a, equals(b));
      expect(a.hashCode, b.hashCode);
    });

    test('deux cartes d\'id différent ne sont pas égales', () {
      final a = buildJsonCard(id: 'a');
      final b = buildJsonCard(id: 'b');
      expect(a, isNot(equals(b)));
    });
  });

  group('FlashCard.normalizeAnswer', () {
    test('minuscule, trim et accents retirés', () {
      expect(FlashCard.normalizeAnswer('  Café  '), 'cafe');
      expect(FlashCard.normalizeAnswer('ÉLÉPHANT'), 'elephant');
    });

    test('accents étendus (å, ø, ñ, ç, ß…)', () {
      expect(FlashCard.normalizeAnswer('Ångström'), 'angstrom');
      expect(FlashCard.normalizeAnswer('Núñez'), 'nunez');
      expect(FlashCard.normalizeAnswer('Strauß'), 'strauss');
      expect(FlashCard.normalizeAnswer('Smørrebrød'), 'smorrebrod');
    });

    test('tirets, espaces et apostrophes sont équivalents (tous retirés)', () {
      expect(FlashCard.normalizeAnswer('orang-outan'), 'orangoutan');
      expect(FlashCard.normalizeAnswer('orang outan'), 'orangoutan');
      expect(FlashCard.normalizeAnswer('orangoutan'), 'orangoutan');
      expect(
        FlashCard.normalizeAnswer("l'oreal"),
        FlashCard.normalizeAnswer('l oreal'),
      );
      expect(FlashCard.normalizeAnswer('di    stefano'), 'distefano');
    });
  });

  group('FlashCard.matchesAnswer', () {
    final imported = FlashCard(
      id: '1',
      theme: FlashCardTheme.sport,
      answer: 'Alfredo Di Stefano',
      triggers: const ['t'],
      createdAt: 1,
      acceptedAnswers: const [
        'Alfredo Di Stefano',
        'di stefano',
        'distephano',
      ],
    );

    test('matche la réponse principale (casse/accents ignorés)', () {
      expect(imported.matchesAnswer('alfredo di stefano'), isTrue);
      expect(imported.matchesAnswer('ALFREDO DI STEFANO'), isTrue);
    });

    test('matche une variante acceptée', () {
      expect(imported.matchesAnswer('di stefano'), isTrue);
      expect(imported.matchesAnswer('Distephano'), isTrue);
    });

    test('refuse une réponse hors liste', () {
      expect(imported.matchesAnswer('pele'), isFalse);
    });

    test('saisie vide -> faux', () {
      expect(imported.matchesAnswer('   '), isFalse);
    });

    test('carte manuelle (sans variantes) ne matche que sa réponse', () {
      final manual = FlashCard(
        id: '2',
        theme: FlashCardTheme.cultureG,
        answer: 'Banane',
        triggers: const ['t'],
        createdAt: 1,
      );
      expect(manual.matchesAnswer('banane'), isTrue);
      // Pas de variante => "la banane" reste refusé pour une carte manuelle.
      expect(manual.matchesAnswer('la banane'), isFalse);
    });
  });

  group('FlashCard acceptedAnswers - sérialisation', () {
    test('round-trip toJson -> fromJson préserve acceptedAnswers', () {
      final card = FlashCard(
        id: 'x',
        theme: FlashCardTheme.sport,
        answer: 'A',
        triggers: const ['t'],
        createdAt: 1,
        acceptedAnswers: const ['A', 'a bis'],
      );
      expect(FlashCard.fromJson(card.toJson()).acceptedAnswers, ['A', 'a bis']);
    });

    test('absent -> liste vide (rétro-compat anciennes cartes)', () {
      final card = FlashCard.fromJson({'id': 'y', 'answer': 'a'});
      expect(card.acceptedAnswers, isEmpty);
    });

    test('copyWith préserve acceptedAnswers', () {
      final card = FlashCard(
        id: 'z',
        theme: FlashCardTheme.sport,
        answer: 'A',
        triggers: const ['t'],
        createdAt: 1,
        acceptedAnswers: const ['A', 'alt'],
      );
      expect(card.copyWith(answer: 'B').acceptedAnswers, ['A', 'alt']);
    });
  });

  group('FlashCard.updatedAt', () {
    FlashCard card({int createdAt = 1, int? updatedAt}) => FlashCard(
          id: '1',
          theme: FlashCardTheme.sport,
          answer: 'A',
          triggers: const ['t'],
          createdAt: createdAt,
          updatedAt: updatedAt,
        );

    test('défaut = createdAt', () {
      expect(card(createdAt: 500).updatedAt, 500);
    });

    group('FlashCard.deletedAt', () {
      test('round-trip JSON et copyWith préservent le tombstone', () {
        final card = buildJsonCard().copyWith(deletedAt: 42);

        expect(FlashCard.fromJson(card.toJson()).deletedAt, 42);
        expect(card.copyWith(answer: 'B').deletedAt, 42);
      });

      test('les cartes historiques sans deletedAt restent actives', () {
        expect(FlashCard.fromJson({'id': 'old'}).deletedAt, isNull);
      });
    });

    test('valeur explicite conservée', () {
      expect(card(createdAt: 1, updatedAt: 999).updatedAt, 999);
    });

    test('round-trip JSON', () {
      expect(FlashCard.fromJson(card(updatedAt: 42).toJson()).updatedAt, 42);
    });

    test('fromJson sans updatedAt retombe sur createdAt (rétro-compat)', () {
      expect(FlashCard.fromJson({'id': 'x', 'createdAt': 7}).updatedAt, 7);
    });

    test('copyWith', () {
      expect(card(updatedAt: 1).copyWith(updatedAt: 2).updatedAt, 2);
      expect(card(updatedAt: 1).copyWith().updatedAt, 1);
    });
  });

  group('CardEvent & FlashCard.history (#26)', () {
    const event = CardEvent(
      type: CardEventType.correctFast,
      fromBox: 3,
      toBox: 5,
      at: 1234,
    );

    FlashCard card({List<CardEvent> history = const []}) => FlashCard(
          id: '1',
          theme: FlashCardTheme.sport,
          answer: 'A',
          triggers: const ['t'],
          createdAt: 1,
          history: history,
        );

    test('CardEvent round-trip JSON', () {
      final round = CardEvent.fromJson(event.toJson());
      expect(round.type, CardEventType.correctFast);
      expect(round.fromBox, 3);
      expect(round.toBox, 5);
      expect(round.at, 1234);
    });

    test('CardEvent de révision conserve son contexte et son état local', () {
      final review = CardEvent(
        type: CardEventType.correct,
        fromBox: 2,
        toBox: 3,
        at: 5678,
        eventId: 'review-1',
        cardId: 'card-1',
        reviewedTriggers: const ['Indice A', 'Indice B'],
        expectedAnswer: 'Réponse',
        previousNextReviewAt: 1234,
        pendingManualSync: true,
      );

      final round = CardEvent.fromJson(review.toJson());

      expect(round.eventId, 'review-1');
      expect(round.cardId, 'card-1');
      expect(round.reviewedTriggers, ['Indice A', 'Indice B']);
      expect(round.expectedAnswer, 'Réponse');
      expect(round.previousNextReviewAt, 1234);
      expect(round.pendingManualSync, isTrue);
      expect(round.copyWith(pendingManualSync: false).pendingManualSync, isFalse);
    });

    test('CardEventType.fromString tolère une valeur inconnue', () {
      expect(CardEventType.fromString('nimporte'), CardEventType.correct);
      expect(CardEventType.fromString('skipped'), CardEventType.skipped);
    });

    test('history vide par défaut (rétro-compat anciennes cartes)', () {
      expect(card().history, isEmpty);
      expect(FlashCard.fromJson({'id': 'x', 'answer': 'a'}).history, isEmpty);
    });

    test('round-trip JSON de la carte préserve l\'historique', () {
      final c = card(history: const [event]);
      final round = FlashCard.fromJson(c.toJson());
      expect(round.history.length, 1);
      expect(round.history.single.type, CardEventType.correctFast);
      expect(round.history.single.at, 1234);
    });

    test('copyWith préserve et remplace l\'historique', () {
      final c = card(history: const [event]);
      expect(c.copyWith(answer: 'B').history.length, 1);
      expect(c.copyWith(history: const []).history, isEmpty);
    });

    test('dedupKey identifie un événement', () {
      expect(event.dedupKey, '1234|correctFast|5');
    });

    test('toSyncJson retire les révisions en attente et restaure leur base', () {
      final review = CardEvent(
        type: CardEventType.correct,
        fromBox: 1,
        toBox: 2,
        at: 2000,
        eventId: 'review-1',
        cardId: '1',
        expectedAnswer: 'A',
        previousNextReviewAt: 1000,
        pendingManualSync: true,
      );
      final updatedCard = card(history: [event, review]).copyWith(
        leitnerBox: 2,
        nextReviewAt: 3000,
      );

      final localJson = updatedCard.toJson();
      final syncJson = updatedCard.toSyncJson();

      expect(localJson['leitnerBox'], 2);
      expect(localJson['history'], hasLength(2));
      expect(syncJson['leitnerBox'], 1);
      expect(syncJson['nextReviewAt'], 1000);
      expect(syncJson['history'], hasLength(1));
    });
  });
}

/// Petit fabricant local (le helper global est testé ailleurs).
FlashCard buildJsonCard({
  String id = '1',
  FlashCardTheme theme = FlashCardTheme.cultureG,
  String answer = 'r',
}) {
  return FlashCard(
    id: id,
    theme: theme,
    answer: answer,
    triggers: const ['t'],
    createdAt: 1000,
  );
}
