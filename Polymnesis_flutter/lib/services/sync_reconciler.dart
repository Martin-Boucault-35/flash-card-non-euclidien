import 'dart:math';

import '../models/card_event.dart';
import '../models/card_model.dart';

/// Résultat d'une réconciliation local ⇄ Supabase.
class SyncResult {
  /// État final fusionné (deviendra la liste locale ET distante).
  final List<FlashCard> merged;

  /// Cartes à (ré)écrire sur Supabase (nouvelles ou modifiées).
  final List<FlashCard> toUpsert;

  const SyncResult({
    required this.merged,
    required this.toUpsert,
  });
}

/// Union en préservant l'ordre, dédoublonnée de façon insensible à la casse.
List<String> _unionCaseInsensitive(Iterable<String> items) {
  final seen = <String>{};
  final out = <String>[];
  for (final it in items) {
    final key = it.toLowerCase().trim();
    if (key.isEmpty || !seen.add(key)) continue;
    out.add(it);
  }
  return out;
}

/// Union dédupliquée des historiques (id stable, ou clé historique), triée par date.
/// Jamais « freshest wins » : on perdrait la vie de la carte vue par l'un
/// des deux appareils.
List<CardEvent> _unionHistory(Iterable<CardEvent> events) {
  final seen = <String>{};
  final out = <CardEvent>[];
  for (final e in events) {
    if (seen.add(e.dedupKey)) out.add(e);
  }
  out.sort((a, b) => a.at.compareTo(b.at));
  return out;
}

/// Fusionne un groupe de cartes partageant la même réponse en UNE carte.
FlashCard _mergeGroup(List<FlashCard> group) {
  if (group.length == 1) return group.first;

  // Carte "primaire" = la plus ancienne (id stable conservé).
  final primary =
      group.reduce((a, b) => a.createdAt <= b.createdAt ? a : b);
  // Carte "fraîche" = dernière modifiée (gagne pour les champs scalaires).
  final freshest =
      group.reduce((a, b) => a.updatedAt >= b.updatedAt ? a : b);

  return primary.copyWith(
    answer: freshest.answer,
    theme: freshest.theme,
    triggers: _unionCaseInsensitive(group.expand((c) => c.triggers)),
    acceptedAnswers: _unionCaseInsensitive(group.expand((c) => c.acceptedAnswers)),
    leitnerBox: freshest.leitnerBox,
    nextReviewAt: freshest.nextReviewAt,
    createdAt: group.map((c) => c.createdAt).reduce(min),
    updatedAt: group.map((c) => c.updatedAt).reduce(max),
    deletedAt: group
        .where((c) => c.deletedAt != null)
        .map((c) => c.deletedAt!)
        .fold<int?>(null, (earliest, deletedAt) {
      if (earliest == null || deletedAt < earliest) return deletedAt;
      return earliest;
    }),
    history: _unionHistory(group.expand((c) => c.history)),
  );
}

/// Réconcilie les cartes locales et distantes SANS perte ni doublon.
///
/// - Déduplique par **réponse normalisée** (identité réelle d'une carte).
/// - Fusionne triggers + réponses acceptées (union), garde la boîte Leitner de
///   la version la plus récente ([FlashCard.updatedAt]).
/// - Écarte les cartes de démo "pristines" (via [isPristineSeed]) quand le
///   distant a déjà du contenu, pour ne pas polluer le cloud.
SyncResult reconcileCards({
  required List<FlashCard> local,
  required List<FlashCard> remote,
  bool Function(FlashCard card)? isPristineSeed,
}) {
  // 1. Sur une install fraîche restaurée, ne pas pousser les cartes de démo.
  final localFiltered = (remote.isEmpty || isPristineSeed == null)
      ? local
      : local.where((c) => c.deletedAt != null || !isPristineSeed(c)).toList();

  // 2. Une suppression gagne toujours sur les copies actives du même id.
  final allCards = [...localFiltered, ...remote];
  final deletedIds = allCards
      .where((card) => card.deletedAt != null)
      .map((card) => card.id)
      .toSet();
  final pool = allCards
      .where((card) => card.deletedAt != null || !deletedIds.contains(card.id))
      .toList();

  // 3. Réconcilier d'abord les versions d'une même carte. Une réponse modifiée
  //    ne doit pas faire apparaître l'ancienne copie comme une seconde carte.
  final byId = <String, List<FlashCard>>{};
  for (final card in pool) {
    (byId[card.id] ??= []).add(card);
  }
  final uniqueCards = [for (final group in byId.values) _mergeGroup(group)];

  // 4. Les tombstones restent distincts des cartes actives de même réponse.
  final groups = <String, List<FlashCard>>{};
  for (final c in uniqueCards) {
    var key = c.deletedAt == null
        ? FlashCard.normalizeAnswer(c.answer)
        : 'deleted:${c.id}';
    if (key.isEmpty) key = 'id:${c.id}'; // réponses vides : ne pas fusionner
    (groups[key] ??= []).add(c);
  }

  // 5. Fusionner chaque groupe.
  final merged = [for (final g in groups.values) _mergeGroup(g)];

  // 6. Les doublons distants deviennent des tombstones plutôt que des hard deletes.
  final remoteById = {for (final c in remote) c.id: c};
  final keptIds = merged.map((c) => c.id).toSet();
  final now = DateTime.now().millisecondsSinceEpoch;
  final remoteOrphans = remote
      .where((card) => !keptIds.contains(card.id))
      .map((card) => card.copyWith(
            deletedAt: now,
            updatedAt: max(now, card.updatedAt),
          ))
      .toList();
  merged.addAll(remoteOrphans);

  final toUpsert = merged.where((m) {
    final r = remoteById[m.id];
    return r == null ||
        r.updatedAt != m.updatedAt ||
        r.leitnerBox != m.leitnerBox ||
        r.nextReviewAt != m.nextReviewAt ||
        r.deletedAt != m.deletedAt ||
        r.triggers.length != m.triggers.length ||
        r.acceptedAnswers.length != m.acceptedAnswers.length ||
        r.history.length != m.history.length;
  }).toList();

  return SyncResult(
    merged: merged,
    toUpsert: toUpsert,
  );
}
