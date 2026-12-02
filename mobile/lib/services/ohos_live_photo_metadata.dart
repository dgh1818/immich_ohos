import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

final _xmpBoxId = Uuid.parse('be7acfcb-97a9-42e8-9c71-999491e3afac');
const _xmpJpegHeader = 'http://ns.adobe.com/xap/1.0/\x00';

List<int> xmpContentIdentifierPacket(String identifier) => utf8.encode(
  '<x:xmpmeta xmlns:x="adobe:ns:meta/">'
  '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
  '<rdf:Description rdf:about="" xmlns:livephoto="urn:livephoto-cid:1.0" '
  'livephoto:ContentIdentifier="$identifier"/>'
  '</rdf:RDF></x:xmpmeta>',
);

String embeddedLivePhotoIdentifier(String photoChecksum, String videoChecksum) =>
    const Uuid().v5(Namespace.oid.value, 'immich-ohos-live-photo-v1:$photoChecksum:$videoChecksum');

Future<String> livePhotoFileChecksum(File file) async => base64Encode((await sha1.bind(file.openRead()).first).bytes);

/// Returns the insertion offsets, or null for formats with metadata or offsets we cannot safely preserve.
Future<(int, int)?> livePhotoInsertionOffsets(File photo, File video) async {
  final photoOffset = await _jpegInsertionOffset(photo);
  if (photoOffset == null) {
    return null;
  }
  final videoOffset = await _mp4InsertionOffset(video);
  return videoOffset == null ? null : (photoOffset, videoOffset);
}

Future<int?> _jpegInsertionOffset(File photo) async {
  final input = await photo.open();
  try {
    final limit = await input.length();
    final soi = await input.read(2);
    if (soi.length != 2 || soi[0] != 0xff || soi[1] != 0xd8) {
      return null;
    }
    var offset = 2;
    var insertionOffset = offset;
    while (offset + 4 <= limit) {
      await input.setPosition(offset);
      final header = await input.read(4);
      if (header.length != 4 || header[0] != 0xff) {
        return null;
      }
      final marker = header[1];
      final length = (header[2] << 8) | header[3];
      final next = offset + 2 + length;
      if (length < 2 || next > limit) {
        return null;
      }
      if (marker == 0xda) {
        return insertionOffset;
      }
      if (marker == 0xe0 && offset == insertionOffset) {
        insertionOffset = next;
      }
      if (marker == 0xe1 || marker == 0xe2) {
        final prefix = latin1.decode(await input.read(length > 140 ? 138 : length - 2));
        // Only plain EXIF APP1 and non-MPF APP2 are supported here. Existing XMP packets can have an extended packet.
        if ((marker == 0xe1 && !prefix.startsWith('Exif\x00\x00')) || prefix.startsWith('MPF\x00')) {
          return null;
        }
      }
      offset = next;
    }
    return null;
  } finally {
    await input.close();
  }
}

Future<int?> _mp4InsertionOffset(File video) async {
  final input = await video.open();
  try {
    final limit = await input.length();
    var offset = 0;
    var hasMedia = false;
    var hasMovie = false;
    while (offset + 8 <= limit) {
      await input.setPosition(offset);
      final header = await input.read(8);
      if (header.length != 8) {
        return null;
      }
      var length = ByteData.sublistView(header).getUint32(0);
      final kind = ascii.decode(header.sublist(4), allowInvalid: true);
      var headerSize = 8;
      if (length == 1) {
        final extended = await input.read(8);
        if (extended.length != 8) {
          return null;
        }
        length = ByteData.sublistView(extended).getUint64(0);
        headerSize = 16;
      }
      if (length < headerSize || length > limit - offset || (offset == 0 && kind != 'ftyp') || kind == 'uuid') {
        return null;
      }
      if (kind == 'moov') {
        final metadataLength = length - headerSize;
        if (metadataLength > 8 * 1024 * 1024) {
          return null;
        }
        final metadata = latin1.decode(await input.read(metadataLength));
        if (metadata.contains('adobe:ns:meta') ||
            metadata.contains('ContentIdentifier') ||
            metadata.contains('MediaGroupUUID') ||
            metadata.contains('com.apple.quicktime.content.identifier') ||
            metadata.contains(latin1.decode(_xmpBoxId))) {
          return null;
        }
        hasMovie = true;
      }
      hasMedia |= kind == 'mdat';
      offset += length;
    }
    return offset == limit && hasMedia && hasMovie ? offset : null;
  } finally {
    await input.close();
  }
}

