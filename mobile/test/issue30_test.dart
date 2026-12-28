import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/models/server_info/server_version.model.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/utils/semver.dart';
import 'package:immich_mobile/utils/version_compatibility.dart';
import 'package:openapi/api.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const origin = 'http://example.test:2283';
  const triple = {'major': 4, 'minor': 0, 'patch': 1};
  for (final level in [null, 0, 2, 3, 4, 5]) {
    test('version DTO level $level', () {
      final raw = <String, dynamic>{...triple, if (level != null) 'featureLevel': level};
      final dto = ServerVersionResponseDto.fromJson(raw)!;
      expect(dto.featureLevel, level ?? 0);
      final version = ServerVersion.fromDto(dto);
      expect(version.prerelease, isNull);
      expect(version.supportsPasskeys, (level ?? 0) >= 2);
      expect(version.supportsSyncPendingReset, (level ?? 0) >= 3);
      expect(version.supportsAlbumPinning, (level ?? 0) >= 4);
      expect(getVersionCompatibilityMessage(serverVersion: version, appVersion: SemVer.fromString('4.0.0')), isNull);
    });
  }

  for (final scenario in ['normal', '404', 'html', 'explicit', 'prefix', 'custom', 'failed']) {
    test('probe and version use the same endpoint: $scenario', () async {
      final input = switch (scenario) {
        'explicit' => '/api',
        'prefix' => '/photos',
        _ => '',
      };
      final base = scenario == 'custom' ? '/gateway' : (scenario == 'prefix' ? '/photos/api' : '/api');
      final paths = <String>[];
      final client = MockClient((request) async {
        final path = request.url.path;
        paths.add(path);
        if (path.endsWith('/.well-known/immich')) {
          if (scenario == 'html') return http.Response('<html>', 200);
          if (scenario == 'normal' || scenario == 'custom') {
            return http.Response(jsonEncode({'api': {'endpoint': base}}), 200);
          }
          return http.Response('', 404);
        }
        if (path == '$base/server/ping' && scenario != 'failed') {
          return http.Response('{"res":"pong"}', 200);
        }
        if (path == '$base/server/version') {
          return http.Response(jsonEncode({...triple, 'prerelease': null, 'featureLevel': 5}), 200);
        }
        return http.Response('', 503);
      });
      NetworkRepository.client = client;
      addTearDown(client.close);
      final service = ApiService();
      final result = service.resolveEndpoint('$origin$input/');
      if (scenario == 'failed') {
        await expectLater(result, throwsA(isA<ApiException>()));
        return;
      }
      final endpoint = await result;
      expect(endpoint, '$origin$base');
      service.setEndpoint(endpoint);
      expect((await service.serverInfoApi.getServerVersion())?.featureLevel, 5);
      expect(paths, ['$input/.well-known/immich', '$base/server/ping', '$base/server/version']);
    });
  }
}
