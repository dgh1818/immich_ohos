import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/services/background_upload.service.dart';
import 'package:immich_mobile/services/foreground_upload.service.dart';
import 'package:immich_mobile/utils/upload_speed_calculator.dart';
import 'package:immich_mobile/widgets/settings/advanced_settings.dart';
import 'package:mocktail/mocktail.dart';

import '../../../unit/presentation/presentation_context.dart';

class _ForegroundUpload extends Mock implements ForegroundUploadService {}

class _BackgroundUpload extends Mock implements BackgroundUploadService {}

class _SlowBackupNotifier extends BackupNotifier {
  _SlowBackupNotifier(super.foreground, super.background, super.speed);

  final pendingStatus = Completer<void>();
  int statusCalls = 0;

  @override
  Future<void> getBackupStatus(String userId) async {
    statusCalls++;
    await pendingStatus.future;
  }
}

void main() {
  testWidgets('the switch stays usable while the previous match refresh is still running', (tester) async {
    final context = await PresentationContext.create();
    addTearDown(context.dispose);
    await Store.put(StoreKey.currentUser, context.currentUser);
    await Store.put(StoreKey.externalVideoTimelineMatch, false);
    await Store.put(StoreKey.externalPhotoTimelineMatch, false);
    final foreground = _ForegroundUpload();
    final background = _BackgroundUpload();
    when(() => background.taskStatusStream).thenAnswer((_) => const Stream.empty());
    when(() => background.taskProgressStream).thenAnswer((_) => const Stream.empty());
    final backup = _SlowBackupNotifier(foreground, background, UploadSpeedManager());

    await tester.pumpTestWidget(
      context,
      const AdvancedSettings(),
      overrides: [
        backupProvider.overrideWith((_) => backup),
        backgroundUploadServiceProvider.overrideWithValue(background),
      ],
      expectSettle: false,
    );
    final tile = find.widgetWithText(SwitchListTile, 'Match external videos and skip upload');
    final photoTile = find.widgetWithText(SwitchListTile, 'Match external photos and skip upload');
    expect(tile, findsOneWidget);
    expect(photoTile, findsOneWidget);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      for (var i = 0; i < 50 && backup.statusCalls == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump();
    expect(backup.statusCalls, 1);
    expect(tester.widget<SwitchListTile>(tile).onChanged, isNotNull);
    expect(tester.widget<SwitchListTile>(tile).value, isTrue);

    await tester.ensureVisible(photoTile);
    await tester.tap(photoTile);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      for (var i = 0; i < 50 && !Store.get(StoreKey.externalPhotoTimelineMatch, false); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(Store.get(StoreKey.externalPhotoTimelineMatch, false), isTrue);

    await tester.scrollUntilVisible(tile, -300, scrollable: find.byType(Scrollable).first);
    await tester.tap(tile);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      for (var i = 0; i < 50 && Store.get(StoreKey.externalVideoTimelineMatch, true); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(tester.widget<SwitchListTile>(tile).value, isFalse);
    expect(Store.get(StoreKey.externalVideoTimelineMatch, true), isFalse);
    expect(Store.get(StoreKey.externalPhotoTimelineMatch, false), isTrue);

    backup.pendingStatus.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
