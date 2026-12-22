import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/models.dart';
import 'user_settings_fetch_result.dart';

/// Service de synchronisation Supabase
class SupabaseService {
  static SupabaseClient? _client;
  static bool _isInitialized = false;

  // Credentials du client courant, pour détecter un vrai changement de projet
  // dans [reinitialize] (et non re-créer un client à l'identique).
  static String _currentUrl = '';
  static String _currentKey = '';

  /// Initialise le client Supabase avec les credentials fournis
  static Future<bool> initialize(SyncCredentials creds) async {
    if (!creds.enabled || !creds.isConfigured) {
      _client = null;
      _isInitialized = false;
      return false;
    }

    try {
      await Supabase.initialize(url: creds.url, anonKey: creds.key);
      _client = Supabase.instance.client;
      _isInitialized = true;
      _currentUrl = creds.url;
      _currentKey = creds.key;
      return true;
    } catch (e) {
      print('Failed to init Supabase: $e');
      _client = null;
      _isInitialized = false;
      return false;
    }
  }

  /// Réinitialise le client avec de nouveaux credentials.
  ///
  /// Si un client existe déjà pour les MÊMES url/clé, on ne fait rien. S'ils
  /// ont changé (restauration d'un autre « compte » en cours de session), on
  /// jette l'instance et on en recrée une — sinon la sync continuerait en
  /// silence contre l'ancien projet.
  static Future<bool> reinitialize(SyncCredentials creds) async {
    if (!creds.enabled || !creds.isConfigured) {
      _client = null;
      _isInitialized = false;
      return false;
    }

    try {
      if (_isInitialized && _client != null) {
        if (creds.url == _currentUrl && creds.key == _currentKey) {
          return true; // mêmes credentials : rien à faire
        }
        // Changement de projet : il faut détruire l'instance globale d'abord
        // (Supabase.initialize refuse une double initialisation).
        _client = null;
        _isInitialized = false;
        await Supabase.instance.dispose();
      }

      await Supabase.initialize(url: creds.url, anonKey: creds.key);
      _client = Supabase.instance.client;
      _isInitialized = true;
      _currentUrl = creds.url;
      _currentKey = creds.key;
      return true;
    } catch (e) {
      // Échec (ex. dispose impossible sur cette plateforme) : état "non prêt",
      // le bandeau d'erreur sync existant s'affichera ; un redémarrage suffit.
      print('Failed to reinit Supabase: $e');
      _client = null;
      _isInitialized = false;
      return false;
    }
  }

  /// Vérifie si le service est prêt
  static bool get isReady => _isInitialized && _client != null;

  /// Vérifie l'accès réel à Supabase avec une requête légère et sans effet
  /// métier, indépendamment de la disponibilité d'une interface réseau.
  static Future<bool> checkConnection() async {
    if (!isReady) return false;

    try {
      await _client!.from('cards').select('id').limit(1);
      return true;
    } catch (e) {
      debugPrint('Supabase connectivity check failed: $e');
      return false;
    }
  }

  @visibleForTesting
  static void setClientForTesting(SupabaseClient? client) {
    _client = client;
    _isInitialized = client != null;
  }

  /// Récupère toutes les cartes, ou seulement celles modifiées depuis le curseur.
  ///
  /// La borne est inclusive pour ne pas manquer deux écritures partageant le
  /// même horodatage. L'ordre stable permet de paginer au-delà de la limite
  /// PostgREST sans omettre de cartes.
  static Future<List<FlashCard>?> fetchRemoteCards({
    DateTime? updatedSince,
  }) async {
    if (!isReady) return null;

    try {
      const pageSize = 1000;
      final cards = <FlashCard>[];
      var offset = 0;

      while (true) {
        final response = updatedSince == null
            ? await _client!
                  .from('cards')
                  .select()
                  .order('updated_at', ascending: true)
                  .order('id', ascending: true)
                  .range(offset, offset + pageSize - 1)
            : await _client!
                  .from('cards')
                  .select()
                  .gte('updated_at', updatedSince.toUtc().toIso8601String())
                  .order('updated_at', ascending: true)
                  .order('id', ascending: true)
                  .range(offset, offset + pageSize - 1);
        final rows = response as List;
        cards.addAll(
          rows.map((row) => FlashCard.fromJson(row as Map<String, dynamic>)),
        );
        if (rows.length < pageSize) break;
        offset += pageSize;
      }

      return cards;
    } catch (e, stackTrace) {
      print('Error fetching cards: $e\n$stackTrace');
      return null;
    }
  }

