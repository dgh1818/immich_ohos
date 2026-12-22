import 'package:drift/drift.dart' hide isNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/table/remote/asset.drift.dart';
import 'package:immich_mobile/data/db/main/table/remote/exif.drift.dart';
import 'package:immich_mobile/infrastructure/repositories/external_video_pairing.repository.dart';

import '../repository_context.dart';

void main() {
  test('a standalone video requires matching filename, duration and size', () async {
    final ctx = MediumRepositoryContext();
    addTearDown(ctx.dispose);
    final user = (await ctx.newUser()).id;
    final modified = DateTime.utc(2026, 10, 1);
    const name = 'VID_20261001_120000.mp4';
    await ctx.newLocalAsset(id: 'phone', name: name, type: .video, durationMs: 10000, updatedAt: modified);
    await ctx.newRemoteAsset(id: 'server', ownerId: user, type: .video, durationMs: 11000);
    await (ctx.db.update(ctx.db.remoteAssetEntity)..where((a) => a.id.equals('server'))).write(
      const RemoteAssetEntityCompanion(name: Value(name), libraryId: Value('library')),
    );
    await ctx.db
        .into(ctx.db.remoteExifEntity)
        .insert(RemoteExifEntityCompanion.insert(assetId: 'server', fileSize: const Value(1000)));
    var bytes = 1000;
    var unavailable = false;
    final pairing = ExternalVideoPairingRepository(
      ctx.db,
      forceSize: true,
      getLocalSizes: (_) async => unavailable
          ? {}
          : {
              'phone': [bytes, modified.millisecondsSinceEpoch ~/ 1000],
            },
    );
    expect((await pairing.getMatchesWithPending(user, refreshLocal: true)).matches, hasLength(1));
    bytes++;
    expect((await pairing.getMatchesWithPending(user, refreshLocal: true)).matches, isEmpty);
    unavailable = true;
    final unknown = await pairing.getMatchesWithPending(user, refreshLocal: true);
    expect(unknown.matches, isEmpty);
    expect(unknown.pending, hasLength(1));
  });
}