Future<(String, String)> writeEmbeddedLivePhotoVideo(
  File source,
  File output, {
  required int expectedSize,
  required String photoChecksum,
}) async {
  final sourceDigest = _DigestSink();
  final outputDigest = _DigestSink();
  final original = sha1.startChunkedConversion(sourceDigest);
  final checksum = sha1.startChunkedConversion(outputDigest);
  final timestamp = source.lastModifiedSync();
  await output.create(exclusive: true);
  final destination = await output.open(mode: FileMode.write);
  late String identifier;
  try {
    var size = 0;
    await for (final bytes in source.openRead()) {
      size += bytes.length;
      original.add(bytes);
      checksum.add(bytes);
      await destination.writeFrom(bytes);
    }
    if (size != expectedSize || timestamp != source.lastModifiedSync()) {
      throw FileSystemException('Motion video changed while preparing upload', source.path);
    }
    original.close();
    identifier = embeddedLivePhotoIdentifier(photoChecksum, base64Encode(sourceDigest.value.bytes));
    final metadata = _mp4Box(xmpContentIdentifierPacket(identifier));
    checksum.add(metadata);
    await destination.writeFrom(metadata);
    checksum.close();
    await destination.flush();
  } finally {
    await destination.close();
  }
  await output.setLastModified(timestamp);
  return (identifier, base64Encode(outputDigest.value.bytes));
}

Future<String> writeEmbeddedLivePhotoImage(
  File source,
  File output, {
  required int insertionOffset,
  required String identifier,
  required String sourceChecksum,
}) async {
  final metadata = _jpegSegment(xmpContentIdentifierPacket(identifier));
  final timestamp = source.lastModifiedSync();
  final sourceDigest = _DigestSink();
  final digest = _DigestSink();
  final original = sha1.startChunkedConversion(sourceDigest);
  final checksum = sha1.startChunkedConversion(digest);
  await output.create(exclusive: true);
  final destination = await output.open(mode: FileMode.write);
  try {
    await for (final bytes in source.openRead(0, insertionOffset)) {
      original.add(bytes);
      checksum.add(bytes);
      await destination.writeFrom(bytes);
    }
    checksum.add(metadata);
    await destination.writeFrom(metadata);
    await for (final bytes in source.openRead(insertionOffset)) {
      original.add(bytes);
      checksum.add(bytes);
      await destination.writeFrom(bytes);
    }
    original.close();
    if (sourceChecksum != base64Encode(sourceDigest.value.bytes)) {
      throw FileSystemException('Still photo changed while preparing upload', source.path);
    }
    checksum.close();
    await destination.flush();
  } finally {
    await destination.close();
  }
  await output.setLastModified(timestamp);
  return base64Encode(digest.value.bytes);
}

Uint8List _jpegSegment(List<int> packet) {
  final metadata = [...ascii.encode(_xmpJpegHeader), ...packet];
  final bytes = Uint8List(4 + metadata.length);
  ByteData.sublistView(bytes)
    ..setUint16(0, 0xffe1)
    ..setUint16(2, metadata.length + 2);
  return bytes..setRange(4, bytes.length, metadata);
}

Uint8List _mp4Box(List<int> packet) {
  final bytes = Uint8List(24 + packet.length);
  ByteData.sublistView(bytes).setUint32(0, bytes.length);
  return bytes
    ..setRange(4, 8, ascii.encode('uuid'))
    ..setRange(8, 24, _xmpBoxId)
    ..setRange(24, bytes.length, packet);
}

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
