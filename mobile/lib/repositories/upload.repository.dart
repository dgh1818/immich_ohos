import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/ohos_live_photo_sidecar.service.dart';
import 'package:logging/logging.dart';
import 'package:ohos_http/ohos_http.dart';

final uploadRepositoryProvider = Provider((ref) => UploadRepository());

class UploadRepository {
  final Logger logger = Logger('UploadRepository');
  void Function(TaskStatusUpdate)? onUploadStatus;
  void Function(TaskProgressUpdate)? onTaskProgress;

  UploadRepository() {
    FileDownloader().registerCallbacks(
      group: kBackupGroup,
      taskStatusCallback: (update) => onUploadStatus?.call(update),
      taskProgressCallback: (update) => onTaskProgress?.call(update),
    );
    FileDownloader().registerCallbacks(
      group: kBackupLivePhotoGroup,
      taskStatusCallback: (update) => onUploadStatus?.call(update),
      taskProgressCallback: (update) => onTaskProgress?.call(update),
    );
    FileDownloader().registerCallbacks(
      group: kManualLivePhotoGroup,
      taskStatusCallback: (update) => onUploadStatus?.call(update),
      taskProgressCallback: (update) => onTaskProgress?.call(update),
    );
    FileDownloader().registerCallbacks(
      group: kManualUploadGroup,
      taskStatusCallback: (update) => onUploadStatus?.call(update),
      taskProgressCallback: (update) => onTaskProgress?.call(update),
    );
  }

  Future<List<bool>> enqueueBackgroundAll(List<UploadTask> tasks) {
    return FileDownloader().enqueueAll(tasks);
  }

  Future<void> deleteDatabaseRecords(String group) {
    return FileDownloader().database.deleteAllRecords(group: group);
  }

  Future<int> reset(String group) {
    return FileDownloader().reset(group: group);
  }

  Future<bool> cancelTasksWithIds(Iterable<String> ids) {
    return FileDownloader().cancelTasksWithIds(ids);
  }

  /// Get a list of tasks that are ENQUEUED or RUNNING
  Future<List<Task>> getActiveTasks(String group) {
    return FileDownloader().allTasks(group: group);
  }

  Future<void> start() {
    return FileDownloader().start();
  }

  Future<void> confirmOhosDuplicateLivePhoto(String photoId, String videoId, {Future<void>? abortTrigger}) async {
    final endpoint = Store.get(StoreKey.serverEndpoint);
    final uri = Uri.parse('$endpoint/assets/${Uri.encodeComponent(photoId)}');
    Future<Map<String, dynamic>> request(String method) async {
      final request = AbortableRequest(method, uri, abortTrigger: abortTrigger);
      request.headers.addAll(ApiService.getAuthenticatedRequestHeaders(uri.toString()));
      if (method == 'PUT') {
        request.headers['Content-Type'] = 'application/json';
        request.body = jsonEncode({'livePhotoVideoId': videoId});
      }
      final response = await NetworkRepository.client.send(request);
      final body = await response.stream.bytesToString();
      if (response.statusCode != 200) {
        throw ClientException('Live Photo link check failed (HTTP ${response.statusCode})', uri);
      }
      return jsonDecode(body) as Map<String, dynamic>;
    }

    final linkedVideo = (await request('GET'))['livePhotoVideoId'];
    if (linkedVideo == videoId) {
      return;
    }
    if (linkedVideo != null) {
      throw ClientException('Live Photo already links to a different video', uri);
    }
    if ((await request('PUT'))['livePhotoVideoId'] != videoId) {
      throw ClientException('Server did not confirm the Live Photo link', uri);
    }
  }

