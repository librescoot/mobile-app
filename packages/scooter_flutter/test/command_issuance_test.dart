import 'dart:async';
import 'dart:convert';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scooter_flutter/command_transport.dart';
import 'package:scooter_flutter/scooter_flutter.dart'
    show CharacteristicRepository;

class _Device extends Fake implements BluetoothDevice {
  @override
  bool isDisconnected = false;
}

class _Characteristic extends Fake implements BluetoothCharacteristic {
  _Characteristic(this.trace);
  final List<String> trace;
  bool synchronousFailure = false;
  bool asynchronousFailure = false;
  final values = StreamController<List<int>>.broadcast(sync: true);
  // A plain broadcast cancel returns a root-zone future that fakeAsync never
  // completes.
  @override
  Stream<List<int>> get onValueReceived => Stream<List<int>>.multi((sink) {
        final subscription = values.stream.listen(sink.addSync);
        sink.onCancel = () {
          subscription.cancel();
          return Future<void>.value();
        };
      });
  @override
  bool get isNotifying => true;
  @override
  Future<void> write(List<int> bytes,
      {bool withoutResponse = false,
      bool allowLongWrite = false,
      int timeout = 15}) {
    trace.add('write:${String.fromCharCodes(bytes)}');
    if (synchronousFailure) throw StateError('native invocation failed');
    if (asynchronousFailure) {
      return Future.error(StateError('native ACK failed'));
    }
    return Future.value();
  }
}

void main() {
  test('an unresponsive extended channel lets one probe through per interval',
      () {
    fakeAsync((async) {
      final trace = <String>[];
      final device = _Device();
      final response = _Characteristic(trace);
      final repo = CharacteristicRepository(device)
        ..extendedNotifyVerified = true
        ..extendedCommandCharacteristic = _Characteristic(trace)
        ..extendedResponseCharacteristic = response;
      repo.noteSilentExtendedCommand();
      repo.noteSilentExtendedCommand();
      final results = <String?>[];
      void send(String command) {
        sendLsExtendedCommand(device, repo, command).then(results.add);
        async.flushMicrotasks();
      }

      send('skipped');
      expect(results, [null]);
      expect(trace, isEmpty, reason: 'nothing is written to a dead channel');
      expect(async.pendingTimers, isEmpty);

      async.elapse(CharacteristicRepository.extendedProbeInterval);
      send('probe');
      async.elapse(extendedResponseTimeout);
      expect(results, [null, null]);
      expect(trace, ['write:probe']);

      send('skipped-again');
      expect(results, [null, null, null]);
      expect(trace, ['write:probe']);

      async.elapse(CharacteristicRepository.extendedProbeInterval);
      send('answered');
      response.values.add(utf8.encode('answered:ok'));
      async.flushMicrotasks();
      expect(results.last, 'answered:ok');

      send('next');
      expect(trace, ['write:probe', 'write:answered', 'write:next']);
      response.values.add(utf8.encode('next:ok'));
      async.flushMicrotasks();
      expect(results.last, 'next:ok');
    });
  });

  for (final rejection in [
    'no-device',
    'disconnected',
    'missing-command',
    'stale',
    'non-ASCII'
  ]) {
    test('sendCommand $rejection is known before native issuance', () async {
      final trace = <String>[];
      final device = _Device()..isDisconnected = rejection == 'disconnected';
      final repo = CharacteristicRepository(device)
        ..commandCharacteristic =
            rejection == 'missing-command' ? null : _Characteristic(trace);
      await expectLater(
          sendCommand(rejection == 'no-device' ? null : device, repo,
              rejection == 'non-ASCII' ? 'café' : 'scooter:state unlock',
              isCurrent: () => rejection != 'stale',
              onWriteIssued: () => trace.add('issued')),
          throwsA(anything));
      expect(trace, isEmpty);
    });
  }
  for (final mode in ['success', 'sync-error', 'async-error']) {
    test('sendCommand marks possible issuance before $mode native result',
        () async {
      final trace = <String>[];
      final device = _Device();
      final command = _Characteristic(trace)
        ..synchronousFailure = mode == 'sync-error'
        ..asynchronousFailure = mode == 'async-error';
      final repo = CharacteristicRepository(device)
        ..commandCharacteristic = command;
      final result = sendCommand(device, repo, 'scooter:state unlock',
          onWriteIssued: () => trace.add('issued'));
      if (mode == 'success') {
        await result;
      } else {
        await expectLater(result, throwsStateError);
      }
      expect(trace, ['issued', 'write:scooter:state unlock']);
    });
  }
}
