import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/presentation/widgets/images/local_image_provider.dart';
import 'package:immich_mobile/presentation/widgets/images/remote_image_provider.dart';
import 'package:immich_mobile/presentation/widgets/images/thumbnail.widget.dart';

class _Remote extends RemoteImageProvider {
  _Remote(this.index, this.started) : super(url: 'https://example.test/thumb/$index');

  final int index;
  final List<int> started;
  final result = Completer<ImageInfo>();

  @override
  ImageStreamCompleter loadImage(RemoteImageProvider key, ImageDecoderCallback decode) {
    started.add(index);
    return OneFrameImageStreamCompleter(result.future);
  }
}

class _Local extends LocalThumbProvider {
  _Local(this.index, this.started) : super(id: 'local-$index', assetType: AssetType.image);

  final int index;
  final List<int> started;
  final result = Completer<ImageInfo>();

  @override
  ImageStreamCompleter loadImage(LocalThumbProvider key, ImageDecoderCallback decode) {
    started.add(index);
    return OneFrameImageStreamCompleter(result.future);
  }
}

void main() {
  for (final local in [true, false]) {
    testWidgets('OHOS prioritizes visible thumbnails over six screens of prefetch (local=$local)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
      final started = <int>[];
      final remoteImages = List.generate(20, (i) => _Remote(i, started));
      final localImages = List.generate(20, (i) => _Local(i, started));
      final List<ImageProvider> images = local ? localImages : remoteImages;
      final controller = ScrollController();
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                height: 200,
                width: 100,
                child: ListView.builder(
                  controller: controller,
                  scrollCacheExtent: .pixels(1200),
                  itemExtent: 100,
                  itemCount: images.length,
                  itemBuilder: (context, index) => Thumbnail(imageProvider: images[index]),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(started, [0, 1]);
        await tester.pump(Duration.zero);
        expect(started, [0, 1, 2, 3, 4]);
        controller.jumpTo(1000);
        await tester.pump();
        expect(started, containsAll([10, 11]));
        expect(started, isNot(contains(9)));
        final image = (await tester.runAsync(() => createTestImage()))!;
        (local ? localImages[2].result : remoteImages[2].result).complete(ImageInfo(image: image));
        await tester.pump();
        expect(started, contains(5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        expect(started, isNot(contains(6)));
        expect(started.toSet().length, started.length);
      } finally {
        debugDefaultTargetPlatformOverride = null;
        controller.dispose();
        tester.binding.imageCache.clear();
      }
    });
  }
}
