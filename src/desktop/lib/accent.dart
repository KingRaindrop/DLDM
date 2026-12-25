import 'package:material_ui/material_ui.dart';

import 'localization.dart';

// Stored by stable identifier, never by display order or translated name.
enum Accent {
  amber(Color(0xffffb434), Color(0xffffc15c), Color(0xff914a00)),
  tangerine(Color(0xffff9243), Color(0xffffad76), Color(0xff914000)),
  coral(Color(0xffff876e), Color(0xffffa892), Color(0xff9c3928)),
  rose(Color(0xffff8598), Color(0xffffabb5), Color(0xffa52e4a)),
  brick(Color(0xffdb8067), Color(0xfff8b398), Color(0xff893523)),
  latte(Color(0xffd2a072), Color(0xffebc59b), Color(0xff7a4c1c)),
  honey(Color(0xfff7d044), Color(0xfff6dd75), Color(0xff725800)),
  lime(Color(0xffbbd950), Color(0xffc9e878), Color(0xff4c6300)),
  fern(Color(0xff86ce79), Color(0xffa4e799), Color(0xff2b6825)),
  jade(Color(0xff4ac98f), Color(0xff75e1ad), Color(0xff006641)),
  mint(Color(0xff7be1c3), Color(0xff9aeed4), Color(0xff006856)),
  teal(Color(0xff33c4bf), Color(0xff66ddd7), Color(0xff006461)),
  cyan(Color(0xff52cdec), Color(0xff87e2f9), Color(0xff006279)),
  sky(Color(0xff6bbdff), Color(0xff99d2ff), Color(0xff085991)),
  ocean(Color(0xff7ca4f6), Color(0xffa3c2ff), Color(0xff2453a4)),
  slate(Color(0xff9fbbca), Color(0xffbad4e2), Color(0xff3e5967));

  const Accent(this.light, this.dark, this.ink);
  final Color light, dark, ink;

  String title(AppLocalizations l) => switch (this) {
    Accent.amber => l.accentAmber,
    Accent.tangerine => l.accentTangerine,
    Accent.coral => l.accentCoral,
    Accent.rose => l.accentRose,
    Accent.brick => l.accentBrick,
    Accent.latte => l.accentLatte,
    Accent.honey => l.accentHoney,
    Accent.lime => l.accentLime,
    Accent.fern => l.accentFern,
    Accent.jade => l.accentJade,
    Accent.mint => l.accentMint,
    Accent.teal => l.accentTeal,
    Accent.cyan => l.accentCyan,
    Accent.sky => l.accentSky,
    Accent.ocean => l.accentOcean,
    Accent.slate => l.accentSlate,
  };

  ColorScheme scheme(Brightness brightness) {
    final night = brightness == Brightness.dark;
    final original = this == Accent.amber;
    final button = night ? dark : light;
    final text = Color.lerp(ink, const Color(0xff000000), .64)!;
    Color surface(
      int bright,
      int dim,
      int amberBright,
      int amberDim,
      double tint,
    ) {
      if (original) return Color(night ? amberDim : amberBright);
      return Color.lerp(Color(night ? dim : bright), light, tint)!;
    }

    return ColorScheme.fromSeed(
      seedColor: light,
      brightness: brightness,
      primary: night ? dark : ink,
      onPrimary: night
          ? (original ? const Color(0xff412600) : text)
          : const Color(0xffffffff),
      primaryContainer: button,
      onPrimaryContainer: original
          ? Color(night ? 0xff412600 : 0xff372100)
          : text,
      secondaryContainer: original
          ? Color(night ? 0xff523812 : 0xffffe6ba)
          : Color.lerp(
              night ? const Color(0xff16181a) : const Color(0xffffffff),
              button,
              night ? 0.25 : .32,
            ),
      onSecondaryContainer: original
          ? Color(night ? 0xffffe1aa : 0xff5c3500)
          : night
          ? Color.lerp(dark, const Color(0xffffffff), .66)
          : Color.lerp(ink, text, .54),
      tertiary: Color(night ? 0xff93d9aa : 0xff216844),
      surface: surface(0xfff8f8f8, 0xff171718, 0xfff8f6f2, 0xff191816, .045),
      onSurface: surface(0xff1b1b1c, 0xffeeefef, 0xff211e1a, 0xfff1ede6, .03),
      onSurfaceVariant: surface(
        0xff48494a,
        0xffcccccd,
        0xff575148,
        0xffcdc6bb,
        .05,
      ),
      surfaceContainerLowest: surface(
        0xffffffff,
        0xff202122,
        0xffffffff,
        0xff22211f,
        night ? 0.025 : 0,
      ),
      surfaceContainerLow: surface(
        0xfffafafa,
        0xff28292a,
        0xfffaf8f5,
        0xff2c2a27,
        .045,
      ),
      surfaceContainer: surface(
        0xfff1f1f2,
        0xff303132,
        0xfff2f0eb,
        0xff373430,
        .05,
      ),
      surfaceContainerHigh: surface(
        0xfff7f7f8,
        0xff303132,
        0xfff7f4ef,
        0xff35322e,
        .065,
      ),
      surfaceContainerHighest: surface(
        0xffe8e8ea,
        0xff414244,
        0xffe9e5de,
        0xff49453f,
        .07,
      ),
    );
  }

  Color progress(Brightness brightness) => brightness == Brightness.dark
      ? dark
      : this == Accent.amber
      ? const Color(0xffc96400)
      : Color.lerp(ink, light, .20)!;
}

class AccentScope extends InheritedWidget {
  const AccentScope({
    super.key,
    required this.accent,
    required this.change,
    required super.child,
  });
  final Accent accent;
  final ValueChanged<Accent> change;
  static AccentScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AccentScope>();
  @override
  bool updateShouldNotify(AccentScope oldWidget) => accent != oldWidget.accent;
}
