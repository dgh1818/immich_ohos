import 'dart:io';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const _prefix = 'immich-embedded-live-photo-';
const _photoName = 'photo.jpg';
const _videoName = 'motion.mp4';
final _logger = Logger('OhosLivePhotoUpload');

// photo_manager creates a unique directory per extraction. Never remove a gallery original.
Future<void> deleteOhosUploadCache(File file) async {
  final directory = file.parent;
  final kind = p.basename(directory.parent.path);
  if (kind != 'movingPhoto' && kind != 'originalPhoto' && kind != 'originalVideo') {
    return;
  }
  try {
    final root = p.join((await getTemporaryDirectory()).path, 'photo_manager', kind);
    if (!p.equals(directory.parent.path, root) || !file.existsSync()) {
      return;
    }
    await file.delete();
    await directory.delete();
  } catch (error) {
    _logger.warning('Could not remove upload cache file', error);
  }
}

// Finish and clean up embedded pairs queued by previous versions.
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
  if (Platform.operatingSystem != 'ohos' ||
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
