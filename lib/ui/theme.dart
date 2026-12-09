import 'package:flutter/material.dart';

// Lamplight (DESIGN.md): petrol ground, teal for selection and progress,
// amber (tertiary) for buttons that make or fetch something.
const kTeal = Color(0xFF1F6268);
const kTealDark = Color(0xFF6CC3BD);
const kAmber = Color(0xFFF2B45C);
const kAmberInk = Color(0xFF2A1A05);

/// The app's motion length, or none under "Remove animations".
Duration motion(BuildContext context, [int ms = 220]) =>
    MediaQuery.maybeDisableAnimationsOf(context) ?? false ? Duration.zero : Duration(milliseconds: ms);

// The site's cubic-bezier(0.2,0.7,0.2,1), so app and site move alike.
const kEase = Cubic(0.2, 0.7, 0.2, 1);

/// Book titles and headlines: the system serif (Noto Serif on Android).
TextTheme _type(TextTheme base) {
  TextStyle? serif(TextStyle? s, {double? spacing}) => s?.copyWith(fontFamily: 'serif', letterSpacing: spacing);
  return base.copyWith(
    displaySmall: serif(base.displaySmall, spacing: -0.5),
    headlineLarge: serif(base.headlineLarge, spacing: -0.4),
    headlineMedium: serif(base.headlineMedium, spacing: -0.3),
    headlineSmall: serif(base.headlineSmall, spacing: -0.2),
    titleLarge: serif(base.titleLarge),
    labelLarge: base.labelLarge?.copyWith(letterSpacing: 0.1),
  );
}

ThemeData _base(ColorScheme scheme, {bool oled = false}) {
  final outline = scheme.outlineVariant;
  // OLED: no grey slabs and no shadows. Surfaces stay #000; edges carry the structure.
  final edge = oled ? BorderSide(color: outline) : BorderSide.none;
  final shadow = oled ? Colors.transparent : Colors.black.withValues(alpha: 0.35);
  final round14 = RoundedRectangleBorder(borderRadius: BorderRadius.circular(14));
  final t = ThemeData(useMaterial3: true, colorScheme: scheme);
  return t.copyWith(
    textTheme: _type(t.textTheme),
    scaffoldBackgroundColor: scheme.surface,
    canvasColor: scheme.surface,
    materialTapTargetSize: MaterialTapTargetSize.padded, // 48dp minimum, phones and tablets
    visualDensity: VisualDensity.standard,
    cardTheme: CardThemeData(
      elevation: oled ? 0 : 1,
      shadowColor: shadow,
      color: oled ? Colors.black : scheme.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: const BorderRadius.all(Radius.circular(18)), side: edge),
      clipBehavior: Clip.antiAlias,
    ),
    appBarTheme: AppBarTheme(
      backgroundColor: scheme.surface,
      surfaceTintColor: oled ? Colors.transparent : scheme.surfaceTint,
      scrolledUnderElevation: oled ? 0 : 3,
      titleTextStyle: _type(t.textTheme).titleLarge?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w600),
      shape: oled ? Border(bottom: BorderSide(color: outline.withValues(alpha: 0.6))) : null,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: oled ? Colors.black : scheme.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      indicatorColor: scheme.primaryContainer,
      elevation: 0,
      height: 72,
    ),
    navigationRailTheme: NavigationRailThemeData(
      backgroundColor: oled ? Colors.black : scheme.surfaceContainerLow,
      indicatorColor: scheme.primaryContainer,
      minWidth: 80,
      minExtendedWidth: 232,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: oled ? Colors.black : scheme.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      shadowColor: shadow,
      elevation: oled ? 0 : 6,
      shape: RoundedRectangleBorder(borderRadius: const BorderRadius.vertical(top: Radius.circular(28)), side: edge),
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640), // tablets: no edge-to-edge sheets
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: oled ? Colors.black : scheme.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: const BorderRadius.all(Radius.circular(24)), side: edge),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: oled ? Colors.black : scheme.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: const BorderRadius.all(Radius.circular(14)), side: edge),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: scheme.tertiaryContainer,
      foregroundColor: scheme.onTertiaryContainer,
      elevation: oled ? 0 : 3,
      shape: oled ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: edge) : null,
    ),
    filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(shape: round14, minimumSize: const Size(64, 48))),
    outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(shape: round14, minimumSize: const Size(64, 48))),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(shape: round14)),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    listTileTheme: ListTileThemeData(shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
    dividerTheme: DividerThemeData(color: outline.withValues(alpha: oled ? 0.7 : 1), space: 1),
    chipTheme: ChipThemeData(
      shape: const StadiumBorder(),
      side: BorderSide(color: outline),
      selectedColor: scheme.secondaryContainer,
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: scheme.primary,
      linearTrackColor: scheme.surfaceContainerHighest,
    ),
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.android: PredictiveBackPageTransitionsBuilder(),
    }),
  );
}

