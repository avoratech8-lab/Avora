import 'package:flutter/material.dart';

/// Avora's look: the logo's blue and navy with an orange accent, Manrope type, soft rounded surfaces.
abstract final class Brand {
  static const blue = Color(0xFF0A58DD);
  static const navy = Color(0xFF071A52);
  static const sky = Color(0xFF7CB8FF);
  static const orange = Color(0xFFFF8A1F);

  /// Orange light enough for text on the blue gradient.
  static const peach = Color(0xFFFFB566);

  /// A soft orange for highlight cards with navy text. Solid, so it reads the same in dark mode.
  static const cream = Color(0xFFFFDDBA);

  static const danger = Color(0xFFD64545);
  static const warning = Color(0xFFE8A317);

  /// One accent per service, so the grids read at a glance. Each is dark
  /// enough for an icon on its own 12% tint.
  static const serviceColors = <String, Color>{
    'avora': blue,
    'bank': Color(0xFF0F766E),
    'airtime': Color(0xFFD97706),
    'data': Color(0xFF7C3AED),
    'electricity': Color(0xFFEA580C),
    'tv': Color(0xFFDB2777),
    'internet': Color(0xFF0891B2),
    'education': Color(0xFF4F46E5),
    'betting': Color(0xFFD64545),
    'water': Color(0xFF0284C7),
    'transport': Color(0xFF65A30D),
    'government': Color(0xFF475569),
    'insurance': Color(0xFF9333EA),
    'bulk-airtime': Color(0xFFD97706),
    'circles': Color(0xFF0F766E),
    'earnings': Color(0xFFEA580C),
    'invite': Color(0xFFDB2777),
  };

  static Color service(String id) => serviceColors[id] ?? blue;

  static const cardGradient = LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF1C7BF2), blue, navy],
  );
}

/// Manrope is a variable font, so each weight is set on the wght axis too.
TextStyle _w(double size, double weight, {double? height, double spacing = 0}) => TextStyle(
  fontFamily: 'Manrope',
  // Manrope has no naira sign; Roboto (Android's system font) does.
  fontFamilyFallback: const ['Roboto'],
  fontSize: size,
  height: height,
  letterSpacing: spacing,
  fontWeight: FontWeight.values[((weight ~/ 100) - 1).clamp(0, 8)],
  fontVariations: [FontVariation.weight(weight)],
);

ThemeData buildTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final scheme = ColorScheme.fromSeed(
    seedColor: Brand.blue,
    brightness: brightness,
    primary: dark ? Brand.sky : Brand.blue,
    onPrimary: dark ? Brand.navy : Colors.white,
    error: Brand.danger,
    surface: dark ? const Color(0xFF0E1420) : Colors.white,
  );
  final background = dark ? const Color(0xFF070B14) : const Color(0xFFF4F6FA);
  final textTheme = TextTheme(
    displaySmall: _w(36, 800, spacing: -1),
    headlineMedium: _w(28, 800, spacing: -0.5),
    headlineSmall: _w(24, 800, spacing: -0.5),
    titleLarge: _w(20, 700),
    titleMedium: _w(16, 700),
    titleSmall: _w(14, 700),
    bodyLarge: _w(16, 500, height: 1.45),
    bodyMedium: _w(14, 500, height: 1.45),
    bodySmall: _w(12.5, 500, height: 1.4),
    labelLarge: _w(15, 700),
    labelMedium: _w(13, 600),
    labelSmall: _w(11, 600, spacing: 0.3),
  ).apply(bodyColor: scheme.onSurface, displayColor: scheme.onSurface);

  final radius = BorderRadius.circular(16);
  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    fontFamily: 'Manrope',
    textTheme: textTheme,
    scaffoldBackgroundColor: background,
    appBarTheme: AppBarTheme(
      backgroundColor: background,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      centerTitle: true,
      titleTextStyle: textTheme.titleMedium,
    ),
    cardTheme: CardThemeData(
      color: scheme.surface,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size.fromHeight(56),
        shape: RoundedRectangleBorder(borderRadius: radius),
        textStyle: textTheme.labelLarge,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size.fromHeight(56),
        shape: RoundedRectangleBorder(borderRadius: radius),
        side: BorderSide(color: scheme.outlineVariant),
        textStyle: textTheme.labelLarge,
      ),
    ),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(textStyle: textTheme.labelLarge)),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: dark ? const Color(0xFF161E2E) : const Color(0xFFEFF2F7),
      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
      border: OutlineInputBorder(borderRadius: radius, borderSide: BorderSide.none),
      enabledBorder: OutlineInputBorder(borderRadius: radius, borderSide: BorderSide.none),
      focusedBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: scheme.primary, width: 1.5),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: const BorderSide(color: Brand.danger),
      ),
      focusedErrorBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: const BorderSide(color: Brand.danger, width: 1.5),
      ),
      labelStyle: textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
      hintStyle: textTheme.bodyLarge?.copyWith(color: scheme.onSurfaceVariant.withValues(alpha: 0.6)),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      indicatorColor: scheme.primary.withValues(alpha: 0.12),
      height: 68,
      labelTextStyle: WidgetStatePropertyAll(textTheme.labelSmall),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: scheme.surface,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    dividerTheme: DividerThemeData(color: scheme.outlineVariant.withValues(alpha: 0.5), space: 1),
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      side: BorderSide.none,
      labelStyle: textTheme.labelMedium,
    ),
  );
}
