import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/utils/async_mutex.dart';
import 'package:logging/logging.dart';
import 'package:stream_transform/stream_transform.dart';

/// Compares the original file sizes for already-identified media candidates.
class ExternalMediaSizeMatcher {
  ExternalMediaSizeMatcher({
    this.getLocalSizes,
    this.getRemoteSize,
    this.getRemoteTail,
    this.retryDelay = const Duration(minutes: 1),
    this.batchBudget = const Duration(seconds: 15),
  });

  final Future<Map<String, List<int>>> Function(List<String> ids)? getLocalSizes;
  final Future<int?> Function(String id)? getRemoteSize;
  final Future<List<int>?> Function(String id, int size)? getRemoteTail;
  final Duration retryDelay;
  final Duration batchBudget;
  final _mutex = AsyncMutex();
  final _local = <String, ({int modified, int bytes, int stillBytes, DateTime checked})>{};
  final _remote = <String, ({String version, int bytes, DateTime checked})>{};
  final _still = <String, ({String version, int bytes, DateTime checked})>{};

  String _version(QueryRow row) =>
      '${row.data['remote_modified']}:${row.readNullable<String>('remote_checksum')}:${row.data['remote_size']}';

  String _videoVersion(QueryRow row) =>
      '${row.data['video_modified']}:${row.data['video_checksum']}:${row.data['video_size']}';

  bool _valid(({String version, int bytes, DateTime checked})? cached, String version) =>
      cached != null &&
      cached.version == version &&
      (cached.bytes > 0 || DateTime.now().difference(cached.checked) < retryDelay);

  int? _remoteSize(QueryRow row) {
    final size = row.readNullable<int>('remote_size');
    if (size != null && size > 0) return size;
    final cached = _remote[row.read<String>('remote_id')];
    return _valid(cached, _version(row)) ? cached!.bytes : null;
  }

  int? _videoSize(QueryRow row) {
    final size = row.readNullable<int>('video_size');
    if (size != null && size > 0) return size;
    final cached = _remote[row.read<String>('video_id')];
    return _valid(cached, _videoVersion(row)) ? cached!.bytes : null;
  }

  int? _effectiveRemoteSize(QueryRow row, int localSize) {
    final size = _remoteSize(row);
    if (size == null || size <= 0 || row.data['local_live'] != 1 || size == localSize) return size;
    final cached = _still[row.read<String>('remote_id')];
    return _valid(cached, _version(row)) ? cached!.bytes : null;
  }

  Future<List<int>?> _loadRemoteTail(String id, int size) async {
    if (getRemoteTail != null) return getRemoteTail!(id, size);
    final endpoint = Store.tryGet(StoreKey.serverEndpoint);
    if (endpoint == null || endpoint.isEmpty || size < 64) return null;
    final url = '$endpoint/assets/$id/original';
    final abort = Completer<void>();
    // OHOS streams this response instead of buffering it if a proxy ignores Range.
    final request = http.AbortableRequest('GET', Uri.parse(url), abortTrigger: abort.future)
      ..headers.addAll(ApiService.getAuthenticatedRequestHeaders(url))
      ..headers['Accept'] = 'application/jsonlines+json, */*'
      ..headers['Range'] = 'bytes=${size - 64}-${size - 1}';
    try {
      final response = await NetworkRepository.client.send(request).timeout(const Duration(seconds: 8));
      final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(response.headers['content-range'] ?? '');
      if (response.statusCode != 206 ||
          range == null ||
          int.tryParse(range[1]!) != size - 64 ||
          int.tryParse(range[2]!) != size - 1 ||
          int.tryParse(range[3]!) != size) {
        final subscription = response.stream.listen((_) {}, onError: (Object _) {});
        abort.complete();
        await subscription.cancel();
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response.stream.timeout(const Duration(seconds: 8))) {
        bytes.addAll(chunk);
        if (bytes.length > 64) return null;
      }
      return bytes.length == 64 ? bytes : null;
    } finally {
      if (!abort.isCompleted) abort.complete();
    }
  }

