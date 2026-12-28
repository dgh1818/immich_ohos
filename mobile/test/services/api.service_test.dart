import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:immich_mobile/infrastructure/repositories/network.repository.dart';
import 'package:immich_mobile/services/api.service.dart';

void main() {
  List<Request> redirect(String from, String to) {
    final requests = <Request>[];
    NetworkRepository.client = MockClient((request) async {
      requests.add(request);
      final address = request.url.toString();
      if (address.startsWith(from)) {
        return Response('', 308, headers: {'location': address.replaceFirst(from, to)}, isRedirect: true);
      }
      return switch (request.url.path) {
        '/.well-known/immich' => Response('{"api":{"endpoint":"/api"}}', 200),
        '/api/server/ping' => Response('{"res":"pong"}', 200),
        _ => Response('', 404),
      };
    });
    return requests;
  }

  group('resolveEndpoint', () {
    for (final (input, discovery, expected) in [
      ('', Response('', 404), '/api'),
      ('/', Response('<html>', 200), '/api'),
      ('/api/', Response('', 404), '/api'),
      ('/photos', Response('', 404), '/photos/api'),
      ('', Response('{"api":{"endpoint":"/api"}}', 200), '/api'),
      ('', Response('{"api":{"endpoint":"/gateway/"}}', 200), '/gateway'),
      ('', Response('{"api":{}}', 200), '/api'),
    ]) {
      test(
        'ping and version use $expected for "$input" with discovery ${discovery.statusCode} ${discovery.body}',
        () async {
          const origin = 'http://immich.test:2283';
          final discoveryPath = '${input.replaceFirst(RegExp(r'/+$'), '')}/.well-known/immich';
          final responses = {
            discoveryPath: discovery,
            '$expected/server/ping': Response('{"res":"pong"}', 200),
            '$expected/server/version': Response('{"major":4,"minor":0,"patch":1}', 200),
          };
          final paths = <String>[];
          NetworkRepository.client = MockClient((request) async {
            paths.add(request.url.path);
            return responses[request.url.path] ?? Response('', 404);
          });

          final api = ApiService();
          api.setEndpoint(await api.resolveEndpoint('$origin$input'));
          final version = await api.serverInfoApi.getServerVersion();
          expect(paths, responses.keys);
          expect(version?.patch_, 1);
          expect(version?.featureLevel, 0);
        },
      );
    }

    test('Should use https when the server redirects http to https', () async {
      redirect('http://immich.test', 'https://immich.test');

      expect(await ApiService().resolveEndpoint('http://immich.test'), 'https://immich.test/api');
    });

    test('Should throw before sending anything to another server the address redirects to', () async {
      final requests = redirect('http://immich.test', 'https://other.test');

      await expectLater(
        ApiService().resolveEndpoint('http://immich.test'),
        throwsA(isA<ServerRedirectException>().having((e) => e.to.origin, 'to', 'https://other.test')),
      );
      expect(requests.single.followRedirects, isFalse);
    });
  });
}
