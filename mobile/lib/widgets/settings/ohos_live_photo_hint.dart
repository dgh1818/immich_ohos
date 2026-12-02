import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/generated/translations.g.dart';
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
    builder: (context) => AlertDialog(
      icon: Icon(Icons.motion_photos_on_outlined, color: Theme.of(context).colorScheme.primary, size: 40),
      title: Text(t.ohos_pair_title),
      content: Text('${t.ohos_pair_description}\n\n${t.ohos_pair_subtitle}：${t.settings}'),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, true), child: Text(t.do_not_show_again)),
        FilledButton(onPressed: () => Navigator.pop(context, false), child: Text(t.close)),
      ],
    ),
  );
  await Store.put(StoreKey.ohosLivePhotoHintSeenBuild, version);
  if (disable == true) {
    await Store.put(StoreKey.ohosLivePhotoHintDisabled, true);
  }
}