  Future<UploadResult> uploadFile({
    required File file,
    required String originalFileName,
    required Map<String, String> fields,
    required Completer<void>? cancelToken,
    void Function(int bytes, int totalBytes)? onProgress,
    required String logContext,
    Client? httpClient,
    String? livePhotoContentIdentifier,
    String? uploadChecksum,
  }) async {
    final String savedEndpoint = Store.get(StoreKey.serverEndpoint);
    final Uri uploadUri = Uri.parse('$savedEndpoint/assets');

    ProgressMultipartRequest buildRequest() {
      final request = ProgressMultipartRequest(
        'POST',
        uploadUri,
        abortTrigger: cancelToken?.future,
        onProgress: onProgress,
      );
      request.fields.addAll(fields);
      request.files.add(MultipartFile("assetData", file.openRead(), file.lengthSync(), filename: originalFileName));
      return request;
    }

    File? sidecar;

    OhosMultipartRequest buildOhosRequest() {
      final request = OhosMultipartRequest('POST', uploadUri);
      request.headers.addAll(ApiService.getAuthenticatedRequestHeaders(uploadUri.toString()));
      if (uploadChecksum != null) {
        request.headers['x-immich-checksum'] = uploadChecksum;
      }
      request.fields.addAll(fields);
      request.files.add(
        OhosMultipartFile(
          field: 'assetData',
          filePath: file.path,
          filename: originalFileName,
          contentType: 'application/octet-stream',
        ),
      );
      addOhosLivePhotoSidecarPart(request, sidecar, originalFileName);
      request.onProgress = onProgress;
      request.abortTrigger = cancelToken?.future;
      return request;
    }

    try {
      if (Platform.isOhos && livePhotoContentIdentifier != null) {
        sidecar = await createOhosLivePhotoSidecar(livePhotoContentIdentifier);
      }
      final client = httpClient ?? NetworkRepository.client;
      StreamedResponse response;
      try {
        response = Platform.isOhos
            ? await NetworkRepository.client.send(buildOhosRequest())
            : await client.send(buildRequest());
      } on RequestAbortedException {
        rethrow;
      } on ClientException catch (error) {
        logger.warning("Upload $logContext failed before a response, resending once", error);
        response = Platform.isOhos
            ? await NetworkRepository.client.send(buildOhosRequest())
            : await client.send(buildRequest());
      }
      final responseBodyString = await response.stream.bytesToString();

      if (![200, 201].contains(response.statusCode)) {
        String? errorMessage;

        if (response.statusCode == 413) {
          errorMessage = 'Error(413) File is too large to upload';
          return UploadResult.error(statusCode: response.statusCode, errorMessage: errorMessage);
        }

        try {
          final error = jsonDecode(responseBodyString);
          errorMessage = error['message'] ?? error['error'];
        } catch (_) {
          errorMessage = responseBodyString.isNotEmpty
              ? responseBodyString
              : 'Upload failed with status ${response.statusCode}';
        }

        return UploadResult.error(statusCode: response.statusCode, errorMessage: errorMessage);
      }

      late Map<String, dynamic> responseBody;
      late String remoteAssetId;
      try {
        responseBody = jsonDecode(responseBodyString) as Map<String, dynamic>;
        remoteAssetId = responseBody['id'] as String;
      } catch (e) {
        return UploadResult.error(errorMessage: 'Failed to parse server response');
      }
      final videoId = fields['livePhotoVideoId'];
      if (Platform.isOhos && videoId != null && responseBody['status'] == 'duplicate') {
        await confirmOhosDuplicateLivePhoto(remoteAssetId, videoId, abortTrigger: cancelToken?.future);
      }
      return UploadResult.success(remoteAssetId: remoteAssetId);
    } on RequestAbortedException {
      logger.warning("Upload $logContext was cancelled");
      return UploadResult.cancelled();
    } catch (error, stackTrace) {
      logger.warning("Error uploading $logContext", error, stackTrace);
      return UploadResult(isSuccess: false, isCancelled: false, errorMessage: error.toString(), error: error);
    } finally {
      if (sidecar != null) {
        deleteOhosLivePhotoSidecar(sidecar);
      }
    }
  }
}

class ProgressMultipartRequest extends MultipartRequest with Abortable {
  ProgressMultipartRequest(super.method, super.url, {this.abortTrigger, this.onProgress});

  @override
  final Future<void>? abortTrigger;

  final void Function(int bytes, int totalBytes)? onProgress;

  @override
  ByteStream finalize() {
    final byteStream = super.finalize();
    if (onProgress == null) {
      return byteStream;
    }

    final total = contentLength;
    var bytes = 0;
    final stream = byteStream.transform(
      StreamTransformer.fromHandlers(
        handleData: (List<int> data, EventSink<List<int>> sink) {
          bytes += data.length;
          onProgress!(bytes, total);
          sink.add(data);
        },
      ),
    );
    return ByteStream(stream);
  }
}

class UploadResult {
  final bool isSuccess;
  final bool isCancelled;
  final String? remoteAssetId;
  final String? errorMessage;
  final int? statusCode;
  final Object? error;

  const UploadResult({
    required this.isSuccess,
    required this.isCancelled,
    this.remoteAssetId,
    this.errorMessage,
    this.statusCode,
    this.error,
  });

  factory UploadResult.success({required String remoteAssetId}) {
    return UploadResult(isSuccess: true, isCancelled: false, remoteAssetId: remoteAssetId);
  }

  factory UploadResult.error({String? errorMessage, int? statusCode}) {
    return UploadResult(isSuccess: false, isCancelled: false, errorMessage: errorMessage, statusCode: statusCode);
  }

  factory UploadResult.cancelled() {
    return const UploadResult(isSuccess: false, isCancelled: true);
  }
}
