import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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

void main() {
  testWidgets('OHOS scrolling prioritizes painted thumbnails over six screens of pending prefetch', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    final started = <int>[];
    final images = List.generate(20, (i) => _Remote(i, started));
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
      images[2].result.complete(ImageInfo(image: image));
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
