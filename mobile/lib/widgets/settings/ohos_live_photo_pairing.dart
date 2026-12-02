import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/constants.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/platform/background_worker_lock_api.g.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';
import 'package:immich_mobile/presentation/widgets/images/thumbnail.widget.dart';
import 'package:immich_mobile/providers/api.provider.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/providers/sync_status.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/ohos_live_photo_pairing.service.dart';

class OhosLivePhotoPairingSettings extends ConsumerStatefulWidget {
  const OhosLivePhotoPairingSettings({super.key});

  @override
  ConsumerState<OhosLivePhotoPairingSettings> createState() => _OhosLivePhotoPairingSettingsState();
}

class _OhosLivePhotoPairingSettingsState extends ConsumerState<OhosLivePhotoPairingSettings> {
  OhosLivePhotoScan? _scan;
  final _selected = <String>{};
  final _completed = <String>{};
  final _logs = <String>[];
  bool _busy = false;
  bool _cancelRequested = false;
  double? _progress;
  String _status = '';

  OhosLivePhotoPairingService get _service =>
      OhosLivePhotoPairingService(ref.read(driftProvider), ref.read(apiServiceProvider), ref.read(authUserProvider).id);

  @override
  void dispose() {
    _cancelRequested = true;
    super.dispose();
  }

