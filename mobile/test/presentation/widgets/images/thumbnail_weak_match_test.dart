import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/presentation/widgets/images/thumbnail_tile.widget.dart';

import '../../../unit/presentation/presentation_context.dart';

void main() {
  testWidgets('weak matches use the checked cloud without creating a local association', (tester) async {
    final context = await PresentationContext.create();
    addTearDown(context.dispose);
    final asset = RemoteAsset(
      id: 'server',
      name: 'VID_20260928_091019.mp4',
      ownerId: 'user',
      checksum: 'server-checksum',
      type: AssetType.video,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      isEdited: false,
      isWeaklyMatched: true,
    );

    await tester.pumpTestWidget(
      context,
      SizedBox(width: 100, height: 100, child: ThumbnailTile(asset, heroOffset: 0, showStorageIndicator: true)),
      expectSettle: false,
    );
    expect(find.byIcon(Icons.cloud_done_outlined), findsOneWidget);
    expect(asset.localId, isNull);
    expect(asset.isRemoteOnly, isTrue);

    await tester.pumpTestWidget(
      context,
      SizedBox(
        width: 100,
        height: 100,
        child: ThumbnailTile(asset.copyWith(isWeaklyMatched: false), heroOffset: 0, showStorageIndicator: true),
      ),
      expectSettle: false,
    );
    expect(find.byIcon(Icons.cloud_outlined), findsOneWidget);
  });
}
