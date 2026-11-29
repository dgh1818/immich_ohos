import 'dart:async';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:flutter/services.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/domain/models/album/local_album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/local_album.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/local_asset.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/trashed_local_asset.repository.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:logging/logging.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

const String _kHashCancelledCode = "HASH_CANCELLED";

class HashService {
  final int _batchSize;
  final LocalAlbumRepository _localAlbumRepository;
  final LocalAssetRepository _localAssetRepository;
  final TrashedLocalAssetRepository _trashedLocalAssetRepository;
  final NativeSyncApiOhos _nativeSyncApi;
  final bool Function()? _cancelChecker;
  final Completer<void>? _cancellation;
  final _log = Logger('HashService');

  HashService({
    required this._localAlbumRepository,
    required this._localAssetRepository,
    required this._trashedLocalAssetRepository,
    required NativeSyncApiOhos nativeSyncApi,
    bool Function()? cancelChecker,
    this._cancellation,
    int? batchSize,
  }) : _nativeSyncApi = nativeSyncApi,
       _cancelChecker = cancelChecker,
       _batchSize = batchSize ?? kBatchHashFileLimit {
    // Stop the in-flight native hash call promptly on cancellation; the loops
    // below also observe [isCancelled] to bail between batches.
    if (!Platform.isOhos) {
      unawaited(_cancellation?.future.then((_) => _nativeSyncApi.cancelHashing().onError(_log.warning)));
    }
  }

  bool get isCancelled => (_cancelChecker?.call() ?? false) || (_cancellation?.isCompleted ?? false);
  int hashedCount = 0;
  int toHashCount = 0;
  bool _startedBackgroundTransfer = false;

  Future<void> hashAssets() async {
    _startedBackgroundTransfer = false;
    _log.info("Starting hashing of assets");
    final isOhos = Platform.isOhos;
    var hashingActive = true;
    Future<void>? cancelHashing;
    if (isOhos) {
      unawaited(
        _cancellation?.future.then((_) {
          if (hashingActive) {
            cancelHashing = Future<void>.sync(_nativeSyncApi.cancelHashing).onError(_log.warning);
          }
        }),
      );
    } else {
      unawaited(WakelockPlus.enable());
    }
    final Stopwatch stopwatch = Stopwatch()..start();
    try {
      if (isOhos) {
        try {
          await WakelockPlus.enable();
        } catch (error, stack) {
          _log.warning('Failed to enable OHOS wakelock for hashing', error, stack);
        }
      }
      // Migrate hashes from cloud ID to local ID so we don't have to re-hash them
      await _localAssetRepository.reconcileHashesFromCloudId();

      // Sorted by backupSelection followed by isCloud
      final localAlbums = await _localAlbumRepository.getBackupAlbums();

      for (final album in localAlbums) {
        if (isCancelled) {
          _log.warning("Hashing cancelled. Stopped processing albums.");
          break;
        }

        final assetsToHash = await _localAlbumRepository.getAssetsToHash(album.id);
        if (assetsToHash.isNotEmpty && !_startedBackgroundTransfer && Platform.isOhos) {
          _log.info('Requesting OHOS DATA_TRANSFER long-running task before hashing ${assetsToHash.length} assets');
          try {
            final notificationId = await _nativeSyncApi.startBackgroundTransfer();
            _log.info('OHOS hashing background-transfer request completed: notificationId=$notificationId');
            _startedBackgroundTransfer = true;
          } catch (error, stack) {
            // Keep hashing if the OHOS long-running task cannot be started.
            _log.warning(
              'OHOS hashing background-transfer request failed; continuing hashing without it',
              error,
              stack,
            );
          }
        }
        toHashCount = assetsToHash.length;
        hashedCount = 0;
        if (assetsToHash.isNotEmpty) {
          await _hashAssets(album, assetsToHash);
        }
      }
      if (CurrentPlatform.isAndroid && localAlbums.isNotEmpty) {
        final backupAlbumIds = localAlbums.map((e) => e.id);
        final trashedToHash = await _trashedLocalAssetRepository.getAssetsToHash(backupAlbumIds);
        if (trashedToHash.isNotEmpty) {
          final pseudoAlbum = LocalAlbum(id: '-pseudoAlbum', name: 'Trash', updatedAt: DateTime.now());
          await _hashAssets(pseudoAlbum, trashedToHash, isTrashed: true);
        }
      }
    } on PlatformException catch (e, s) {
      if (e.code == _kHashCancelledCode) {
        _log.warning("Hashing cancelled by platform");
        return;
      }
      _log.severe("Native hashing failed: ${e.code}", e, s);
    } catch (e, s) {
      _log.severe("Error during hashing", e, s);
    } finally {
      if (isOhos) {
        // Close the cancellation window before cleanup can yield.
        hashingActive = false;
        await cancelHashing;
        try {
          await WakelockPlus.disable();
        } catch (error, stack) {
          _log.warning('Failed to disable OHOS wakelock after hashing', error, stack);
        }
      } else {
        unawaited(WakelockPlus.disable());
      }
      stopwatch.stop();
      _log.info("Hashing took - ${stopwatch.elapsedMilliseconds}ms");
      if (_startedBackgroundTransfer && Platform.isOhos) {
        final backupEnabled = Store.get(StoreKey.enableBackup, false);
        if (!backupEnabled) {
          try {
            await _nativeSyncApi.stopBackgroundTransfer();
            _log.info('Stopped OHOS DATA_TRANSFER long-running task after hashing');
          } catch (error, stack) {
            // Ignore cleanup failures on OHOS.
            _log.warning('Failed to stop OHOS DATA_TRANSFER long-running task after hashing', error, stack);
          }
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          try {
            final backupTasks = await FileDownloader().allTasks(group: kBackupGroup);
            final livePhotoTasks = await FileDownloader().allTasks(group: kBackupLivePhotoGroup);
            if (backupTasks.isEmpty && livePhotoTasks.isEmpty) {
              await _nativeSyncApi.stopBackgroundTransfer();
              _log.info('Stopped OHOS DATA_TRANSFER task after confirming there are no active upload tasks');
            }
          } catch (error, stack) {
            // Ignore cleanup failures on OHOS.
            _log.warning(
              'Failed while checking active uploads/stopping OHOS DATA_TRANSFER task after hashing',
              error,
              stack,
            );
          }
        }
      }
    }
  }