  Future<void> _withBackgroundTransfer(Future<void> Function(NativeSyncApiOhos api) action) async {
    final api = ref.read(nativeSyncApiProvider);
    final upload = ref.read(backgroundUploadServiceProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    final lock = BackgroundWorkerLockApi(messageChannelSuffix: 'livePhotoPairing');
    var locked = false;
    var started = false;
    try {
      await lock.lock();
      locked = true;
      started = (await api.startBackgroundTransfer()) >= 0;
      if (!started) {
        throw StateError('Unable to start background task');
      }
      if (_cancelRequested) {
        return;
      }
      await action(api);
    } finally {
      if (locked) {
        await lock.unlock();
      }
      if (started &&
          !container.read(syncStatusProvider).isHashing &&
          !upload.hasPendingLivePhotos &&
          (await upload.getActiveTasks(kBackupGroup)).isEmpty &&
          (await upload.getActiveTasks(kBackupLivePhotoGroup)).isEmpty) {
        await api.stopBackgroundTransfer();
      }
    }
  }

  Future<void> _scanAssets() async {
    final t = context.t;
    setState(() {
      _busy = true;
      _cancelRequested = false;
      _progress = null;
      _status = t.ohos_pair_syncing;
      _scan = null;
      _selected.clear();
      _completed.clear();
      _logs.clear();
    });
    final sync = ref.read(backgroundSyncProvider);
    final service = _service;
    try {
      await _withBackgroundTransfer((api) async {
        await api.updateBackgroundTransferProgress(0, t.ohos_pair_title, t.ohos_pair_syncing);
        if (!await sync.syncRemote()) {
          throw StateError(t.ohos_pair_sync_failed);
        }
        if (_cancelRequested) {
          return;
        }
        if (mounted) {
          setState(() => _status = t.ohos_pair_scanning);
        }
        final result = await service.scan(
          onPaths: (done, total) async {
            if (_cancelRequested) {
              throw StateError(t.ohos_pair_cancelled);
            }
            if (mounted) {
              setState(() {
                _status = t.ohos_pair_checking_paths;
                _progress = done / total;
              });
            }
            await api.updateBackgroundTransferProgress(
              done * 100 / total,
              t.ohos_pair_title,
              t.ohos_pair_checking_paths,
            );
          },
        );
        if (_cancelRequested) {
          return;
        }
        if (mounted) {
          setState(() {
            _scan = result;
            _selected.addAll(result.pairs.map((pair) => pair.photo.id));
            _logs.add('${t.ohos_pair_candidates}: ${result.pairs.length}');
            if (result.unknownDuration > 0) {
              _logs.add('${t.ohos_pair_unknown_duration}: ${result.unknownDuration}');
            }
            if (result.missingPaths > 0) {
              _logs.add('${t.ohos_pair_missing_paths}: ${result.missingPaths}');
            }
          });
        }
        await api.updateBackgroundTransferProgress(100, t.ohos_pair_title, t.ohos_pair_scanning);
      });
    } catch (error) {
      if (mounted && !_cancelRequested) {
        setState(() => _logs.add('${t.error}: $error'));
      }
    } finally {
      if (mounted) {
        setState(() {
          if (_cancelRequested) {
            _logs.add(t.ohos_pair_cancelled);
          }
          _busy = false;
          _progress = null;
        });
      }
    }
  }

  Future<void> _link() async {
    final t = context.t;
    final pairs = _scan!.pairs.where((pair) => _selected.contains(pair.photo.id)).toList();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t.ohos_pair_confirm_title),
        content: Text('${t.ohos_pair_confirm_body}\n\n${t.ohos_pair_selected}: ${pairs.length}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(t.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(t.confirm)),
        ],
      ),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    setState(() {
      _busy = true;
      _cancelRequested = false;
      _status = t.ohos_pair_linking;
      _progress = 0;
    });
    final service = _service;
    final sync = ref.read(backgroundSyncProvider);
    try {
      await _withBackgroundTransfer((api) async {
        var success = 0;
        await api.updateBackgroundTransferProgress(0, t.ohos_pair_title, t.ohos_pair_linking);
        for (var i = 0; i < pairs.length && !_cancelRequested; i++) {
          final pair = pairs[i];
          try {
            await service.link(pair);
            success++;
            if (mounted) {
              setState(() {
                _selected.remove(pair.photo.id);
                _completed.add(pair.photo.id);
                _logs.add('${t.ohos_pair_success}: ${pair.photo.name}');
              });
            }
          } catch (error) {
            if (mounted) {
              setState(() => _logs.add('${t.ohos_pair_failed}: ${pair.photo.name} — $error'));
            }
          }
          if (mounted) {
            setState(() => _progress = (i + 1) / pairs.length);
          }
          await api.updateBackgroundTransferProgress((i + 1) * 100 / pairs.length, t.ohos_pair_title, pair.photo.name);
        }
        await sync.syncRemote();
        if (mounted) {
          setState(() => _logs.add('${t.ohos_pair_completed}: $success / ${pairs.length}'));
        }
      });
    } catch (error) {
      if (mounted && !_cancelRequested) {
        setState(() => _logs.add('${t.error}: $error'));
      }
    } finally {
      if (mounted) {
        setState(() {
          if (_cancelRequested) {
            _logs.add(t.ohos_pair_cancelled);
          }
          _busy = false;
          _progress = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.t;
    final scheme = Theme.of(context).colorScheme;
    final scan = _scan;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 40),
      children: [
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(color: scheme.primaryContainer, borderRadius: BorderRadius.circular(20)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.motion_photos_on_outlined, size: 34, color: scheme.onPrimaryContainer),
              const SizedBox(height: 12),
              Text(
                t.ohos_pair_title,
                style: Theme.of(
                  context,
                ).textTheme.titleLarge?.copyWith(color: scheme.onPrimaryContainer, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              Text(t.ohos_pair_description, style: TextStyle(color: scheme.onPrimaryContainer)),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text(t.ohos_pair_rules, style: Theme.of(context).textTheme.bodyMedium),
        const SizedBox(height: 16),
        FilledButton.icon(
          onPressed: _busy ? null : _scanAssets,
          icon: const Icon(Icons.search),
          label: Text(t.ohos_pair_scan),
        ),
        if (_busy) ...[
          const SizedBox(height: 16),
          LinearProgressIndicator(value: _progress),
          const SizedBox(height: 8),
          Text(_status),
          TextButton(
            onPressed: _cancelRequested
                ? null
                : () => setState(() {
                    _cancelRequested = true;
                    _status = t.ohos_pair_stopping;
                  }),
            child: Text(t.cancel),
          ),
        ],
        if (scan != null) ...[
          const SizedBox(height: 24),
          Text(
            '${t.ohos_pair_candidates}: ${scan.pairs.length} · ${t.ohos_pair_selected}: ${_selected.length}',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (scan.pairs.isEmpty)
            Padding(padding: const EdgeInsets.symmetric(vertical: 16), child: Text(t.ohos_pair_empty)),
          if (scan.pairs.isNotEmpty) ...[
            const SizedBox(height: 8),
            SizedBox(
              height: 360,
              child: ListView.builder(
                itemCount: scan.pairs.length,
                itemBuilder: (context, index) {
                  final pair = scan.pairs[index];
                  return Card(
                    child: CheckboxListTile(
                      value: _selected.contains(pair.photo.id),
                      onChanged: _busy || _completed.contains(pair.photo.id)
                          ? null
                          : (value) => setState(() {
                              if (value == true) {
                                _selected.add(pair.photo.id);
                              } else {
                                _selected.remove(pair.photo.id);
                              }
                            }),
                      secondary: SizedBox(
                        width: 92,
                        child: Row(
                          children: [
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: SizedBox(
                                width: 42,
                                height: 48,
                                child: Thumbnail.remote(
                                  remoteId: pair.photo.id,
                                  thumbhash: pair.photo.thumbHash ?? '',
                                  decodeSize: const Size(84, 96),
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: SizedBox(
                                width: 42,
                                height: 48,
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    Thumbnail.remote(
                                      remoteId: pair.video.id,
                                      thumbhash: pair.video.thumbHash ?? '',
                                      decodeSize: const Size(84, 96),
                                    ),
                                    const Center(child: Icon(Icons.play_circle_fill, color: Colors.white, size: 20)),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      title: Text(pair.photo.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        '${pair.video.name}\n${pair.directory ?? t.ohos_pair_internal}${pair.ambiguous ? '\n${t.ohos_pair_ambiguous}' : ''}',
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy || _selected.isEmpty ? null : _link,
              icon: const Icon(Icons.link),
              label: Text(t.ohos_pair_action),
            ),
          ],
        ],
        if (_logs.isNotEmpty) ...[
          const SizedBox(height: 24),
          Text(t.logs, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: scheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(12)),
            child: SelectableText(_logs.join('\n'), style: Theme.of(context).textTheme.bodySmall),
          ),
        ],
      ],
    );
  }
}
