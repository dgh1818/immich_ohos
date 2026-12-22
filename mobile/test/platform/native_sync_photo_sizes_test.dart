import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/platform/native_sync_api_ohos.g.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('photo sizes pass requested stills and decode nested integer lists', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.immich_mobile.NativeSyncApiOhos.getPhotoSizes',
      NativeSyncApiOhos.pigeonChannelCodec,
    );
    messenger.setMockDecodedMessageHandler(channel, (message) async {
      expect(message, [
        <String>['photo-1'],
        <String>['photo-1'],
      ]);
      return [
        <String, Object?>{
          'photo-1': <Object?>[1234, 1700000000],
        },
      ];
    });
    addTearDown(() => messenger.setMockDecodedMessageHandler(channel, null));

    expect(await NativeSyncApiOhos().getPhotoSizes(['photo-1'], ['photo-1']), {
      'photo-1': [1234, 1700000000],
    });
  });
}