  /// Récupère les cartes concernées par une synchronisation manuelle ciblée.
  static Future<List<FlashCard>?> fetchRemoteCardsByIds(
    List<String> ids,
  ) async {
    if (!isReady) return null;
    if (ids.isEmpty) return [];

    try {
      const pageSize = 1000;
      final cards = <FlashCard>[];
      var offset = 0;

      while (true) {
        final response = await _client!
            .from('cards')
            .select()
            .inFilter('id', ids)
            .order('id', ascending: true)
            .range(offset, offset + pageSize - 1);
        final rows = response as List;
        cards.addAll(
          rows.map((row) => FlashCard.fromJson(row as Map<String, dynamic>)),
        );
        if (rows.length < pageSize) break;
        offset += pageSize;
      }

      return cards;
    } catch (e, stackTrace) {
      debugPrint('Error fetching selected cards: $e\n$stackTrace');
      return null;
    }
  }

  /// Sauvegarde ou met à jour une carte sur Supabase
  static Future<bool> upsertCard(FlashCard card) async {
    if (!isReady) return false;

    try {
      await _client!.from('cards').upsert({
        'id': card.id,
        'data': card.toSyncJson(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
      return true;
    } catch (e) {
      print('Error saving card: $e');
      return false;
    }
  }

  /// Upsert en lot (une seule requête) pour la réconciliation de sync.
  static Future<bool> upsertCards(List<FlashCard> cards) async {
    if (!isReady || cards.isEmpty) return false;

    try {
      final now = DateTime.now().toUtc().toIso8601String();
      await _client!
          .from('cards')
          .upsert(
            cards
                .map(
                  (c) => {
                    'id': c.id,
                    'data': c.toSyncJson(),
                    'updated_at': now,
                  },
                )
                .toList(),
          );
      return true;
    } catch (e) {
      print('Error bulk upserting cards: $e');
      return false;
    }
  }

  /// Id de la ligne de réglages. 'default' tant que l'app est mono-utilisateur ;
  /// deviendra un user_id avec les vrais comptes (option A).
  static const String settingsRowId = 'default';

  /// Récupère les réglages synchronisés; distingue une ligne absente d'un échec.
  static Future<UserSettingsFetchResult> fetchUserSettings() async {
    if (!isReady) return const UserSettingsFetchResult.failure();

    try {
      final row = await _client!
          .from('user_settings')
          .select('data')
          .eq('id', settingsRowId)
          .maybeSingle();
      if (row == null) return const UserSettingsFetchResult.success(null);
      final data = row['data'];
      if (data is! Map<String, dynamic>) {
        return const UserSettingsFetchResult.failure();
      }
      return UserSettingsFetchResult.success(SyncedSettings.fromJson(data));
    } catch (e) {
      print('Error fetching user settings: $e');
      return const UserSettingsFetchResult.failure();
    }
  }

  /// Pousse les réglages synchronisés (upsert de la ligne unique).
  static Future<bool> upsertUserSettings(SyncedSettings settings) async {
    if (!isReady) return false;

    try {
      await _client!.from('user_settings').upsert({
        'id': settingsRowId,
        'data': settings.toJson(),
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
      return true;
    } catch (e) {
      print('Error upserting user settings: $e');
      return false;
    }
  }

  /// Lit l'archive `ltds_questions` et renvoie les réponses par jour.
  ///
  /// Ne récupère que les colonnes `day` et `answer` (léger), et **pagine** :
  /// l'archive dépasse la limite par défaut de 1000 lignes de PostgREST.
  /// Renvoie `null` si Supabase n'est pas prêt ou en cas d'erreur.
  static Future<Map<int, List<String>>?> fetchArchiveAnswersByDay() async {
    if (!isReady) return null;

    try {
      final byDay = <int, List<String>>{};
      const pageSize = 1000;
      var from = 0;

      while (true) {
        final rows =
            await _client!
                    .from('ltds_questions')
                    .select('day, answer')
                    .range(from, from + pageSize - 1)
                as List;

        for (final row in rows) {
          final m = row as Map<String, dynamic>;
          final day = m['day'] as int?;
          final answer = m['answer'] as String?;
          if (day == null || answer == null) continue;
          (byDay[day] ??= []).add(answer);
        }

        if (rows.length < pageSize) break; // dernière page
        from += pageSize;
      }
      return byDay;
    } catch (e) {
      print('Error fetching ltds_questions archive: $e');
      return null;
    }
  }
}
