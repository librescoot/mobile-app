// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'scooter_actions_test.dart' as runtime;
import 'support/hash_test_server.dart';

void main() {
  for (final change in ['disconnect', 'same-id', 'other-id']) {
    test('session change $change cannot produce a partial or retargeted battery read', () async {
      final h = runtime.Harness(FakeAsync());
      await runtime.settleTransport();
      final wire = h.wire;
      final server = HashTestServer();
      wire.onWrite = (command) async {
        wire.reply(command == 'cap:ext' ? 'cap:ext:hash=1' : server.answer(command));
        if (command.startsWith('hash:read:')) {
          if (change == 'disconnect') {
            h.device.drop();
          } else {
            if (change == 'same-id') h.session.connected = false;
            h.connect(change == 'same-id' ? 'A' : 'B');
          }
        }
      };
      await expectLater(h.actions.readBatteryIdentities(), throwsStateError);
      expect(server.requests.where((s) => s.startsWith('hash:read:')), hasLength(1));
      h.dispose();
      await runtime.settleTransport();
    });
  }
}
