import 'dart:async';
import 'dart:io';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/infrastructure/repositories/storage.repository.dart';
import 'package:mocktail/mocktail.dart';
import 'package:photo_manager/photo_manager.dart';

import '../../mocks/asset_entity.mock.dart';

class _MockFile extends Mock implements File {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.fluttercandies/photo_manager');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late StorageRepository storage;
  late MockAssetEntity entity;
  late List<String> cancelled;
  late List<String> requested;
  late List<Completer<File?>> reads;

  setUp(() {
    storage = StorageRepository();
    entity = MockAssetEntity();
    cancelled = [];
    requested = [];
    reads = [];
    when(() => entity.id).thenReturn('moving');
    when(() => entity.isLivePhoto).thenReturn(true);
    when(
      () => entity.loadFile(
        withSubtype: true,
        progressHandler: any(named: 'progressHandler'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer((call) {
      requested.add((call.namedArguments[#cancelToken] as PMCancelToken).key);
      reads.add(Completer<File?>());
      return reads.last.future;
    });
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'cancelRequestWithCancelToken');
      cancelled.add(call.arguments['cancelToken'] as String);
      return Completer<void>().future; // The cancellation acknowledgement can stall too.
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('motion extraction times out after 40s without waiting for native cancellation', () {
    fakeAsync((clock) {
      final results = <Object?>[];
      unawaited(storage.loadOhosMotionFile(entity).then<void>(results.add, onError: results.add));
      clock.elapse(const Duration(seconds: 39));
      expect(results, isEmpty);
      expect(cancelled, isEmpty);
      clock.elapse(const Duration(seconds: 1));
      expect(results.single, isA<TimeoutException>());
      expect(cancelled, [requested.single]);
      reads.single.completeError(StateError('late callback'));
      clock.flushMicrotasks();
      expect(results, hasLength(1));
      expect(clock.nonPeriodicTimerCount, 0);
    });
  });

  test('motion extraction preserves the platform error', () async {
    final result = storage.loadOhosMotionFile(entity);
    final error = PlatformException(code: 'live photo error', message: 'Permission denied');
    reads.single.completeError(error);
    await expectLater(result, throwsA(same(error)));
  });

  test('manual cancellation stops only the active read', () {
    fakeAsync((clock) {
      final abort = Completer<void>();
      final results = <File?>[];
      unawaited(storage.loadOhosMotionFile(entity, abortTrigger: abort.future).then(results.add));
      unawaited(storage.loadOhosMotionFile(entity, abortTrigger: abort.future).then(results.add));
      final file = _MockFile();
      when(file.exists).thenAnswer((_) async => true);
      reads.last.complete(file);
      clock.flushMicrotasks();
      abort.complete();
      clock.flushMicrotasks();
      expect(results, [file, null]);
      expect(cancelled, [requested.first]);
      expect(clock.nonPeriodicTimerCount, 0);
      reads.first.complete(File('late.mp4'));
      clock.elapse(const Duration(minutes: 4));
      expect(results, [file, null]);
      expect(cancelled, hasLength(1));
    });
  });

  test('a changed subtype cannot return the original as the motion file', () async {
    when(() => entity.isLivePhoto).thenReturn(false);
    expect(await storage.loadOhosMotionFile(entity), isNull);
    expect(requested, isEmpty);
  });
}
