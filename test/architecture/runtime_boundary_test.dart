import 'dart:io';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('UI has no raw BLE transport or legacy command escape hatches', () {
    for (final file in Directory('lib/ui').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      for (final escape in [
        'characteristicRepository',
        'myScooter',
        'ble_commands.dart',
        'characteristic_repository.dart',
        "package:flutter_blue_plus/",
        '.readRssi(',
        '.setNotifyValue(',
        'BluetoothCharacteristic',
      ]) {
        expect(source, isNot(contains(escape)), reason: '${file.path}: $escape');
      }
    }
  });
  test('app and background widget publication consume only the shared ID view', () {
    for (final path in ['lib/app.dart', 'lib/background/bg_service.dart']) {
      final source = File(path).readAsStringSync();
      expect(source, contains('currentScooterId'));
      expect(source, isNot(contains('myScooter')));
      expect(source, isNot(contains('characteristicRepository')));
    }
    final facade = File('lib/scooter_service.dart').readAsStringSync();
    expect(facade, isNot(contains('late CharacteristicRepository characteristicRepository')));
    expect(facade, contains('BluetoothDevice? get myScooter => _session.device;'));
  });
  test('Provider metadata effects cannot own asynchronous store workflows', () {
    final facade = File('lib/scooter_service.dart').readAsStringSync();
    // Release widget reconnect uses this synchronous ID-only compatibility view,
    // not an awaited metadata-selection/publication workflow.
    const recentIdView = 'String? get mostRecentSavedScooterId => store.getMostRecent()?.id;';
    expect(recentIdView.allMatches(facade), hasLength(1));
    final source = facade.replaceFirst(recentIdView, '');
    for (final operation in ['rename', 'recolor', 'load', 'remove', 'add', 'getMostRecent']) {
      expect(source, isNot(matches(RegExp(r'store\s*\.\s*' + operation + r'\s*\('))), reason: operation);
    }
    expect(source, isNot(matches(RegExp(r'await\s+(?:runtime\.)?getMostRecentScooter\s*\('))));
    for (final operation in ['rename', 'recolor']) {
      expect(source, contains('runtime.${operation}SavedScooter('));
    }
    // The only direct store operations left are compatibility map/ID views,
    // ping's concrete model effect, demo persistence and what concerns scooters
    // without Bluetooth, which the runtime knows nothing of; none select/publish
    // a saved-metadata workflow after an await.
    expect(RegExp(r'\bstore\s*\.\s*(\w+)').allMatches(source).map((match) => match[1]).toSet(),
        {'scooters', 'updatePing', 'getIds', 'preferredId', 'save'});
  });
  test('Provider composes shared runtime rather than wire polling or cache loops', () {
    final source = File('lib/scooter_service.dart').readAsStringSync();
    for (final escape in [
      'Timer.periodic',
      'readRssi(',
      '.isScanning.listen(',
      'await store.load()',
      'await store.remove(',
      'await store.add(',
      'await device.',
      '.removeBond(',
      'jsonDecode(',
      'jsonEncode(',
      '_expireManualConnectionTarget(',
      'Duration(milliseconds: 500)',
      'Duration(seconds: 20)',
      'Duration(seconds: 60)',
      'while (',
      'withExtendedChannel(',
    ]) {
      expect(source, isNot(contains(escape)), reason: escape);
    }
    for (final delegate in [
      'ScooterRuntime<SavedScooter>(',
      'runtime.initialize()',
      'runtime.dispose()',
      'runtime.didChangeAppLifecycleState(state)',
      'runtime.refetchSavedScooters()',
      'runtime.pollLocation()',
      'runtime.prepareExplicitAction(EventType.unlock)'
    ]) {
      expect(source, contains(delegate));
    }
    final activity = File('lib/domain/statistics_helper.dart').readAsStringSync();
    for (final algorithm in ['_writeQueue', 'jsonEncode(', 'getStringList(', 'setStringList(']) {
      expect(activity, isNot(contains(algorithm)));
    }
    expect(activity, contains('extends ActivityStore'));
    expect(activity, contains('addDemoLogs()'));
  });
}
