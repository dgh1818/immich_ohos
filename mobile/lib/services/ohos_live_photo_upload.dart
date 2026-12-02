import 'dart:async';
import 'dart:io';

import 'package:immich_mobile/services/ohos_live_photo_metadata.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const _prefix = 'immich-embedded-live-photo-';
const _photoName = 'photo.jpg';
const _videoName = 'motion.mp4';
final _logger = Logger('OhosLivePhotoUpload');

class OhosLivePhotoUpload {
  final File photo;
  final File video;
  final String sourceChecksum;
  final String photoChecksum;
  final String videoChecksum;

  const OhosLivePhotoUpload(this.photo, this.video, this.sourceChecksum, this.photoChecksum, this.videoChecksum);

  static Future<OhosLivePhotoUpload?> prepare(FutureOr<File?> originalPhoto, File video, {bool queued = false}) async {
    if (!Platform.isOhos) {
      return null;
    }
    Directory? directory;
    try {
      final photo = await originalPhoto;
      if (photo == null) {
        return null;
      }
      final offsets = await livePhotoInsertionOffsets(photo, video);
      if (offsets == null) {
        return null;
      }
      final checksum = await livePhotoFileChecksum(photo);
      final root = queued ? await getApplicationSupportDirectory() : Directory.systemTemp;
      directory = await root.createTemp(_prefix);
      final stagedPhoto = File(p.join(directory.path, _photoName));
      final stagedVideo = File(p.join(directory.path, _videoName));
      final (identifier, videoChecksum) = await writeEmbeddedLivePhotoVideo(
        video,
        stagedVideo,
        expectedSize: offsets.$2,
        photoChecksum: checksum,
      );
      final photoChecksum = await writeEmbeddedLivePhotoImage(
        photo,
        stagedPhoto,
        insertionOffset: offsets.$1,
        identifier: identifier,
        sourceChecksum: checksum,
      );
      return OhosLivePhotoUpload(stagedPhoto, stagedVideo, checksum, photoChecksum, videoChecksum);
    } catch (error, stackTrace) {
      _logger.warning('Could not prepare embedded Live Photo copies', error, stackTrace);
      if (directory != null) {
        _deleteCopies(directory);
      }
      return null;
    }
  }

  void dispose() => _deleteCopies(photo.parent);
}

Future<File?> queuedEmbeddedLivePhoto(String videoPath) async {
  final directory = File(videoPath).parent;
  return await _isQueuedCopy(videoPath) && p.basename(videoPath) == _videoName
      ? File(p.join(directory.path, _photoName))
      : null;
}

Future<void> deleteQueuedEmbeddedLivePhoto(String path) async {
  if (await _isQueuedCopy(path)) {
    _deleteCopies(File(path).parent);
  }
}

Future<bool> _isQueuedCopy(String path) async {
  final directory = File(path).parent;
  if (!Platform.isOhos ||
      !(p.basename(path) == _photoName || p.basename(path) == _videoName) ||
      !p.basename(directory.path).startsWith(_prefix)) {
    return false;
  }
  return p.equals(directory.parent.path, (await getApplicationSupportDirectory()).path);
}

void _deleteCopies(Directory directory) {
  try {
    for (final name in [_photoName, _videoName]) {
      final file = File(p.join(directory.path, name));
      if (file.existsSync()) {
        file.deleteSync();
      }
    }
    if (directory.existsSync()) {
      directory.deleteSync();
    }
  } on FileSystemException catch (error) {
    _logger.warning('Could not remove embedded Live Photo copies', error);
  }
}
