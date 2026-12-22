/// Nature d'un événement de la vie d'une carte.
enum CardEventType {
  created, // carte créée à la main
  imported, // carte créée par l'import LTDS
  added, // origine inconnue (carte antérieure à l'historique) — libellé neutre
  correct, // bonne réponse au quotidien (+1 boîte)
  correctFast, // bonne réponse rapide (+2 boîtes)
  wrong, // mauvaise réponse (-1 boîte)
  skipped, // question passée (-1 boîte)
  boxesResized; // déplacée suite à un changement du nombre de boîtes

  static CardEventType fromString(String value) {
    return CardEventType.values.firstWhere(
      (e) => e.name == value,
      orElse: () => CardEventType.correct,
    );
  }

  /// Événement d'origine (naissance de la carte) : ne fait pas bouger de boîte.
  bool get isOrigin =>
      this == created || this == imported || this == added;
}

/// Un événement de l'historique d'une [FlashCard] : ce qui s'est passé,
/// de quelle boîte à quelle boîte, et quand. L'historique est conservé
/// en intégralité (pas de plafond) — ~55 octets par événement.
class CardEvent {
  final CardEventType type;
  final int fromBox;
  final int toBox;

  /// Date de l'événement (millisecondes epoch).
  final int at;

  final String? eventId;
  final String? cardId;
  final List<String> reviewedTriggers;
  final String? expectedAnswer;
  final int? previousNextReviewAt;
  final bool pendingManualSync;

  const CardEvent({
    required this.type,
    required this.fromBox,
    required this.toBox,
    required this.at,
    this.eventId,
    this.cardId,
    this.reviewedTriggers = const [],
    this.expectedAnswer,
    this.previousNextReviewAt,
    this.pendingManualSync = false,
  });

  factory CardEvent.fromJson(Map<String, dynamic> json) {
    return CardEvent(
      type: CardEventType.fromString(json['type'] as String? ?? 'correct'),
      fromBox: json['from'] as int? ?? 1,
      toBox: json['to'] as int? ?? 1,
      at: json['at'] as int? ?? 0,
      eventId: json['eventId'] as String?,
      cardId: json['cardId'] as String?,
      reviewedTriggers:
          List<String>.from(json['reviewedTriggers'] as List? ?? const []),
      expectedAnswer: json['expectedAnswer'] as String?,
      previousNextReviewAt: json['previousNextReviewAt'] as int?,
      pendingManualSync: json['pendingManualSync'] as bool? ?? false,
    );
  }

  CardEvent copyWith({
    CardEventType? type,
    int? fromBox,
    int? toBox,
    int? at,
    String? eventId,
    String? cardId,
    List<String>? reviewedTriggers,
    String? expectedAnswer,
    int? previousNextReviewAt,
    bool? pendingManualSync,
  }) {
    return CardEvent(
      type: type ?? this.type,
      fromBox: fromBox ?? this.fromBox,
      toBox: toBox ?? this.toBox,
      at: at ?? this.at,
      eventId: eventId ?? this.eventId,
      cardId: cardId ?? this.cardId,
      reviewedTriggers: reviewedTriggers ?? this.reviewedTriggers,
      expectedAnswer: expectedAnswer ?? this.expectedAnswer,
      previousNextReviewAt:
          previousNextReviewAt ?? this.previousNextReviewAt,
      pendingManualSync: pendingManualSync ?? this.pendingManualSync,
    );
  }

  Map<String, dynamic> toJson() {
    final json = <String, dynamic>{
      'type': type.name,
      'from': fromBox,
      'to': toBox,
      'at': at,
    };
    if (eventId != null) json['eventId'] = eventId;
    if (cardId != null) json['cardId'] = cardId;
    if (reviewedTriggers.isNotEmpty) {
      json['reviewedTriggers'] = reviewedTriggers;
    }
    if (expectedAnswer != null) json['expectedAnswer'] = expectedAnswer;
    if (previousNextReviewAt != null) {
      json['previousNextReviewAt'] = previousNextReviewAt;
    }
    if (pendingManualSync) json['pendingManualSync'] = true;
    return json;
  }

  /// Clé de déduplication pour l'union lors de la sync.
  String get dedupKey => eventId == null || eventId!.isEmpty
      ? '$at|${type.name}|$toBox'
      : 'id:$eventId';
}
