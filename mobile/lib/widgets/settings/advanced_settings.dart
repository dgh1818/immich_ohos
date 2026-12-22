import 'dart:async';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart' hide Store;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/log.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/providers/infrastructure/platform.provider.dart';
import 'package:immich_mobile/providers/infrastructure/readonly_mode.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/repositories/permission.repository.dart';
import 'package:immich_mobile/services/app_settings.service.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/utils/async_mutex.dart';
import 'package:immich_mobile/utils/bytes_units.dart';
import 'package:immich_mobile/utils/hooks/app_settings_update_hook.dart';
import 'package:immich_mobile/widgets/settings/custom_proxy_headers_settings/custom_proxy_headers_settings.dart';
import 'package:immich_mobile/widgets/settings/ssl_client_cert_settings.dart';
import 'package:immich_ui/immich_ui.dart';
import 'package:logging/logging.dart';

final _externalMatchWrites = AsyncMutex();
final _externalMatchRefreshes = AsyncMutex();
int _externalVideoMatchRevision = 0;
int _externalPhotoMatchRevision = 0;

class AdvancedSettings extends HookConsumerWidget {
  const AdvancedSettings({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final advancedTroubleshooting = useAppSettingsState(AppSettingsEnum.advancedTroubleshooting);
    final externalVideoTimelineMatch = useState(Store.get(StoreKey.externalVideoTimelineMatch, false));
    final externalPhotoTimelineMatch = useState(Store.get(StoreKey.externalPhotoTimelineMatch, false));
    final externalPhotoMatchModified = useState(Store.get(StoreKey.externalPhotoMatchModified, true));
    final externalPhotoMatchTaken = useState(Store.get(StoreKey.externalPhotoMatchTaken, false));
    final externalPhotoMatchSize = useState(Store.get(StoreKey.externalPhotoMatchSize, true));
    final externalPhotoMatchExcludeLivePhoto = useState(Store.get(StoreKey.externalPhotoMatchExcludeLivePhoto, false));
    final manageLocalMediaAndroid = useAppSettingsState(AppSettingsEnum.manageLocalMediaAndroid);
    final isManageMediaSupported = useState(false);
    final manageMediaAndroidPermission = useState(false);
    final levelId = useState<int>(ref.watch(appConfigProvider).logLevel.index);
    final preferRemote = useState(ref.watch(appConfigProvider).image.preferRemote);
    useValueChanged(
      preferRemote.value,
      (_, _) => unawaited(ref.read(settingsProvider).write(.imagePreferRemote, preferRemote.value)),
    );
    final readonlyModeEnabled = useAppSettingsState(AppSettingsEnum.readonlyModeEnabled);

    final logLevel = Level.LEVELS[levelId.value].name;

    useValueChanged(
      levelId.value,
      (_, _) => unawaited(LogService.I.setLogLevel(Level.LEVELS[levelId.value].toLogLevel())),
    );

    Future<bool> checkAndroidVersion() async {
      if (Platform.isAndroid) {
        final DeviceInfoPlugin deviceInfo = DeviceInfoPlugin();
        final AndroidDeviceInfo androidInfo = await deviceInfo.androidInfo;
        final int sdkVersion = androidInfo.version.sdkInt;
        return sdkVersion >= 31;
      }
      return false;
    }

    useEffect(() {
      unawaited(() async {
        isManageMediaSupported.value = await checkAndroidVersion();
        if (isManageMediaSupported.value && context.mounted) {
          manageMediaAndroidPermission.value = await ref.read(permissionRepositoryProvider).hasManageMediaPermission();
        }
      }());
      return null;
    }, []);

    Future<void> updateExternalMatch(
      bool value, {
      required bool photo,
      StoreKey<bool>? option,
      ValueNotifier<bool>? optionState,
      bool defaultValue = false,
    }) async {
      final revision = photo ? ++_externalPhotoMatchRevision : ++_externalVideoMatchRevision;
      final key = option ?? (photo ? StoreKey.externalPhotoTimelineMatch : StoreKey.externalVideoTimelineMatch);
      final state = optionState ?? (photo ? externalPhotoTimelineMatch : externalVideoTimelineMatch);
      final backup = ref.read(backupProvider.notifier);
      final user = ref.read(currentUserProvider);
      final settings = ref.read(settingsProvider);
      final backgroundUpload = ref.read(backgroundUploadServiceProvider);
      final backgroundSync = ref.read(backgroundSyncProvider);
      try {
        await _externalMatchWrites.run(() => Store.put(key, value));
        await _externalMatchRefreshes.run(() async {
          bool isCurrent() =>
              revision == (photo ? _externalPhotoMatchRevision : _externalVideoMatchRevision) &&
              backup.mounted &&
              Store.get(key, defaultValue) == value &&
              Store.tryGet(StoreKey.currentUser)?.id == user?.id;
          if (user == null || !isCurrent()) {
            return;
          }
          var rescansSuspended = false;
          try {
            if (settings.appConfig.backup.enabled) {
              backup.suspendRescansForSettingsChange();
              rescansSuspended = true;
              await backup.stopForegroundBackup(reason: 'external media matching changed');
              if ((option == null ? value : Store.get(StoreKey.externalPhotoTimelineMatch, false)) && isCurrent()) {
                if (photo) {
                  await backgroundUpload.cancelQueuedPhotoTasks();
                } else {
                  await backgroundUpload.cancelQueuedVideoTasks();
                }
              }
              await backup.waitForForegroundBackupToStop();
            }
            if (!isCurrent()) {
              return;
            }
            await backup.getBackupStatus(user.id);
            if (!isCurrent() || !settings.appConfig.backup.enabled) {
              return;
            }
            final synced = await backgroundSync.syncRemote();
            if (!synced || !isCurrent() || !settings.appConfig.backup.enabled) {
              return;
            }
            backup.resumeRescansAfterSettingsChange();
            rescansSuspended = false;
            await backup.getBackupStatus(user.id);
            if (isCurrent()) {
              await backup.requestRescanAfterSync(user.id);
            }
          } finally {
            if (rescansSuspended && backup.mounted) {
              backup.resumeRescansAfterSettingsChange();
            }
          }
        });
      } catch (error, stack) {
        Logger('AdvancedSettings').warning('Could not update external media matching', error, stack);
        if (context.mounted && revision == (photo ? _externalPhotoMatchRevision : _externalVideoMatchRevision)) {
          state.value = Store.get(key, defaultValue);
          context.scaffoldMessenger.showSnackBar(SnackBar(content: Text(context.t.error_title)));
        }
      }
    }

    final advancedSettings = [
      SettingsSwitchListTile(
        enabled: true,
        valueNotifier: advancedTroubleshooting,
        title: context.t.advanced_settings_troubleshooting_title,
        subtitle: context.t.advanced_settings_troubleshooting_subtitle,
      ),
      SettingsSwitchListTile(
        valueNotifier: externalVideoTimelineMatch,
        title: context.t.advanced_settings_external_video_match_title,
        subtitle: context.t.advanced_settings_external_video_match_subtitle,
        onChanged: (value) => updateExternalMatch(value, photo: false),
      ),
      SettingsSwitchListTile(
        valueNotifier: externalPhotoTimelineMatch,
        title: context.t.advanced_settings_external_photo_match_title,
        subtitle: context.t.advanced_settings_external_photo_match_subtitle,
        onChanged: (value) => updateExternalMatch(value, photo: true),
      ),
      if (externalPhotoTimelineMatch.value) ...[
        CheckboxListTile(
          value: true,
          onChanged: null,
          title: Text(context.t.advanced_settings_external_photo_match_name),
        ),
        CheckboxListTile(
          value: externalPhotoMatchModified.value,
          title: Text(context.t.advanced_settings_external_photo_match_modified),
          onChanged: (value) {
            externalPhotoMatchModified.value = value!;
            unawaited(
              updateExternalMatch(
                value,
                photo: true,
                option: StoreKey.externalPhotoMatchModified,
                optionState: externalPhotoMatchModified,
                defaultValue: true,
              ),
            );
          },
        ),
        CheckboxListTile(
          value: externalPhotoMatchTaken.value,
          title: Text(context.t.advanced_settings_external_photo_match_taken),
          subtitle: Text(context.t.advanced_settings_external_photo_match_taken_subtitle),
          onChanged: (value) {
            externalPhotoMatchTaken.value = value!;
            unawaited(
              updateExternalMatch(
                value,
                photo: true,
                option: StoreKey.externalPhotoMatchTaken,
                optionState: externalPhotoMatchTaken,
              ),
            );
          },
        ),
        if (CurrentPlatform.isOhos)
          CheckboxListTile(
            value: externalPhotoMatchSize.value,
            title: Text(context.t.advanced_settings_external_photo_match_size),
            subtitle: Text(context.t.advanced_settings_external_photo_match_size_subtitle),
            onChanged: (value) {
              externalPhotoMatchSize.value = value!;
              unawaited(
                updateExternalMatch(
                  value,
                  photo: true,
                  option: StoreKey.externalPhotoMatchSize,
                  optionState: externalPhotoMatchSize,
                  defaultValue: true,
                ),
              );
            },
          ),
        if (CurrentPlatform.isOhos)
          CheckboxListTile(
            value: externalPhotoMatchExcludeLivePhoto.value,
            title: Text(context.t.advanced_settings_external_photo_match_exclude_live),
            onChanged: (value) {
              externalPhotoMatchExcludeLivePhoto.value = value!;
              unawaited(
                updateExternalMatch(
                  value,
                  photo: true,
                  option: StoreKey.externalPhotoMatchExcludeLivePhoto,
                  optionState: externalPhotoMatchExcludeLivePhoto,
                ),
              );
            },
          ),
      ],
      if (isManageMediaSupported.value)
        Column(
          children: [
            SettingsSwitchListTile(
              enabled: true,
              valueNotifier: manageLocalMediaAndroid,
              title: context.t.advanced_settings_sync_remote_deletions_title,
              subtitle: context.t.advanced_settings_sync_remote_deletions_subtitle,
              onChanged: (value) async {
                if (value) {
                  final result = await ref.read(permissionRepositoryProvider).requestManageMediaPermission();
                  manageLocalMediaAndroid.value = result;
                  manageMediaAndroidPermission.value = result;
                }
              },
            ),
            SettingsActionTile(
              title: context.t.manage_media_access_title,
              statusText: manageMediaAndroidPermission.value ? context.t.allowed : context.t.not_allowed,
              subtitle: context.t.manage_media_access_rationale,
              statusColor: manageLocalMediaAndroid.value && !manageMediaAndroidPermission.value
                  ? const Color.fromARGB(255, 243, 188, 106)
                  : null,
              onActionTap: () async {
                final result = await ref.read(permissionRepositoryProvider).manageMediaPermission();
                manageMediaAndroidPermission.value = result;
              },
            ),
          ],
        ),
      SettingsSliderListTile(
        text: context.t.advanced_settings_log_level_title(level: logLevel),
        valueNotifier: levelId,
        maxValue: 8,
        minValue: 1,
        noDivisons: 7,
        label: logLevel,
      ),
      SettingsSwitchListTile(
        valueNotifier: preferRemote,
        title: context.t.advanced_settings_prefer_remote_title,
        subtitle: context.t.advanced_settings_prefer_remote_subtitle,
      ),
      const CustomProxyHeaderSettings(),
      const SslClientCertSettings(),
      SettingsSwitchListTile(
        valueNotifier: readonlyModeEnabled,
        title: context.t.advanced_settings_readonly_mode_title,
        subtitle: context.t.advanced_settings_readonly_mode_subtitle,
        onChanged: (value) {
          readonlyModeEnabled.value = value;
          ref.read(readonlyModeProvider.notifier).setReadonlyMode(value);
          context.scaffoldMessenger.showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 2),
              content: Text(
                value ? context.t.readonly_mode_enabled : context.t.readonly_mode_disabled,
                style: context.textTheme.bodyLarge?.copyWith(color: context.primaryColor),
              ),
            ),
          );
        },
      ),
      ListTile(
        title: Text(context.t.advanced_settings_clear_image_cache, style: const TextStyle(fontWeight: FontWeight.w500)),
        leading: const Icon(Icons.playlist_remove_rounded),
        onTap: () async {
          final int clearedBytes;
          try {
            clearedBytes = await remoteImageApi.clearCache();
          } catch (e) {
            if (!context.mounted) {
              return;
            }

            context.scaffoldMessenger.showSnackBar(
              SnackBar(
                duration: const Duration(seconds: 2),
                content: Text(
                  context.t.advanced_settings_clear_image_cache_error,
                  style: context.textTheme.bodyLarge?.copyWith(color: context.themeData.colorScheme.error),
                ),
              ),
            );
            return;
          }

          if (clearedBytes < 0 || !context.mounted) {
            return;
          }

          // iOS always returns a small non-zero value
          final clearedMB = clearedBytes < (256 * 1024) ? "0 MiB" : formatHumanReadableBytes(clearedBytes, 2);
          context.scaffoldMessenger.showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 2),
              content: Text(
                context.t.advanced_settings_clear_image_cache_success(size: clearedMB),
                style: context.textTheme.bodyLarge?.copyWith(color: context.primaryColor),
              ),
            ),
          );
        },
      ),
      const SizedBox(height: 60),
    ];

    return SettingsSubPageScaffold(settings: advancedSettings);
  }
}
