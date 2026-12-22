import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/services/background_worker.service.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/platform/background_worker_api.g.dart';
import 'package:immich_mobile/platform/background_worker_lock_api.g.dart';
import 'package:immich_mobile/platform/connectivity_api.g.dart';
import 'package:immich_mobile/platform/local_image_api.g.dart';
import 'package:immich_mobile/platform/local_image_api_ohos.g.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/platform/network_api.g.dart';
import 'package:immich_mobile/platform/permission_api.g.dart';
import 'package:immich_mobile/platform/remote_image_api.g.dart';
import 'package:immich_mobile/platform/remote_image_api_ohos.g.dart';

final backgroundWorkerFgServiceProvider = Provider((_) => BackgroundWorkerFgService(BackgroundWorkerFgHostApi()));

final backgroundWorkerLockServiceProvider = Provider<BackgroundWorkerLockService>(
  (_) => BackgroundWorkerLockService(BackgroundWorkerLockApi()),
);

final nativeSyncApiProvider = Provider<NativeSyncApiOhos>((_) => NativeSyncApiOhos());

final permissionApiProvider = Provider<PermissionApi>((_) => PermissionApi());

final connectivityApiProvider = Provider<ConnectivityApi>((_) => ConnectivityApi());

// OHOS receives the viewer's HDR intent when decoding a local PixelMap.
final localImageApi = (() {
  final api = LocalImageApi();
  final ohosApi = LocalImageApiOhos();
  return (
    requestImage:
        (
          String assetId, {
          required int requestId,
          required int width,
          required int height,
          required bool isVideo,
          required bool preferEncoded,
          required bool allowHdr,
        }) => CurrentPlatform.isOhos
        ? ohosApi.requestImage(
            assetId,
            requestId: requestId,
            width: width,
            height: height,
            isVideo: isVideo,
            preferEncoded: preferEncoded,
            allowHdr: allowHdr,
          )
        : api.requestImage(
            assetId,
            requestId: requestId,
            width: width,
            height: height,
            isVideo: isVideo,
            preferEncoded: preferEncoded,
          ),
    cancelRequest: CurrentPlatform.isOhos ? ohosApi.cancelRequest : api.cancelRequest,
    getThumbhash: CurrentPlatform.isOhos ? ohosApi.getThumbhash : api.getThumbhash,
  );
})();

final remoteImageApi = (() {
  if (CurrentPlatform.isOhos) {
    final api = RemoteImageApiOhos();
    return (requestImage: api.requestImage, cancelRequest: api.cancelRequest, clearCache: api.clearCache);
  }
  final api = RemoteImageApi();
  return (requestImage: api.requestImage, cancelRequest: api.cancelRequest, clearCache: api.clearCache);
})();

final networkApi = NetworkApi();
