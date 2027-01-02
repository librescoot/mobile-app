import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';
import 'package:unustasis/domain/cloud_scooter.dart';
import 'package:unustasis/domain/nav_destination.dart';
import 'package:unustasis/service/cloud_auth.dart';
import 'package:unustasis/service/cloud_control.dart';

import '../support/cloud_fakes.dart';

void main() {
  const link = CloudLink(id: 7, name: 'Waltraud');
  late FakeSunshine sunshine;
  late MemorySessionStore store;
  late CloudControl cloud;

  Future<void> start() async {
    final auth = CloudAuth(store: store, client: sunshine.client);
    cloud = sunshine.control(auth);
    addTearDown(cloud.dispose);
    await cloud.initialize();
  }

  setUp(() {
    SharedPreferencesAsyncPlatform.instance = InMemorySharedPreferencesAsync.withData({
      'cloudEnabled': true,
      'cloudLinks': jsonEncode({'A': const CloudLink(id: 7, name: 'Waltraud').toJson()}),
    });
    sunshine = FakeSunshine((_) => sunshineAnswer(sunshineScooter()));
    store = MemorySessionStore.signedIn();
  });

  List<http.Request> sent(String method) => [...sunshine.requests.where((request) => request.method == method)];

  test('a command goes out once, under one key', () async {
    sunshine.answer = (_) => sunshineAnswer({'status': 'accepted'});
    await start();
    final result = await cloud.send(link, CloudCommand.blinkers, arguments: {'state': 'left'});
    expect(result, isA<CloudAccepted>());
    final request = sent('POST').single;
    expect(request.url.path, '/api/v1/scooters/7/control_requests');
    expect(jsonDecode(request.body), {
      'operation': 'blinkers',
      'arguments': {'state': 'left'},
    });
    expect(request.headers['Authorization'], 'Bearer first');
    expect(request.headers['Idempotency-Key'], matches(RegExp(r'^[A-Za-z0-9_-]{8,128}$')));
  });

  test('a refused command says why', () async {
    sunshine.answer = (_) => sunshineError('scooter_offline');
    await start();
    final result = await cloud.send(link, CloudCommand.unlock);
    expect((result as CloudRejected).reason, 'scooter_offline');
    expect(sunshine.requests, hasLength(1));
  });

  test('without a clear answer it looks up the receipt and never sends again', () async {
    final unclear = <String, http.Response Function()>{
      'uncertain': () => sunshineError('command_uncertain'),
      'still processing': () => sunshineAnswer({'status': 'processing'}, status: 202),
      'proxy error': () => http.Response('<html>', 502),
      'lost answer': () => throw TimeoutException(null),
      'cut off': () => throw const SocketException('Connection reset by peer'),
    };
    final receipts = <String, (http.Response Function(), Matcher)>{
      'accepted': (() => sunshineAnswer({'status': 'accepted'}), isA<CloudAccepted>()),
      'rejected': (() => sunshineAnswer({'status': 'rejected'}), isA<CloudRejected>()),
      'uncertain': (() => sunshineAnswer({'status': 'uncertain'}), isA<CloudUncertain>()),
      'unreachable': (() => throw const SocketException('x'), isA<CloudUncertain>()),
      // It never got there.
      'unknown': (() => sunshineError('not_found', status: 404), isA<CloudRejected>()),
    };
    for (final MapEntry(key: why, value: answer) in unclear.entries) {
      for (final MapEntry(key: receipt, value: (found, expected)) in receipts.entries) {
        sunshine = FakeSunshine((request) => request.method == 'POST' ? answer() : found());
        store = MemorySessionStore.signedIn();
        await start();
        final result = await cloud.send(link, CloudCommand.lock);
        expect(result, expected, reason: '$why, receipt $receipt');
        expect(sent('POST'), hasLength(1));
        final key = sent('POST').single.headers['Idempotency-Key'];
        final asked = sunshine.requests.firstWhere((request) => request.url.path.contains('control_requests/'));
        expect(asked.url.path, '/api/v1/scooters/7/control_requests/$key');
      }
    }
  });

  test('without a network nothing was sent', () async {
    for (final failure in ["Failed host lookup: 'sunshine.rescoot.org'", 'Connection refused', 'Connection failed']) {
      sunshine = FakeSunshine((_) => throw SocketException(failure));
      store = MemorySessionStore.signedIn();
      await start();
      final result = await cloud.send(link, CloudCommand.lock);
      expect((result as CloudRejected).reason, CloudRejected.noConnection, reason: failure);
      expect(sunshine.requests, hasLength(1));
    }
  });

  test('without a token nothing is sent', () async {
    store = MemorySessionStore.signedIn(validFor: Duration.zero);
    sunshine.tokenAnswer = http.Response('', 502);
    await start();
    final result = await cloud.send(link, CloudCommand.lock);
    expect((result as CloudRejected).reason, CloudRejected.noConnection);
    expect((sunshine.requests.length, cloud.signedIn), (0, true));
  });

  test('an expired token is replaced before the command counts as sent', () async {
    sunshine.answer = (request) => request.headers['Authorization'] == 'Bearer first'
        ? http.Response('', 401)
        : sunshineAnswer({'status': 'accepted'});
    await start();
    expect(await cloud.send(link, CloudCommand.lock), isA<CloudAccepted>());
    final keys = {for (final request in sent('POST')) request.headers['Idempotency-Key']};
    expect((sent('POST').length, keys.length), (2, 1));
  });

  test('a sign-in that no longer counts is dropped', () async {
    sunshine.answer = (_) => http.Response('', 401);
    await start();
    final result = await cloud.send(link, CloudCommand.lock);
    expect((result as CloudRejected).reason, CloudRejected.signedOut);
    expect((cloud.signedIn, store.value), (false, null));
  });

  test('destinations are sent and ended the same way', () async {
    sunshine.answer = (_) => sunshineAnswer({
      'status': 'success',
      'receipt': {'status': 'accepted'},
    });
    await start();
    final there = NavDestination(location: const LatLng(52.5, 13.4), name: 'Home');
    expect(await cloud.navigate(link, there), isA<CloudAccepted>());
    expect(await cloud.navigate(link, null), isA<CloudAccepted>());
    final put = sent('PUT').single;
    expect(put.url.path, '/api/v1/scooters/7/destination');
    expect(jsonDecode(put.body), {'latitude': 52.5, 'longitude': 13.4, 'address': 'Home'});
    expect(sent('DELETE').single.headers, contains('Idempotency-Key'));
  });

  test('a linked scooter is reachable while online and recently heard of', () async {
    await start();
    cloud.follow('A');
    await pumpEventQueue();
    expect(cloud.reachable?.name, 'Waltraud');
    expect(cloud.link?.plate, (top: 'ABC', bottom: '123'));
    withClock(Clock.fixed(DateTime.now().add(const Duration(minutes: 2))), () => expect(cloud.reachable, isNull));
    sunshine.answer = (_) => sunshineAnswer(sunshineScooter(online: false));
    await cloud.refresh();
    expect((cloud.reachable, cloud.report?.name), (null, 'Waltraud'));
  });

  test('a late answer about another scooter is not shown', () async {
    await start();
    cloud.follow('A');
    cloud.follow('B');
    await pumpEventQueue();
    expect((cloud.link, cloud.report, cloud.reachable), (null, null, null));
  });

  test('does nothing while switched off', () async {
    await start();
    await cloud.setEnabled(false);
    cloud.follow('A');
    await pumpEventQueue();
    expect((cloud.link, cloud.reachable, sunshine.requests.length), (null, null, 0));
  });
}
