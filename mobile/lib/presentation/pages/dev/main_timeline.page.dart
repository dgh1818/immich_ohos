import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/svg.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/presentation/widgets/feature_message/feature_message_dialog.widget.dart';
import 'package:immich_mobile/presentation/widgets/memory/memory_lane.widget.dart';
import 'package:immich_mobile/presentation/widgets/timeline/timeline.widget.dart';
import 'package:immich_mobile/providers/feature_message.provider.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/widgets/common/immich_sliver_app_bar.dart';
import 'package:immich_mobile/widgets/settings/ohos_live_photo_hint.dart';
import 'package:image_picker/image_picker.dart';

@RoutePage()
class MainTimelinePage extends ConsumerStatefulWidget {
  const MainTimelinePage({super.key});

  @override
  ConsumerState<MainTimelinePage> createState() => _MainTimelinePageState();
}

class _MainTimelinePageState extends ConsumerState<MainTimelinePage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) {
        return;
      }
      final service = ref.read(featureMessageServiceProvider);
      if (await service.shouldShow() && mounted) {
        await service.markSeen();
        if (!mounted) {
          return;
        }
        await showFeatureMessageDialog(context);
      }
      if (mounted) {
        await showOhosLivePhotoHint(context);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    const actionTop = 30.0;
    const actionButtonSize = 48.0;
    const uploadIconSize = 30.0;

    Future<void> pickUploadImage() async {
      final List<File> medias;
      if (Platform.operatingSystem == 'ohos') {
        try {
          final uris = await const MethodChannel(
            'immich/foregroundChannel',
          ).invokeListMethod<String>('pickUploadAssets');
          medias = (uris ?? const <String>[]).map(File.new).toList();
        } on PlatformException catch (error) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('选择照片失败: ${error.message}')));
          }
          return;
        }
      } else {
        medias = (await ImagePicker().pickMultipleMedia()).map((media) => File(media.path)).toList();
      }
      if (medias.isEmpty) {
        return;
      }

      final uploadService = ref.read(foregroundUploadServiceProvider);
      int successCount = 0;
      int errorCount = 0;

      await uploadService.uploadShareIntent(
        medias,
        onSuccess: (_, _) => successCount++,
        onError: (_, error) {
          errorCount++;
          debugPrint('上传失败: $error');
        },
      );

      if (!context.mounted) {
        return;
      }

      if (successCount > 0) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('✅$successCount 个照片/视频上传完成'), duration: const Duration(seconds: 2)));
      }

      if (errorCount > 0) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$errorCount 个照片/视频上传失败'), backgroundColor: Colors.redAccent));
      }
    }

    return Stack(
      children: [
        Positioned.fill(
          child: Timeline(
            appBar: defaultTargetPlatform == TargetPlatform.ohos
                ? const ImmichSliverAppBar(floating: true, pinned: false, snap: false, transparent: true)
                : const ImmichSliverAppBar(floating: true, pinned: false, snap: false),
            topSliverWidget: const SliverToBoxAdapter(child: MemoryLane()),
            showStorageIndicator: true,
          ),
        ),
        Positioned(
          top: actionTop,
          right: 110,
          child: SizedBox(
            width: actionButtonSize,
            height: actionButtonSize,
            child: InkWell(
              onTap: pickUploadImage,
              borderRadius: BorderRadius.circular(12),
              child: Center(child: SvgPicture.asset('assets/HMOS_arrowshape_up.svg', height: uploadIconSize)),
            ),
          ),
        ),
        const Positioned(top: actionTop, right: 20, child: ProfileIndicator()),
        const Positioned(top: actionTop, right: 70, child: BackupIndicator()),
        const Positioned(top: actionTop, left: 20, child: SyncStatusIndicator()),
      ],
    );
  }
}
