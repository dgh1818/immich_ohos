import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/utils/async_mutex.dart';

void main() {
  group('Test AsyncMutex grouped', () {
    test('test ordered execution', () async {
      final AsyncMutex lock = AsyncMutex();
      final List<int> events = [];
      expect(0, lock.enqueued);
      unawaited(lock.run(() => Future.delayed(const Duration(milliseconds: 10), () => events.add(1))));
      expect(1, lock.enqueued);
      unawaited(lock.run(() => Future.delayed(const Duration(milliseconds: 3), () => events.add(2))));
      expect(2, lock.enqueued);
      unawaited(lock.run(() => Future.delayed(const Duration(milliseconds: 1), () => events.add(3))));
      expect(3, lock.enqueued);
      await lock.run(() => Future.delayed(const Duration(milliseconds: 10), () => events.add(4)));
      expect(0, lock.enqueued);
      expect(events, [1, 2, 3, 4]);
    });

    test('a handled operation error is not emitted again when the next operation runs', () async {
      final errors = <Object>[];
      final zone = Zone.current.fork(
        specification: ZoneSpecification(handleUncaughtError: (_, _, _, error, _) => errors.add(error)),
      );
      await zone.run(() async {
        final lock = AsyncMutex();
        await expectLater(lock.run<void>(() async => throw StateError('expected')), throwsStateError);
        expect(await lock.run(() async => 42), 42);
        await Future<void>.delayed(Duration.zero);
      });
      expect(errors, isEmpty);
    });
  });
}