  Future<int?> _loadStillSize(String id, int size) async {
    final tail = await _loadRemoteTail(id, size);
    if (tail == null || tail.length < 20) return null;
    final tag = latin1.decode(tail.sublist(tail.length - 20));
    if (!tag.startsWith('LIVE_')) return size;
    final liveSize = int.tryParse(tag.substring(5).trim());
    return liveSize != null && liveSize > 20 && liveSize < size - 40 ? size - liveSize - 40 : null;
  }

  Future<int?> _loadRemoteSize(String id) async {
    if (getRemoteSize != null) return getRemoteSize!(id);
    final endpoint = Store.tryGet(StoreKey.serverEndpoint);
    if (endpoint == null || endpoint.isEmpty) return null;
    final api = ApiService()..setEndpoint(endpoint);
    final asset = await api.assetsApi.getAssetInfo(id).timeout(const Duration(seconds: 8));
    return asset?.exifInfo.orElse(null)?.fileSizeInByte.orElse(null);
  }

  Future<({List<QueryRow> matches, List<QueryRow> pending, bool more})> filter(
    List<QueryRow> rows, {
    bool refreshLocal = false,
    bool limitLocal = false,
  }) async {
    final duplicates = groupBy(
      rows.where((row) => (row.data['detail_group_size'] as int? ?? 1) > 1),
      (row) => row.read<String>('local_id'),
    );
    // A visibility, checksum or metadata filter may have removed part of a same-name group.
    final candidates = duplicates.isEmpty
        ? rows
        : rows.where((row) {
            final group = duplicates[row.read<String>('local_id')];
            return group == null || group.length == row.read<int>('detail_group_size');
          }).toList();
    final sized = candidates.where((row) => row.read<int>('compare_size') == 1).toList();
    final cloudRows = duplicates.isEmpty
        ? sized
        : candidates.where((row) => row.read<int>('compare_size') == 1 || row.read<int>('detail_group_size') > 1);
    if (sized.isEmpty && duplicates.isEmpty) return (matches: rows, pending: <QueryRow>[], more: false);

    var more = false;
    await _mutex.run(() async {
      final remoteIds = <String, String>{};
      for (final row in cloudRows) {
        if ((row.readNullable<int>('remote_size') ?? 0) <= 0) {
          remoteIds[row.read<String>('remote_id')] = _version(row);
        }
      }
      remoteIds.removeWhere((id, version) {
        final cached = _remote[id];
        return _valid(cached, version);
      });
      final ids = remoteIds.keys.toList()
        ..sort((a, b) {
          final aTime = _remote[a]?.checked;
          final bTime = _remote[b]?.checked;
          if (aTime == null) return bTime == null ? 0 : -1;
          if (bTime == null) return 1;
          return aTime.compareTo(bTime);
        });
      final started = DateTime.now();
      for (var offset = 0; offset < ids.length; offset += 4) {
        if (DateTime.now().difference(started) > batchBudget) {
          more = true;
          break;
        }
        await Future.wait(
          ids.skip(offset).take(4).map((id) async {
            try {
              final size = await _loadRemoteSize(id);
              _remote[id] = (version: remoteIds[id]!, bytes: size ?? 0, checked: DateTime.now());
            } catch (error, stack) {
              _remote[id] = (version: remoteIds[id]!, bytes: 0, checked: DateTime.now());
              Logger('ExternalMediaSizeMatcher').fine('Could not read remote asset size', error, stack);
            }
          }),
        );
      }

      final missing = <String, int>{};
      for (final row in sized) {
        final id = row.read<String>('local_id');
        final modified = row.readNullable<int>('local_modified');
        final remote = _remoteSize(row);
        if (modified == null || remote == null || remote <= 0) continue;
        final cached = _local[id];
        final needsStill = row.data['local_live'] == 1 && row.readNullable<String>('video_id') == null;
        if (refreshLocal ||
            cached == null ||
            cached.modified != modified ||
            (needsStill && cached.stillBytes < 0) ||
            ((cached.bytes <= 0 || (needsStill && cached.stillBytes == 0)) &&
                DateTime.now().difference(cached.checked) > retryDelay)) {
          missing[id] = modified;
        }
      }
      if (missing.isNotEmpty) {
        final requested = limitLocal ? Map<String, int>.fromEntries(missing.entries.take(128)) : missing;
        if (requested.length < missing.length) more = true;
        final stillIds = sized
            .where(
              (row) =>
                  row.data['local_live'] == 1 &&
                  row.readNullable<String>('video_id') == null &&
                  requested.containsKey(row.read<String>('local_id')),
            )
            .map((row) => row.read<String>('local_id'))
            .toSet();
        for (final entry in requested.entries) {
          _local[entry.key] = (
            modified: entry.value,
            bytes: 0,
            stillBytes: stillIds.contains(entry.key) ? 0 : -1,
            checked: DateTime.now(),
          );
        }
        try {
          final ids = requested.keys.toList();
          final sizes = getLocalSizes != null
              ? await getLocalSizes!(ids)
              : await NativeSyncApiOhos().getPhotoSizes(ids, stillIds.toList());
          final now = DateTime.now();
          for (final entry in requested.entries) {
            final values = sizes[entry.key];
            final valid = values != null && values.length >= 2 && values[1] == entry.value;
            final bytes = valid ? values[0] : 0;
            final stillBytes = valid && values.length >= 3 ? values[2] : (stillIds.contains(entry.key) ? 0 : -1);
            _local[entry.key] = (modified: entry.value, bytes: bytes, stillBytes: stillBytes, checked: now);
          }
        } catch (error, stack) {
          Logger('ExternalMediaSizeMatcher').warning('Could not read local asset sizes', error, stack);
        }
      }

      final videos = <String, String>{};
      for (final row in cloudRows) {
        final duplicate = duplicates.containsKey(row.read<String>('local_id'));
        if ((!duplicate && row.data['local_live'] != 1) || row.readNullable<String>('video_id') == null) continue;
        final photo = _remoteSize(row);
        final local = _local[row.read<String>('local_id')];
        if (!duplicate && (photo == null || photo <= 0 || local == null || local.bytes <= 0 || local.bytes == photo)) {
          continue;
        }
        final videoId = row.read<String>('video_id');
        if ((row.readNullable<int>('video_size') ?? 0) <= 0 && !_valid(_remote[videoId], _videoVersion(row))) {
          videos[videoId] = _videoVersion(row);
        }
      }
      final videoStarted = DateTime.now();
      final videoIds = videos.keys.toList();
      for (var offset = 0; offset < videoIds.length; offset += 4) {
        if (DateTime.now().difference(videoStarted) > batchBudget) {
          more = true;
          break;
        }
        await Future.wait(
          videoIds.skip(offset).take(4).map((id) async {
            try {
              final size = await _loadRemoteSize(id);
              _remote[id] = (version: videos[id]!, bytes: size ?? 0, checked: DateTime.now());
            } catch (error, stack) {
              _remote[id] = (version: videos[id]!, bytes: 0, checked: DateTime.now());
              Logger('ExternalMediaSizeMatcher').fine('Could not read remote video size', error, stack);
            }
          }),
        );
      }

      final stills = <String, (String, int)>{};
      for (final row in sized) {
        if (row.data['local_live'] != 1) continue;
        final id = row.read<String>('remote_id');
        final size = _remoteSize(row);
        final local = _local[row.read<String>('local_id')];
        final modified = row.readNullable<int>('local_modified');
        final videoId = row.readNullable<String>('video_id');
        final needsStill = videoId == null ? local?.stillBytes != size : local?.bytes == size;
        if (size == null ||
            size <= 0 ||
            local == null ||
            local.modified != modified ||
            local.bytes <= 0 ||
            !needsStill ||
            _valid(_still[id], _version(row)))
          continue;
        stills[id] = (_version(row), size);
      }
      final stillStarted = DateTime.now();
      final stillIds = stills.keys.toList();
      for (var offset = 0; offset < stillIds.length; offset += 4) {
        if (DateTime.now().difference(stillStarted) > batchBudget) {
          more = true;
          break;
        }
        await Future.wait(
          stillIds.skip(offset).take(4).map((id) async {
            final (version, size) = stills[id]!;
            try {
              final still = await _loadStillSize(id, size);
              _still[id] = (version: version, bytes: still ?? 0, checked: DateTime.now());
            } catch (error, stack) {
              _still[id] = (version: version, bytes: 0, checked: DateTime.now());
              Logger('ExternalMediaSizeMatcher').fine('Could not read remote photo size', error, stack);
            }
          }),
        );
      }
    });

    final matches = <QueryRow>[];
    final pending = <QueryRow>[];
    for (final row in candidates) {
      if (row.read<int>('compare_size') == 0) {
        matches.add(row);
        continue;
      }
      final modified = row.readNullable<int>('local_modified');
      final cached = _local[row.read<String>('local_id')];
      final photo = _remoteSize(row);
      if (modified == null || photo == null || photo <= 0 || cached?.modified != modified || cached!.bytes <= 0) {
        pending.add(row);
      } else if (row.data['local_live'] != 1) {
        if (cached.bytes == photo) matches.add(row);
      } else if (row.readNullable<String>('video_id') == null) {
        final still = _effectiveRemoteSize(row, cached.stillBytes);
        if (cached.stillBytes <= 0 || still == null || still <= 0) {
          pending.add(row);
        } else if (cached.stillBytes == still) {
          matches.add(row);
        }
      } else if (cached.bytes == photo) {
        final still = _still[row.read<String>('remote_id')];
        if (!_valid(still, _version(row)) || still!.bytes <= 0) {
          pending.add(row);
        } else if (still.bytes < photo) {
          matches.add(row);
        }
      } else {
        final video = _videoSize(row);
        if (video == null || video <= 0) {
          pending.add(row);
        } else if (cached.bytes == photo + video || cached.bytes == photo + video + 60) {
          matches.add(row);
        }
      }
    }
    if (duplicates.isEmpty) {
      return (matches: matches, pending: pending, more: more);
    }
    final matched = matches.toSet();
    final waiting = pending.toSet();
    for (final group in duplicates.values) {
      if (group.length != group.first.read<int>('detail_group_size')) {
        continue;
      }
      final photoSizes = group.map(_remoteSize).toSet();
      final videoSizes = group.where((row) => row.readNullable<String>('video_id') != null).map(_videoSize).toSet();
      final missing = [...photoSizes, ...videoSizes].any((size) => size == null || size <= 0);
      if (missing || photoSizes.length != 1 || videoSizes.length > 1 || !group.every(matched.contains)) {
        matched.removeAll(group);
        if (missing) {
          waiting.addAll(group);
        }
      }
    }
    return (matches: matched.toList(), pending: waiting.toList(), more: more);
  }

  Future<({List<QueryRow> matches, List<QueryRow> pending})> getMatches(
    Selectable<QueryRow> query, {
    bool refreshLocal = false,
  }) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final rows = await query.get();
      final filtered = await filter(rows, refreshLocal: refreshLocal);
      final current = rows.isEmpty ? rows : await query.get();
      if (const DeepCollectionEquality().equals(
        rows.map((row) => row.data).toList(),
        current.map((row) => row.data).toList(),
      )) {
        return (matches: filtered.matches, pending: filtered.pending);
      }
    }
    return (matches: <QueryRow>[], pending: await query.get());
  }

  Stream<List<QueryRow>> watchMatches(Selectable<QueryRow> query, {bool includePending = false}) =>
      query.watch().switchMap((rows) async* {
        while (true) {
          final result = await filter(rows, limitLocal: true);
          yield includePending ? [...result.matches, ...result.pending] : result.matches;
          if (result.pending.isEmpty) break;
          await Future<void>.delayed(result.more ? const Duration(milliseconds: 100) : retryDelay);
        }
      });
}
