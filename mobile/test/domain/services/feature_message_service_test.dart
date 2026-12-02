import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/feature_message.model.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/feature_message.service.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../../medium/repository_context.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MediumRepositoryContext ctx;
  late SettingsRepository settings;
  late FeatureMessageService service;

  void setBuild(String build) => PackageInfo.setMockInitialValues(
    appName: 'Immich',
    packageName: 'app.immich',
    version: '3.4.2',
    buildNumber: build,
    buildSignature: '',
  );

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    ctx = MediumRepositoryContext();
    await StoreService.init(storeRepository: StoreRepository(ctx.db), listenUpdates: false);
    settings = await SettingsRepository.ensureInitialized(ctx.db);
    service = FeatureMessageService(settings);
    setBuild('340020018');
  });

  tearDown(() async {
    await SettingsRepository.reset();
    await Store.dispose();
    await ctx.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  test('shows once after an OHOS build changes', () async {
    await service.markSeen();
    expect(await service.shouldShow(), isFalse);

    setBuild('340020019');
    expect(await service.shouldShow(), isTrue);
    await service.markSeen();
    expect(Store.tryGet(StoreKey.ohosFeatureMessageSeenBuild), '340020019');
    expect(await service.shouldShow(), isFalse);
  });

  test('shows to existing users without a stored OHOS build', () async {
    await settings.write(SettingsKey.featureMessageSeenRelease, featureMessageRelease);
    expect(await service.shouldShow(), isTrue);
  });

  test('other platforms keep the release-based behavior', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await service.markSeen();
    setBuild('340020019');
    expect(await service.shouldShow(), isFalse);
    expect(Store.tryGet(StoreKey.ohosFeatureMessageSeenBuild), isNull);
  });
}
