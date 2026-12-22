import '../models/models.dart';
import 'supabase_service.dart';
import 'user_settings_fetch_result.dart';

export 'user_settings_fetch_result.dart';

abstract class CardSyncClient {
  bool get isReady;

  Future<bool> reinitialize(SyncCredentials credentials);

  Future<bool> checkConnection();

  Future<List<FlashCard>?> fetchRemoteCards({DateTime? updatedSince});

  Future<List<FlashCard>?> fetchRemoteCardsByIds(List<String> ids);

  Future<bool> upsertCard(FlashCard card);

  Future<bool> upsertCards(List<FlashCard> cards);

  Future<UserSettingsFetchResult> fetchUserSettings();

  Future<bool> upsertUserSettings(SyncedSettings settings);
}

class SupabaseCardSyncClient implements CardSyncClient {
  const SupabaseCardSyncClient();

  @override
  bool get isReady => SupabaseService.isReady;

  @override
  Future<bool> reinitialize(SyncCredentials credentials) =>
      SupabaseService.reinitialize(credentials);

  @override
  Future<bool> checkConnection() => SupabaseService.checkConnection();

  @override
  Future<List<FlashCard>?> fetchRemoteCards({DateTime? updatedSince}) =>
      SupabaseService.fetchRemoteCards(updatedSince: updatedSince);

  @override
  Future<List<FlashCard>?> fetchRemoteCardsByIds(List<String> ids) =>
      SupabaseService.fetchRemoteCardsByIds(ids);

  @override
  Future<bool> upsertCard(FlashCard card) => SupabaseService.upsertCard(card);

  @override
  Future<bool> upsertCards(List<FlashCard> cards) =>
      SupabaseService.upsertCards(cards);

  @override
  Future<UserSettingsFetchResult> fetchUserSettings() =>
      SupabaseService.fetchUserSettings();

  @override
  Future<bool> upsertUserSettings(SyncedSettings settings) =>
      SupabaseService.upsertUserSettings(settings);
}
