import 'package:flutter/foundation.dart';
import 'package:immich_mobile/domain/models/feature_message.model.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:package_info_plus/package_info_plus.dart';

class FeatureMessageService {
  final SettingsRepository _settingsRepository;

  const FeatureMessageService(this._settingsRepository);

  Future<String?> _ohosBuildNumber() async {
    if (defaultTargetPlatform != TargetPlatform.ohos) {
      return null;
    }
    try {
      final buildNumber = (await PackageInfo.fromPlatform()).buildNumber;
      return buildNumber.isEmpty ? null : buildNumber;
    } catch (_) {
      return null;
    }
  }

  Future<bool> shouldShow() async {
    final seen = _settingsRepository.appConfig.featureMessage.seenRelease;
    if (visibleFeatureMessageHighlights.isEmpty) {
      return false;
    }
    final buildNumber = await _ohosBuildNumber();
    return featureMessageRelease > seen ||
        (buildNumber != null && Store.tryGet(StoreKey.ohosFeatureMessageSeenBuild) != buildNumber);
  }

  Future<void> markSeen() async {
    await _settingsRepository.write(SettingsKey.featureMessageSeenRelease, featureMessageRelease);
    final buildNumber = await _ohosBuildNumber();
    if (buildNumber != null) {
      await Store.put(StoreKey.ohosFeatureMessageSeenBuild, buildNumber);
    }
  }
}
