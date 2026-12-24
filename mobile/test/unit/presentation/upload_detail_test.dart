import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/pages/backup/upload_detail.page.dart';
import 'package:immich_mobile/providers/backup/backup.provider.dart';
import 'package:immich_mobile/providers/infrastructure/db.provider.dart';
import 'package:immich_mobile/utils/upload_speed_calculator.dart';
import 'package:mocktail/mocktail.dart';

import '../../fixtures/asset.stub.dart';
import '../../infrastructure/repository.mock.dart';
import '../../service.mocks.dart';
import 'presentation_context.dart';

class _RetryNotifier extends BackupNotifier {
  _RetryNotifier(MockBackgroundUploadService background)
    : super(MockForegroundUploadService(), background, UploadSpeedManager());

  final retries = <String>[];
  final done = Completer<void>();

  @override
  Future<void> retryOhosUpload(String taskId) {
    retries.add(taskId);
    return done.future;
  }
}

void main() {
  late PresentationContext context;
  setUp(() async => context = await PresentationContext.create());
  tearDown(() async => context.dispose());

  testWidgets('OHOS pending live photo can be retried without confirmation or duplicate taps', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.ohos;
    try {
      final background = MockBackgroundUploadService();
      when(() => background.taskStatusStream).thenAnswer((_) => const Stream.empty());
      when(() => background.taskProgressStream).thenAnswer((_) => const Stream.empty());
      final notifier = _RetryNotifier(background);
      final db = MockDrift();
      final repo = MockBackupRepository();
      when(() => db.backupRepository).thenReturn(repo);
      when(
        () => repo.getCandidates(context.currentUser.id, pendingMotion: true),
      ).thenAnswer((_) async => [LocalAssetStub.image1]);
      await tester.pumpTestWidget(
        context,
        const UploadDetailPage(),
        overrides: [backupProvider.overrideWith((ref) => notifier), driftProvider.overrideWithValue(db)],
      );
      expect(find.text('0%'), findsNothing);
      expect(notifier.retries, isEmpty);
      await tester.tap(find.byIcon(Icons.refresh));
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byIcon(Icons.refresh), findsNothing);
      expect(notifier.retries, [LocalAssetStub.image1.id]);
      notifier.done.complete();
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.refresh), findsOneWidget);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