  /// Processes a list of [LocalAsset]s, storing their hash and updating the assets in the DB
  /// with hash for those that were successfully hashed. Hashes are looked up in a table
  /// [LocalAssetHashEntity] by local id. Only missing entries are newly hashed and added to the DB.
  Future<void> _hashAssets(LocalAlbum album, List<LocalAsset> assetsToHash, {bool isTrashed = false}) async {
    final toHash = <String, LocalAsset>{};

    for (final asset in assetsToHash) {
      if (isCancelled) {
        _log.warning("Hashing cancelled. Stopped processing assets.");
        return;
      }

      toHash[asset.id] = asset;
      if (toHash.length == _batchSize) {
        await _processBatch(album, toHash, isTrashed);
        toHash.clear();
      }
    }

    await _processBatch(album, toHash, isTrashed);
  }

  /// Processes a batch of assets.
  Future<void> _processBatch(LocalAlbum album, Map<String, LocalAsset> toHash, bool isTrashed) async {
    if (toHash.isEmpty) {
      return;
    }

    _log.fine("Hashing ${toHash.length} files");

    final hashed = <String, String>{};
    final hashResults = await _nativeSyncApi.hashAssets(
      toHash.keys.toList(),
      allowNetworkAccess: album.backupSelection == BackupSelection.selected,
    );
    assert(
      hashResults.length == toHash.length,
      "Hashes length does not match toHash length: ${hashResults.length} != ${toHash.length}",
    );

    for (int i = 0; i < hashResults.length; i++) {
      if (isCancelled) {
        _log.warning("Hashing cancelled. Stopped processing batch.");
        return;
      }

      final hashResult = hashResults[i];
      final asset = toHash[hashResult.assetId];
      if (hashResult.hash != null && hashResult.hash!.isNotEmpty) {
        hashed[hashResult.assetId] = hashResult.hash!;
      } else {
        _log.warning(
          "Failed to hash asset with id: ${hashResult.assetId}, name: ${asset?.name}, createdAt: ${asset?.createdAt}, from album: ${album.name}. Error: ${hashResult.error ?? "unknown"}",
        );
      }
      hashedCount++;
      if (Platform.isOhos && toHashCount > 0) {
        final progress = (hashedCount.toDouble() / toHashCount.toDouble()) * 100;
        try {
          await _nativeSyncApi.updateBackgroundTransferProgress(progress, "正在Hash ${album.name}", asset?.name ?? "");
        } catch (_) {
          // Ignore progress failures on OHOS.
        }
      }
    }

    _log.fine("Hashed ${hashed.length}/${toHash.length} assets");
    if (isTrashed) {
      await _trashedLocalAssetRepository.updateHashes(hashed);
    } else {
      await _localAssetRepository.updateHashes(hashed);
    }
  }
}
