import 'package:immich_mobile/domain/models/store.model.dart';

enum Setting<T> {
  imageHdr<bool>(StoreKey.imageHdr, true),
  videoHdr<bool>(StoreKey.videoHdr, true),
  aiHdr<bool>(StoreKey.aiHdr, true),
  advancedTroubleshooting<bool>(StoreKey.advancedTroubleshooting, false);

  const Setting(this.storeKey, this.defaultValue);

  final StoreKey<T> storeKey;
  final T defaultValue;
}
