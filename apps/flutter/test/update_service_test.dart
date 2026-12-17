import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:xdremux/services/update_service.dart';

const _apiUrl =
    'https://api.github.com/repos/BeetMan/XDRemux-Flutter/releases/latest';

class _Outcome {
  const _Outcome(this.info, this.requests);
  final UpdateInfo? info;
  final List<http.Request> requests;
}

/// Runs one check with an offline client that records every request.
Future<_Outcome> _check(
  Future<http.Response> Function(http.Request request) handler,
) async {
  final requests = <http.Request>[];
  final info = await http.runWithClient(
    () => UpdateService.checkForUpdate(),
    () => MockClient((request) async {
      requests.add(request);
      return handler(request);
    }),
  );
  return _Outcome(info, requests);
}

http.Response _release(Map<String, Object?> body, {int status = 200}) =>
    http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'XDRemux',
      packageName: 'io.github.beetman.xdremux',
      version: '1.5.2',
      buildNumber: '52',
      buildSignature: '',
    );
  });

  test('newer release returns its tag, name and download page', () async {
    final outcome = await _check(
      (_) async => _release({
        'tag_name': 'v1.5.10',
        'name': 'XDRemux 1.5.10',
        'html_url':
            'https://github.com/BeetMan/XDRemux-Flutter/releases/tag/v1.5.10',
      }),
    );

    expect(outcome.requests, hasLength(1));
    final request = outcome.requests.single;
    expect(request.method, 'GET');
    expect(request.url, Uri.parse(_apiUrl));
    expect(request.headers['Accept'], 'application/vnd.github+json');
    final info = outcome.info;
    expect(info, isNotNull);
    expect(info!.latestVersion, '1.5.10');
    expect(info.releaseName, 'XDRemux 1.5.10');
    expect(
      info.releaseUrl,
      'https://github.com/BeetMan/XDRemux-Flutter/releases/tag/v1.5.10',
    );
  });

  test('the same version returns null after one request', () async {
    final outcome = await _check(
      (_) async => _release({
        'tag_name': 'v1.5.2',
        'name': 'XDRemux 1.5.2',
        'html_url':
            'https://github.com/BeetMan/XDRemux-Flutter/releases/tag/v1.5.2',
      }),
    );
    expect(outcome.requests, hasLength(1));
    expect(outcome.info, isNull);
  });

  test('an older release returns null after one request', () async {
    final outcome = await _check(
      (_) async => _release({
        'tag_name': 'v1.5.1',
        'name': 'XDRemux 1.5.1',
        'html_url':
            'https://github.com/BeetMan/XDRemux-Flutter/releases/tag/v1.5.1',
      }),
    );
    expect(outcome.requests, hasLength(1));
    expect(outcome.info, isNull);
  });

  for (final tag in ['', 'v', 'V']) {
    test('empty tag "$tag" returns null after one request', () async {
      final outcome = await _check(
        (_) async => _release({
          'tag_name': tag,
          'name': 'XDRemux preview',
          'html_url': 'https://github.com/BeetMan/XDRemux-Flutter/releases',
        }),
      );
      expect(outcome.requests, hasLength(1));
      expect(outcome.info, isNull);
    });
  }

  test('a 403 response returns null after one request', () async {
    final outcome = await _check(
      (_) async => _release({
        'message': 'API rate limit exceeded',
        'tag_name': 'v9.9.9',
        'name': 'Must not be read',
        'html_url': 'https://github.com/BeetMan/XDRemux-Flutter/releases',
      }, status: 403),
    );
    expect(outcome.requests, hasLength(1));
    expect(outcome.info, isNull);
  });

  test('invalid JSON returns null after one request', () async {
    final outcome = await _check(
      (_) async => http.Response(
        '{"tag_name": "v1.5.10"',
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    expect(outcome.requests, hasLength(1));
    expect(outcome.info, isNull);
  });

  test('a connection exception returns null after one request', () async {
    final outcome = await _check((request) async {
      throw http.ClientException('offline', request.url);
    });
    expect(outcome.requests, hasLength(1));
    expect(outcome.info, isNull);
  });

  testWidgets('an unfinished request times out after eight seconds', (
    tester,
  ) async {
    final pending = Completer<http.Response>();
    final requests = <http.Request>[];
    UpdateInfo? result;
    var completed = false;

    final checked = http.runWithClient(
      () => UpdateService.checkForUpdate(),
      () => MockClient((request) {
        requests.add(request);
        return pending.future;
      }),
    );
    unawaited(
      checked.then((value) {
        result = value;
        completed = true;
      }),
    );

    await tester.pump();
    expect(requests, hasLength(1));
    expect(completed, isFalse);

    await tester.pump(const Duration(seconds: 7));
    expect(completed, isFalse, reason: 'seven seconds is not a timeout');
    expect(requests, hasLength(1));

    await tester.pump(const Duration(seconds: 1));
    await checked;
    expect(completed, isTrue);
    expect(result, isNull);
    expect(requests, hasLength(1), reason: 'a timeout must not retry');

    // Release the mock's pending future so no work outlives the test.
    pending.complete(http.Response('{"tag_name":"v1.5.10"}', 200));
    await tester.pump();
  });
}
