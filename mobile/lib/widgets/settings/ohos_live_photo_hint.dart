import 'package:auto_route/auto_route.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/pages/common/settings.page.dart';
import 'package:immich_mobile/routing/router.dart';
import 'package:package_info_plus/package_info_plus.dart';

Future<void> showOhosLivePhotoHint(BuildContext context) async {
  if (defaultTargetPlatform != TargetPlatform.ohos || Store.tryGet(StoreKey.ohosLivePhotoHintDisabled) == true) {
    return;
  }
  final info = await PackageInfo.fromPlatform();
  final version = '${info.version}+${info.buildNumber}';
  if (Store.tryGet(StoreKey.ohosLivePhotoHintSeenBuild) == version || !context.mounted) {
    return;
  }
  final t = context.t;
  final disable = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      icon: Icon(Icons.motion_photos_on_outlined, color: Theme.of(dialogContext).colorScheme.primary, size: 40),
      title: Text(t.ohos_pair_title),
      content: Text('${t.ohos_pair_description}\n\n${t.settings} → ${t.ohos_pair_title}\n\n${t.ohos_pair_legacy_hint}'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(t.do_not_show_again)),
        TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: Text(t.close)),
        FilledButton(
          onPressed: () async {
            Navigator.pop(dialogContext, false);
            await context.router.root.push(SettingsSubRoute(section: SettingSection.ohosLivePhoto));
          },
          child: Text(t.ohos_pair_go),
        ),
      ],
    ),
  );
  await Store.put(StoreKey.ohosLivePhotoHintSeenBuild, version);
  if (disable == true) {
    await Store.put(StoreKey.ohosLivePhotoHintDisabled, true);
  }
}
