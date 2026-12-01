import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:scooter_core/scooter_core.dart';

final _log = Logger('ScooterStorage');

class ScooterStorage<T extends SavedScooterRecord> {
  final SharedPreferencesAsync _prefs;
  final T Function(String, Map<String, dynamic>) decode;
  final T Function({required String id, String? name, int? color, DateTime? lastPing}) create;
  final String defaultName;

  ScooterStorage({
    required this.decode,
    required this.create,
    required this.defaultName,
    SharedPreferencesAsync? prefs,
  }) : _prefs = prefs ?? SharedPreferencesAsync();

  Map<String, T> _scooters = {};
  bool _loaded = false;

  /// Stored records that failed to decode, kept verbatim so a save does not
  /// erase them.
  Map<String, dynamic> _undecodable = {};

  Map<String, T> get scooters => _scooters;

  /// Assigning the map makes it authoritative, so later mutations do not
  /// reload over it.
  set scooters(Map<String, T> value) {
    _scooters = value;
    _loaded = true;
  }

  Future<void> load() async {
    _log.info("Fetching saved scooters from SharedPreferences");
    final String? saved;
    try {
      saved = await _prefs.getString("savedScooters");
    } catch (e, stack) {
      _log.severe("Error reading saved scooters", e, stack);
      _scooters = {};
      _undecodable = {};
      _loaded = false;
      return;
    }
    Map<String, T> loaded = {};
    final undecodable = <String, dynamic>{};
    if (saved == null) {
      _log.info("No saved scooters found");
    } else {
      try {
        Map<String, dynamic> data = jsonDecode(saved) as Map<String, dynamic>;
        _log.info("Found ${data.length} saved scooters");
        for (final MapEntry(key: id, value: record) in data.entries) {
          if (record is! Map<String, dynamic>) continue;
          try {
            loaded[id] = decode(id, record);
          } catch (e, stack) {
            _log.warning("Skipping saved scooter $id that could not be read", e, stack);
            undecodable[id] = record;
          }
        }
        _log.info("Successfully fetched saved scooters: $loaded");
      } catch (e, stack) {
        _log.severe("Saved scooters are not a JSON object", e, stack);
      }
    }
    _scooters = loaded;
    _undecodable = undecodable;
    _loaded = true;
  }

  /// Mutations write the whole map, so they refuse to run over storage that
  /// could not be read.
  Future<void> _ensureLoaded() async {
    if (!_loaded) await load();
    if (!_loaded) throw StateError("Saved scooters could not be read");
  }

  Future<void> save() async {
    await _prefs.setString("savedScooters", jsonEncode({..._undecodable, ...scooters}));
  }

  Map<String, T> filterAutoConnect(
    Map<String, T> input,
  ) {
    if (input.length == 1) {
      return Map.from(input);
    }
    Map<String, T> filtered = Map.from(input);
    filtered.removeWhere((key, value) => !value.autoConnect);
    return filtered;
  }

  T? getMostRecent() {
    _log.info("Getting most recent scooter from savedScooters");
    if (scooters.isEmpty) {
      _log.info("No saved scooters found, returning null");
      return null;
    }
    if (scooters.length == 1) {
      _log.info("Only one saved scooter found, returning it one way or another");
      if (scooters.values.first.autoConnect == false) {
        _log.info(
          "we'll reenable autoconnect for this scooter, since it's the only one available",
        );
        scooters.values.first.autoConnect = true;
      }
      return scooters.values.first;
    }

    List<T> autoConnectScooters = filterAutoConnect(scooters).values.toList();
    T? mostRecentScooter;
    for (var scooter in autoConnectScooters) {
      if (mostRecentScooter == null || scooter.lastPing.isAfter(mostRecentScooter.lastPing)) {
        mostRecentScooter = scooter;
      }
    }
    _log.info("Most recent scooter: $mostRecentScooter");
    return mostRecentScooter;
  }

  Future<List<String>> getIds({bool onlyAutoConnect = false}) async {
    if (scooters.isNotEmpty) {
      _log.info("Getting ids of already fetched scooters");
      if (onlyAutoConnect) {
        return filterAutoConnect(scooters).keys.toList();
      }
      return scooters.keys.toList();
    }
    // nothing saved locally yet, check prefs
    _log.info("No saved scooters, checking SharedPreferences");
    if (await _prefs.containsKey("savedScooters")) {
      _log.info("Found saved scooters in SharedPreferences, fetching...");
      await load();
      if (onlyAutoConnect) {
        return filterAutoConnect(scooters).keys.toList();
      }
      return scooters.keys.toList();
    }
    _log.info(
      "No saved scooters found in SharedPreferences, returning empty list",
    );
    return [];
  }

  /// Adds a new scooter if it doesn't already exist.
  /// Returns true if a new scooter was added, false if it already existed.
  Future<bool> add(String id) async {
    await _ensureLoaded();
    if (scooters.containsKey(id)) {
      return false;
    }
    scooters[id] = create(
      name: defaultName,
      id: id,
      color: 0,
      lastPing: DateTime.now(),
    );
    await save();
    return true;
  }

  Future<void> remove(String id) async {
    await _ensureLoaded();
    scooters.remove(id);
    _undecodable.remove(id);
    await save();
  }

  Future<void> rename(String id, String name) async {
    await _ensureLoaded();
    if (scooters[id] == null) {
      scooters[id] = create(name: name, id: id);
    } else {
      scooters[id]!.name = name;
    }
    await save();
  }

  Future<void> recolor(String id, int color) async {
    await _ensureLoaded();
    if (scooters[id] == null) {
      scooters[id] = create(color: color, id: id);
    } else {
      scooters[id]!.color = color;
    }
    await save();
  }

  void updatePing(String id) {
    if (scooters.containsKey(id)) {
      scooters[id]!.lastPing = DateTime.now();
    }
  }
}
