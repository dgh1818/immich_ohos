import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/services/ohos_live_photo_metadata.dart';
import 'package:logging/logging.dart';
import 'package:ohos_http/ohos_http.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

const _directoryPrefix = 'immich-live-photo-';
const _sidecarField = 'sidecarData';
const _sidecarContentType = 'application/rdf+xml';
final _logger = Logger('OhosLivePhotoSidecar');

String ohosLivePhotoContentIdentifier(String assetId) =>
    const Uuid().v5(Namespace.oid.value, jsonEncode([Store.get(StoreKey.deviceId), assetId]));

Future<File> createOhosLivePhotoSidecar(String contentIdentifier, {bool background = false}) async {
  if (!Uuid.isValidUUID(fromString: contentIdentifier)) {
    throw ArgumentError.value(contentIdentifier, 'contentIdentifier');
  }

  // Queued files must survive app restarts and cache eviction while the worker owns the task.
  final root = background ? await getApplicationSupportDirectory() : Directory.systemTemp;
  final directory = await root.createTemp(_directoryPrefix);
  final sidecar = File(p.join(directory.path, '$contentIdentifier.xmp'));
  try {
    return await sidecar.writeAsBytes(xmpContentIdentifierPacket(contentIdentifier), flush: true);
  } catch (_) {
    deleteOhosLivePhotoSidecar(sidecar);
    rethrow;
  }
}

void deleteOhosLivePhotoSidecar(File sidecar) {
  try {
    if (sidecar.existsSync()) {
      sidecar.deleteSync();
    }
    if (sidecar.parent.existsSync()) {
      sidecar.parent.deleteSync();
    }
  } on FileSystemException catch (error) {
    _logger.warning('Could not delete temporary Live Photo sidecar', error);
  }
}

void addOhosLivePhotoSidecarPart(OhosMultipartRequest request, File? sidecar, String originalFileName) {
  if (sidecar != null) {
    // Immich applies a preceding filename form field to every file, including the XMP.
    request.fields.remove('filename');
    request.files.add(
      OhosMultipartFile(
        field: _sidecarField,
        filePath: sidecar.path,
        filename: '$originalFileName.xmp',
        contentType: _sidecarContentType,
      ),
    );
  }
}

Future<UploadTask> withOhosLivePhotoSidecar(UploadTask task, String mediaPath, String? contentIdentifier) async {
  if (contentIdentifier == null || !CurrentPlatform.isOhos) {
    return task;
  }

  final sidecar = await createOhosLivePhotoSidecar(contentIdentifier, background: true);
  return MultiUploadTask(
    taskId: task.taskId,
    displayName: task.displayName,
    httpRequestMethod: task.httpRequestMethod,
    url: task.url,
    headers: task.headers,
    files: [
      (task.fileField, mediaPath, 'application/octet-stream'),
      (_sidecarField, sidecar.path, _sidecarContentType),
    ],
    fields: Map.of(task.fields)..remove('filename'),
    metaData: task.metaData,
    group: task.group,
    requiresWiFi: task.requiresWiFi,
    priority: task.priority,
    updates: task.updates,
    retries: task.retries,
    creationTime: task.creationTime,
    options: task.options,
  );
}

String? _taskFilePath(Task task, String field) {
  if (!CurrentPlatform.isOhos || task is! MultiUploadTask) {
    return null;
  }
  final index = task.fileFields.indexOf(field);
  return index >= 0 && index < task.filenames.length ? task.filenames[index] : null;
}

String? ohosLivePhotoTaskMediaPath(Task task) =>
    ohosLivePhotoTaskContentIdentifier(task) == null ? null : _taskFilePath(task, 'assetData');

String? ohosLivePhotoTaskContentIdentifier(Task task) {
  final path = _taskFilePath(task, _sidecarField);
  if (path == null || p.extension(path) != '.xmp' || !p.basename(p.dirname(path)).startsWith(_directoryPrefix)) {
    return null;
  }

  // Both halves use the identifier in the persisted task, even if the app restarts.
  final contentIdentifier = p.basenameWithoutExtension(path);
  return Uuid.isValidUUID(fromString: contentIdentifier) ? contentIdentifier : null;
}

Future<void> deleteOhosLivePhotoTaskSidecar(Task task) async {
  final path = _taskFilePath(task, _sidecarField);
  if (path == null || ohosLivePhotoTaskContentIdentifier(task) == null) {
    return;
  }

  try {
    final root = await getApplicationSupportDirectory();
    if (p.equals(p.dirname(p.dirname(path)), root.path)) {
      deleteOhosLivePhotoSidecar(File(path));
    }
  } catch (error) {
    _logger.warning('Could not locate the background Live Photo sidecar', error);
  }
}