ColorScheme _light() => ColorScheme.fromSeed(
      seedColor: kTeal,
      primary: kTeal,
      tertiary: const Color(0xFF9A5B13),
      onTertiary: Colors.white,
      tertiaryContainer: kAmber,
      onTertiaryContainer: kAmberInk,
      surface: const Color(0xFFFAF8F4),
      onSurface: const Color(0xFF1C1B19),
      onSurfaceVariant: const Color(0xFF4E4A43),
      surfaceContainerLowest: Colors.white,
      surfaceContainerLow: const Color(0xFFF3F0EA),
      surfaceContainer: const Color(0xFFEDE9E2),
      surfaceContainerHigh: const Color(0xFFE6E1D8),
      surfaceContainerHighest: const Color(0xFFDFD9CE),
      outline: const Color(0xFF7C776F),
      outlineVariant: const Color(0xFFD4CEC4),
    );

ColorScheme _dark() => ColorScheme.fromSeed(
      seedColor: kTeal,
      brightness: Brightness.dark,
      primary: kTealDark,
      onPrimary: const Color(0xFF00363A),
      primaryContainer: const Color(0xFF1C4A4E),
      onPrimaryContainer: const Color(0xFFBFEDE8),
      tertiary: kAmber,
      onTertiary: kAmberInk,
      tertiaryContainer: kAmber,
      onTertiaryContainer: kAmberInk,
      surface: const Color(0xFF0E1416),
      onSurface: const Color(0xFFE8E4DC),
      onSurfaceVariant: const Color(0xFFA7B0AE),
      surfaceContainerLowest: const Color(0xFF0A0F11),
      surfaceContainerLow: const Color(0xFF141C1E),
      surfaceContainer: const Color(0xFF1A2326),
      surfaceContainerHigh: const Color(0xFF212B2E),
      surfaceContainerHighest: const Color(0xFF283336),
      outline: const Color(0xFF6E7977),
      outlineVariant: const Color(0xFF2B3639),
    );

/// The app's whole theme (cards, chips, sheets...) built on another scheme,
/// such as one taken from a book cover.
ThemeData themeFrom(ColorScheme s, {bool oled = false}) => _base(s, oled: oled);

ThemeData lightTheme() => _base(_light());

ThemeData darkTheme() => _base(_dark());

ThemeData sepiaTheme() => _base(ColorScheme.fromSeed(
      seedColor: const Color(0xFF8A6A3A),
      tertiary: const Color(0xFF8A4F12),
      onTertiary: Colors.white,
      tertiaryContainer: kAmber,
      onTertiaryContainer: kAmberInk,
    ).copyWith(
      surface: const Color(0xFFF4ECD8),
      onSurface: const Color(0xFF433422),
      surfaceContainerLowest: const Color(0xFFFAF4E6),
      surfaceContainerLow: const Color(0xFFF1E7D0),
      surfaceContainer: const Color(0xFFECE1C8),
      surfaceContainerHigh: const Color(0xFFE6DABF),
      surfaceContainerHighest: const Color(0xFFE0D3B6),
    ));

/// "Pitch Black (OLED)": every surface is #000000 so the panel's pixels are
/// off. Text is a warm off-white (#E6E2DA, about 16:1 on black) instead of
/// #FFFFFF, which keeps contrast high while cutting glare and the halo that
/// pure white text produces on OLED at low brightness. Structure comes from
/// 1px outlines, not from grey container fills. Teal and amber stay.
ThemeData blackTheme() => _base(oledScheme(_dark()), oled: true);

/// Any dark scheme (the app's, or one made from a book cover) on #000.
ColorScheme oledScheme(ColorScheme s) => s.copyWith(
      surface: Colors.black,
      onSurface: const Color(0xFFE6E2DA),
      onSurfaceVariant: const Color(0xFFB9B4AC),
      surfaceDim: Colors.black,
      surfaceBright: const Color(0xFF161616),
      surfaceContainerLowest: Colors.black,
      surfaceContainerLow: Colors.black,
      surfaceContainer: Colors.black,
      surfaceContainerHigh: const Color(0xFF0B0B0B),
      surfaceContainerHighest: const Color(0xFF141414),
      outline: const Color(0xFF5E5A55),
      outlineVariant: const Color(0xFF2E2C29),
      surfaceTint: Colors.transparent,
      shadow: Colors.transparent,
    );

/// True for the Pitch Black theme (its ground is pure black).
bool isOled(ThemeData t) => t.colorScheme.surface == Colors.black;

/// (light theme, dark theme, mode) for MaterialApp from the app theme setting.
(ThemeData, ThemeData, ThemeMode) themesFor(String setting) => switch (setting) {
      'light' => (lightTheme(), darkTheme(), ThemeMode.light),
      'sepia' => (sepiaTheme(), darkTheme(), ThemeMode.light),
      'dark' => (lightTheme(), darkTheme(), ThemeMode.dark),
      'black' => (lightTheme(), blackTheme(), ThemeMode.dark),
      _ => (lightTheme(), darkTheme(), ThemeMode.system),
    };

/// Window-size classes used across the app (Material 3 breakpoints).
enum WindowClass {
  compact, // phones: bottom navigation bar
  medium, // >= 600dp: small tablets, foldables, phones in landscape: rail
  expanded; // >= 900dp: tablets: extended rail, two-pane layouts

  static WindowClass of(double width) => width >= 900
      ? WindowClass.expanded
      : width >= 600
          ? WindowClass.medium
          : WindowClass.compact;
}
