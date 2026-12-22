import '../models/synced_settings.dart';

class UserSettingsFetchResult {
  final SyncedSettings? settings;
  final bool succeeded;

  const UserSettingsFetchResult._(this.settings, this.succeeded);

  const UserSettingsFetchResult.success(SyncedSettings? settings)
    : this._(settings, true);

  const UserSettingsFetchResult.failure() : this._(null, false);
}
