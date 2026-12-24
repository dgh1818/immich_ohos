import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/connectivity_api.g.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:mocktail/mocktail.dart';

import '../api.mocks.dart';
import '../fixtures/asset.stub.dart';
import '../infrastructure/repository.mock.dart';
import '../mocks/asset_entity.mock.dart';
import '../repository.mocks.dart';
import '../service.mocks.dart';

void main() {
  late ForegroundUploadService sut;
  late MockUploadRepository mockUploadRepository;
  late MockStorageRepository mockStorageRepository;
  late MockBackupRepository mockBackupRepository;
  late MockConnectivityApi mockConnectivityApi;
  late MockAssetMediaRepository mockAssetMediaRepository;
  late MockAssetService mockAssetService;
  late Drift db;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall methodCall) async => 'test',
    );
    db = Drift(DatabaseConnection(NativeDatabase.memory(), closeStreamsSynchronously: true));
    await StoreService.init(storeRepository: StoreRepository(db));
    await SettingsRepository.ensureInitialized(db);

    await Store.put(StoreKey.serverEndpoint, 'http://demo.immich.app');
    await Store.put(StoreKey.deviceId, 'test-ohos-device');

    registerFallbackValue(File('file'));
    registerFallbackValue(<String, String>{});
  });

  setUp(() {
    mockUploadRepository = MockUploadRepository();
    mockStorageRepository = MockStorageRepository();
    mockBackupRepository = MockBackupRepository();
    mockConnectivityApi = MockConnectivityApi();
    mockAssetMediaRepository = MockAssetMediaRepository();
    mockAssetService = MockAssetService();
    when(() => mockAssetService.getLocalAsset(any())).thenAnswer((_) async => null);
    when(() => mockAssetService.stackEditedUpload(any(), any(), any())).thenAnswer((_) async {});
    when(() => mockBackupRepository.markIfUnsupported(any(), any())).thenAnswer((_) async => false);

    sut = ForegroundUploadService(
      mockUploadRepository,
      mockStorageRepository,
      mockBackupRepository,
      mockConnectivityApi,
      mockAssetMediaRepository,
      mockAssetService,
    );
  });

  List<Map<String, String>> captureFields() {
    final captured = <Map<String, String>>[];
    when(
      () => mockUploadRepository.uploadFile(
        file: any(named: 'file'),
        originalFileName: any(named: 'originalFileName'),
        fields: any(named: 'fields'),
        cancelToken: any(named: 'cancelToken'),
        onProgress: any(named: 'onProgress'),
        logContext: any(named: 'logContext'),
      ),
    ).thenAnswer((invocation) async {
      final fields = invocation.namedArguments[#fields] as Map<String, String>;
      captured.add(Map.of(fields));
      return UploadResult.success(remoteAssetId: 'remote-${captured.length}');
    });
    return captured;
  }

  List<String> captureOriginalFileNames() {
    final captured = <String>[];
    when(
      () => mockUploadRepository.uploadFile(
        file: any(named: 'file'),
        originalFileName: any(named: 'originalFileName'),
        fields: any(named: 'fields'),
        cancelToken: any(named: 'cancelToken'),
        onProgress: any(named: 'onProgress'),
        logContext: any(named: 'logContext'),
      ),
    ).thenAnswer((invocation) async {
      captured.add(invocation.namedArguments[#originalFileName] as String);
      return UploadResult.success(remoteAssetId: 'remote-${captured.length}');
    });
    return captured;
  }

  group('uploadSingleAsset', () {
    test('OHOS cancellation during extraction never retries or uploads the still', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final asset = LocalAssetStub.image1;
      final entity = MockAssetEntity();
      final cancel = Completer<void>();
      when(() => entity.isLivePhoto).thenReturn(true);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => entity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => File('/gallery/live.jpg'));
      when(
        () => mockStorageRepository.loadOhosMotionFile(
          entity,
          abortTrigger: cancel.future,
          onStage: any(named: 'onStage'),
        ),
      ).thenAnswer((_) async {
        cancel.complete();
        return null;
      });
      await sut.uploadManual(
        [asset],
        cancelToken: cancel,
        callbacks: UploadCallbacks(onError: (_, message) => fail(message)),
      );
      verify(
        () => mockStorageRepository.loadOhosMotionFile(
          entity,
          abortTrigger: cancel.future,
          onStage: any(named: 'onStage'),
        ),
      ).called(1);
      verifyZeroInteractions(mockUploadRepository);
    });

    for (final failure in ['none', 'extract', 'upload', 'existing', 'manual', 'timeout', 'stillFailed']) {
      test('OHOS falls back to the still after one extraction failure ($failure)', () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final asset = LocalAssetStub.image1;
        final entity = MockAssetEntity();
        final still = File('/gallery/live.jpg');
        final motion = File('/cache/photo_manager/movingPhoto/live.mp4');
        when(() => entity.isLivePhoto).thenReturn(true);
        when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => entity);
        when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
        when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => still);
        var attempts = 0;
        final cancel = failure == 'manual' ? Completer<void>() : null;
        when(
          () => mockStorageRepository.loadOhosMotionFile(
            entity,
            abortTrigger: cancel?.future,
            onStage: any(named: 'onStage'),
          ),
        ).thenAnswer((invocation) async {
          attempts++;
          final stage = invocation.namedArguments[#onStage] as void Function(String);
          stage(failure == 'none' ? 'fast' : 'high');
          if (failure == 'extract') stage('timeout');
          if (failure == 'existing') stage('empty');
          if (failure == 'none') {
            stage('high_error');
            stage('export');
          }
          if (failure == 'timeout') throw TimeoutException('motion');
          if (failure == 'manual') {
            throw PlatformException(code: 'live photo error', message: 'Permission denied');
          }
          return failure == 'extract' || failure == 'existing' || failure == 'stillFailed' ? null : motion;
        });
        when(
          () => mockBackupRepository.hasUploadedStill('user', asset.checksum),
        ).thenAnswer((_) async => failure == 'existing');
        when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'live.jpg');
        final calls = <Map<Symbol, dynamic>>[];
        when(
          () => mockUploadRepository.uploadFile(
            file: any(named: 'file'),
            originalFileName: any(named: 'originalFileName'),
            fields: any(named: 'fields'),
            cancelToken: any(named: 'cancelToken'),
            livePhotoContentIdentifier: any(named: 'livePhotoContentIdentifier'),
            onProgress: any(named: 'onProgress'),
            logContext: any(named: 'logContext'),
          ),
        ).thenAnswer((call) async {
          calls.add(call.namedArguments);
          if (call.namedArguments[#file] == still) {
            call.namedArguments[#onProgress]?.call(25, 100);
          }
          return failure == 'upload' || failure == 'stillFailed'
              ? UploadResult.error(errorMessage: 'failed')
              : UploadResult.success(remoteAssetId: 'id-${calls.length}');
        });
        final errors = <String>[];
        final progress = <double>[];
        var stillUploaded = false;
        final stages = <String>[];
        final callbacks = UploadCallbacks(
          onMotionStage: (id, label, deadline) {
            expect(id, asset.id);
            stages.add(label);
          },
          onProgress: (id, name, bytes, total) => progress.add(bytes / total),
          onStillUploaded: (id, message) {
            stillUploaded = true;
            errors.add(message);
          },
          onError: (id, message) => errors.add(message),
        );
        if (cancel != null) {
          await sut.uploadManual([asset], cancelToken: cancel, callbacks: callbacks);
        } else {
          await sut.uploadSingleAsset(asset, null, userId: 'user', callbacks: callbacks);
        }
        verifyNever(() => entity.originFile);
        final complete = failure == 'none';
        final t = StaticTranslations.instance;
        expect(stages, [
          t.ohos_backup_read_photo,
          t.ohos_backup_extract_video,
          complete ? t.ohos_backup_extract_fast : t.ohos_backup_extract_high,
          if (failure == 'extract') t.ohos_backup_fast_timeout,
          if (failure == 'existing') t.ohos_backup_fast_empty,
          if (complete) ...[t.ohos_backup_high_error, t.ohos_backup_export_video],
          if (complete || failure == 'upload') t.ohos_backup_upload_video,
          if (failure != 'upload' && failure != 'existing') t.ohos_backup_upload_photo,
          if (complete) t.ohos_backup_save_result,
        ]);
        expect(attempts, 1);
        expect(errors, complete ? isEmpty : hasLength(1));
        expect(calls.map((call) => call[#file]), [
          if (complete || failure == 'upload') motion,
          if (complete ||
              failure == 'extract' ||
              failure == 'timeout' ||
              failure == 'manual' ||
              failure == 'stillFailed')
            still,
        ]);
        expect(stillUploaded, failure == 'extract' || failure == 'timeout' || failure == 'manual');
        if (failure == 'stillFailed') {
          expect(errors.single, 'failed');
        }
        if (failure == 'existing') {
          expect(errors.single, contains('ohos_backup_still_exists'));
          expect(errors.single, contains(t.ohos_backup_fast_failed));
        }
        if (failure == 'extract' || failure == 'timeout' || failure == 'manual') {
          expect(progress, [0.25]);
          expect(calls.single[#livePhotoContentIdentifier], isNull);
          expect(calls.single[#fields], isNot(contains('livePhotoVideoId')));
          expect(errors.single, contains('ohos_backup_still_only'));
          if (failure == 'manual') {
            expect(errors.single, contains('Permission denied'));
          } else if (failure == 'timeout') {
            expect(errors.single, contains(t.ohos_backup_extract_timeout));
          }
        }
        if (complete) {
          expect(calls.first[#livePhotoContentIdentifier], isNotEmpty);
          expect(calls.last[#livePhotoContentIdentifier], calls.first[#livePhotoContentIdentifier]);
          expect(calls.last[#fields]['livePhotoVideoId'], 'id-1');
        }
      });
    }

    test('should upload the motion part hidden and keep the still image visible', () async {
      final asset = LocalAssetStub.image1;
      final mockEntity = MockAssetEntity();
      final stillFile = File('/path/to/still.heic');
      final videoFile = File('/path/to/motion.mov');

      when(() => mockEntity.isLivePhoto).thenReturn(true);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => stillFile);
      when(() => mockStorageRepository.getMotionFileForAsset(asset)).thenAnswer((_) async => videoFile);
      when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'live.heic');

      final captured = captureFields();

      await sut.uploadSingleAsset(asset, null, callbacks: const UploadCallbacks());

      expect(captured, hasLength(2));
      expect(captured[0]['visibility'], equals('hidden'));
      expect(captured[0].containsKey('livePhotoVideoId'), isFalse);
      expect(captured[1].containsKey('visibility'), isFalse);
      expect(captured[1]['livePhotoVideoId'], equals('remote-1'));
    });

    test('should not set visibility for a regular photo', () async {
      final asset = LocalAssetStub.image1;
      final mockEntity = MockAssetEntity();
      final stillFile = File('/path/to/photo.jpg');

      when(() => mockEntity.isLivePhoto).thenReturn(false);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => stillFile);
      when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'photo.jpg');

      final captured = captureFields();

      await sut.uploadSingleAsset(asset, null, callbacks: const UploadCallbacks());

      expect(captured, hasLength(1));
      expect(captured[0].containsKey('visibility'), isFalse);
    });

    test('corrects the extension when iOS returns a rendered file for a .dng asset', () async {
      final asset = LocalAssetStub.image1;
      final mockEntity = MockAssetEntity();
      final stillFile = File('/path/to/IMG_6499.jpg');

      when(() => mockEntity.isLivePhoto).thenReturn(false);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => stillFile);
      when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'IMG_6499.dng');

      final names = captureOriginalFileNames();

      await sut.uploadSingleAsset(asset, null, callbacks: const UploadCallbacks());

      expect(names, equals(['IMG_6499.jpg']));
    });

    test('keeps the .dng extension for a genuine RAW original', () async {
      final asset = LocalAssetStub.image1;
      final mockEntity = MockAssetEntity();
      final stillFile = File('/path/to/IMG_5210.dng');

      when(() => mockEntity.isLivePhoto).thenReturn(false);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => stillFile);
      when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'IMG_5210.dng');

      final names = captureOriginalFileNames();

      await sut.uploadSingleAsset(asset, null, callbacks: const UploadCallbacks());

      expect(names, equals(['IMG_5210.dng']));
    });

    test('borrows the extension from the asset name for an extensionless name (DJI/Fusion)', () async {
      final asset = LocalAssetStub.image1;
      final mockEntity = MockAssetEntity();
      final stillFile = File('/path/to/DJI_0001');

      when(() => mockEntity.isLivePhoto).thenReturn(false);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => stillFile);
      when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'DJI_0001');

      final names = captureOriginalFileNames();

      await sut.uploadSingleAsset(asset, null, callbacks: const UploadCallbacks());

      expect(names, equals(['DJI_0001.jpg']));
    });

    test('stacks a plain photo after its upload', () async {
      final asset = LocalAssetStub.image1.copyWith(checksum: 'sha');
      final mockEntity = MockAssetEntity();
      final stillFile = File('/path/to/photo.jpg');

      when(() => mockEntity.isLivePhoto).thenReturn(false);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => stillFile);
      when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'photo.jpg');
      captureFields();

      await sut.uploadSingleAsset(asset, null, callbacks: const UploadCallbacks());

      verify(() => mockAssetService.getLocalAsset(asset.id)).called(1);
      verify(() => mockAssetService.stackEditedUpload(asset.localId!, 'remote-1', 'sha')).called(1);
      verifyNoMoreInteractions(mockAssetService);
    });

    test('stacks the still of a live photo, not its video', () async {
      final asset = LocalAssetStub.image1.copyWith(checksum: 'sha');
      final mockEntity = MockAssetEntity();
      final stillFile = File('/path/to/still.heic');
      final videoFile = File('/path/to/motion.mov');

      when(() => mockEntity.isLivePhoto).thenReturn(true);
      when(() => mockStorageRepository.getAssetEntityForAsset(asset)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(asset.id)).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(asset.id)).thenAnswer((_) async => stillFile);
      when(() => mockStorageRepository.getMotionFileForAsset(asset)).thenAnswer((_) async => videoFile);
      when(() => mockAssetMediaRepository.getOriginalFilename(asset.id)).thenAnswer((_) async => 'live.heic');
      captureFields();

      await sut.uploadSingleAsset(asset, null, callbacks: const UploadCallbacks());

      verify(() => mockAssetService.getLocalAsset(asset.id)).called(1);
      verify(() => mockAssetService.stackEditedUpload(asset.localId!, 'remote-2', 'sha')).called(1);
      verifyNoMoreInteractions(mockAssetService);
    });

    test('does not upload a photo the server already has', () async {
      final asset = LocalAssetStub.image1.copyWith(checksum: 'sha');
      final succeeded = <String>[];
      when(() => mockAssetService.getLocalAsset(asset.id)).thenAnswer((_) async => asset.copyWith(remoteId: 'remote'));

      await sut.uploadSingleAsset(
        asset,
        null,
        callbacks: UploadCallbacks(onSuccess: (_, remoteId) => succeeded.add(remoteId)),
      );

      expect(succeeded, equals(['remote']));
      verify(() => mockAssetService.stackEditedUpload(asset.localId!, 'remote', 'sha')).called(1);
      verifyZeroInteractions(mockStorageRepository);
      verifyZeroInteractions(mockUploadRepository);
    });
  });

  group('uploadCandidates', () {
    test('skips and reports a file the server does not accept in both backup runs and manual upload', () async {
      final refused = LocalAssetStub.image1;
      final accepted = LocalAssetStub.image2;
      final mockEntity = MockAssetEntity();
      final errors = <String>[];
      final callbacks = UploadCallbacks(onError: (id, _) => errors.add(id));

      when(() => mockEntity.isLivePhoto).thenReturn(false);
      when(() => mockStorageRepository.clearCache()).thenAnswer((_) async {});
      when(() => mockStorageRepository.getAssetEntityForAsset(refused)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.getAssetEntityForAsset(accepted)).thenAnswer((_) async => mockEntity);
      when(() => mockStorageRepository.isAssetAvailableLocally(any())).thenAnswer((_) async => true);
      when(() => mockStorageRepository.getFileForAsset(refused.id)).thenAnswer((_) async => File('/path/AAAAA.djvu'));
      when(() => mockStorageRepository.getFileForAsset(accepted.id)).thenAnswer((_) async => File('/path/IMG_1.JPG'));
      when(() => mockAssetMediaRepository.getOriginalFilename(refused.id)).thenAnswer((_) async => 'AAAAA');
      when(() => mockAssetMediaRepository.getOriginalFilename(accepted.id)).thenAnswer((_) async => 'IMG_1.JPG');
      when(
        () => mockBackupRepository.getCandidates('user', applyExternalMatching: true),
      ).thenAnswer((_) async => [refused, accepted]);
      when(() => mockBackupRepository.externalPhotoMatchingEnabled()).thenAnswer((_) async => false);
      when(() => mockBackupRepository.externalVideoMatchingEnabled()).thenAnswer((_) async => false);
      when(() => mockBackupRepository.markIfUnsupported(refused.id, '.djvu')).thenAnswer((_) async => true);
      when(() => mockConnectivityApi.getCapabilities()).thenAnswer((_) async => [NetworkCapability.unmetered]);
      final uploaded = captureOriginalFileNames();

      await sut.uploadCandidates('user', Completer(), callbacks: callbacks);
      await sut.uploadCandidates('user', Completer(), callbacks: callbacks, useSequentialUpload: true);

      expect(uploaded, ['IMG_1.JPG', 'IMG_1.JPG']);
      expect(errors, [refused.localId, refused.localId]);

      await sut.uploadManual([refused], callbacks: callbacks);

      expect(uploaded, hasLength(2));
      expect(errors, [refused.localId, refused.localId, refused.localId]);
    });
  });
}
