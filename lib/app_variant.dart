import 'package:flutter/foundation.dart';

/// What sets the apps built from this code apart, other than their screens.
///
/// `--dart-define=APP_UI=stasis` builds the other app.
class AppVariant {
  const AppVariant._({
    required this.id,
    required this.title,
    required this.androidPackage,
    required this.appGroup,
    required this.userAgent,
    required this.supportMail,
    required this.librescootHelp,
    required this.onlinePlacesByDefault,
    required this.keylessPerScooter,
    required this.activityLogOptional,
    required this.offersWhite,
    required this.cloudControl,
    required this.watchCompanion,
  });

  static const librescoot = AppVariant._(
    id: 'librescoot',
    title: 'Librescoot App for unu',
    androidPackage: 'org.librescoot.mobile.unu',
    appGroup: 'group.org.librescoot.mobile.unu',
    userAgent: 'LibrescootApp (+https://librescoot.org)',
    supportMail: 'app-support@librescoot.org',
    librescootHelp: 'https://librescoot.org/handbook/getting-started.html',
    onlinePlacesByDefault: false,
    keylessPerScooter: true,
    activityLogOptional: true,
    offersWhite: false,
    cloudControl: false,
    watchCompanion: true,
  );

  static const stasis = AppVariant._(
    id: 'stasis',
    title: 'stasis for unu',
    androidPackage: 'de.freal.unustasis',
    appGroup: 'group.de.freal.unustasis',
    userAgent: 'UnustasisApp (mail@rescoot.org)',
    supportMail: 'mail@rescoot.org',
    librescootHelp: 'https://github.com/reunu/unustasis/wiki/Librescoot',
    onlinePlacesByDefault: true,
    keylessPerScooter: false,
    activityLogOptional: false,
    offersWhite: true,
    cloudControl: true,
    watchCompanion: false,
  );

  /// Constant, so that a build leaves out the other app's screens.
  static const isStasis = String.fromEnvironment('APP_UI', defaultValue: 'librescoot') == 'stasis';

  static AppVariant get current => debugVariant ?? (isStasis ? stasis : librescoot);

  /// Lets a test speak for the other app.
  @visibleForTesting
  static AppVariant? debugVariant;

  final String id;
  final String title;

  /// Where the widget receivers live; placed widgets are bound to these names.
  final String androidPackage;

  /// The iOS group shared with the widget.
  final String appGroup;
  final String userAgent;
  final String supportMail;
  final String librescootHelp;

  /// Whether places are looked up online until the rider turns it off, rather
  /// than only once they have turned it on.
  final bool onlinePlacesByDefault;

  /// Whether each scooter has its own keyless settings, rather than the app.
  final bool keylessPerScooter;

  /// Whether the activity log can be turned off.
  final bool activityLogOptional;
  final bool offersWhite;

  /// Control through Sunshine, without Bluetooth.
  final bool cloudControl;
  final bool watchCompanion;
}
