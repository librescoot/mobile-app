import 'package:shared_preferences/shared_preferences.dart';

import '../app_variant.dart';

/// Whether coordinates may be sent out to look up the name of a place.
Future<bool> onlinePlacesAllowed([SharedPreferencesAsync? preferences]) async =>
    await (preferences ?? SharedPreferencesAsync()).getBool('osmConsent') ?? AppVariant.current.onlinePlacesByDefault;

/// Whether a search the rider typed in may go online. Where looking up places
/// is on by default, typing one in is consent enough.
Future<bool> onlineSearchAllowed([SharedPreferencesAsync? preferences]) async =>
    AppVariant.current.onlinePlacesByDefault || await onlinePlacesAllowed(preferences);
