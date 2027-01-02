import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:unustasis/service/cloud_auth.dart';

import '../support/cloud_fakes.dart';

void main() {
  late FakeSunshine sunshine;
  late MemorySessionStore store;
  late Uri page;

  setUp(() {
    sunshine = FakeSunshine((_) => http.Response('', 200));
    store = MemorySessionStore();
  });

  CloudAuth auth({String Function(Uri page)? returnsTo}) => CloudAuth(
    store: store,
    client: sunshine.client,
    openSignInPage: (url, scheme) async {
      page = Uri.parse(url);
      expect(scheme, 'unustasis');
      return returnsTo!(page);
    },
  );

  test('signs in with a code only this app can redeem', () async {
    final signedOut = auth(
      returnsTo: (page) => 'unustasis://oauth/callback?code=c0de&state=${page.queryParameters['state']}',
    );
    expect(await signedOut.signIn(), isTrue);
    expect(signedOut.signedIn, isTrue);
    final sent = sunshine.tokenRequests.single.bodyFields;
    expect(sent['code'], 'c0de');
    expect(
      base64UrlEncode(sha256.convert(ascii.encode(sent['code_verifier']!)).bytes).replaceAll('=', ''),
      page.queryParameters['code_challenge'],
    );
    final restarted = auth();
    await restarted.restore();
    expect(await restarted.accessToken(), 'second');
  });

  test('does not take an answer to another request', () async {
    final signedOut = auth(returnsTo: (_) => 'unustasis://oauth/callback?code=c0de&state=other');
    await expectLater(signedOut.signIn(), throwsStateError);
    expect(sunshine.tokenRequests, isEmpty);
  });

  test('giving up is not an error', () async {
    final closed = auth(returnsTo: (_) => throw PlatformException(code: 'CANCELED'));
    expect(await closed.signIn(), isFalse);
    final declined = auth(
      returnsTo: (page) => 'unustasis://oauth/callback?error=access_denied&state=${page.queryParameters['state']}',
    );
    expect(await declined.signIn(), isFalse);
    expect(store.value, isNull);
  });

  test('requests that need a new token at once share one refresh', () async {
    store = MemorySessionStore.signedIn(validFor: Duration.zero);
    final expired = auth();
    await expired.restore();
    expect(await Future.wait([expired.accessToken(), expired.accessToken()]), ['second', 'second']);
    expect(sunshine.tokenRequests.single.bodyFields['refresh_token'], 'refresh-1');
    // One that was refused with the old token finds the new one waiting.
    expect(await expired.accessToken(rejected: 'first'), 'second');
    expect(sunshine.tokenRequests, hasLength(1));
  });

  test('a refused refresh signs out, an unreachable Sunshine does not', () async {
    store = MemorySessionStore.signedIn(validFor: Duration.zero);
    final expired = auth();
    await expired.restore();
    sunshine.tokenAnswer = http.Response('', 502);
    await expectLater(expired.accessToken(), throwsA(isA<http.ClientException>()));
    expect(expired.signedIn, isTrue);
    sunshine.tokenAnswer = http.Response('{"error":"invalid_grant"}', 400);
    await expectLater(expired.accessToken(), throwsA(isA<CloudSignedOutException>()));
    expect((expired.signedIn, store.value), (false, null));
  });
}
