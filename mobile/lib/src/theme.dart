import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'line_icon.dart';

abstract final class AppColors {
  static const paper = Color(0xFFF7F6F2);
  static const surface = Color(0xFFFFFEFA);
  static const ink = Color(0xFF252E29);
  static const muted = Color(0xFF777C73);
  static const line = Color(0xFFE3E5DB);
  static const olive = Color(0xFF61764E);
  static const deep = Color(0xFF455C37);
  static const sage = Color(0xFFEDF0E7);
  static const amber = Color(0xFFA77731);

  /// Connected: a host this phone reaches, or an agent that is running.
  static const live = Color(0xFF3F9A55);
}

/// A time of day on the phone's own clock, of 12 or 24 hours.
String clockTime(BuildContext context, DateTime time) =>
    MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(time.toLocal()),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );

/// Without these Android draws a grey bar above the app and a black one below.
/// The app itself shows behind the top one, so it dims under a sheet.
final astationSystemBars = SystemUiOverlayStyle.dark.copyWith(
  statusBarColor: Colors.transparent,
  systemNavigationBarColor: AppColors.surface,
  systemNavigationBarIconBrightness: Brightness.dark,
);

ThemeData astationTheme() => ThemeData(
  useMaterial3: true,
  fontFamily: 'PlexSans',
  scaffoldBackgroundColor: AppColors.paper,
  colorScheme: ColorScheme.fromSeed(
    seedColor: AppColors.deep,
    surface: AppColors.surface,
    brightness: Brightness.light,
  ),
  dividerColor: AppColors.line,
  textTheme: ThemeData.light().textTheme.apply(
    fontFamily: 'PlexSans',
    bodyColor: AppColors.ink,
    displayColor: AppColors.ink,
  ),
  appBarTheme: const AppBarTheme(
    backgroundColor: AppColors.paper,
    foregroundColor: AppColors.ink,
    elevation: 0,
    scrolledUnderElevation: 0,
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      backgroundColor: AppColors.deep,
      foregroundColor: AppColors.surface,
      minimumSize: const Size(44, 48),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
  ),
  outlinedButtonTheme: OutlinedButtonThemeData(
    style: OutlinedButton.styleFrom(
      foregroundColor: AppColors.deep,
      minimumSize: const Size(44, 44),
      side: const BorderSide(color: AppColors.line),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
  ),
  inputDecorationTheme: InputDecorationTheme(
    filled: true,
    fillColor: AppColors.surface,
    // A hint isn't taken for what is typed.
    hintStyle: const TextStyle(color: AppColors.muted),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: const BorderSide(color: AppColors.line),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: const BorderSide(color: AppColors.line),
    ),
  ),
  navigationBarTheme: const NavigationBarThemeData(
    height: 72,
    backgroundColor: AppColors.surface,
    indicatorColor: AppColors.sage,
    labelTextStyle: WidgetStatePropertyAll(
      TextStyle(fontSize: 11, fontFamily: 'PlexSans'),
    ),
  ),
  bottomSheetTheme: const BottomSheetThemeData(
    backgroundColor: AppColors.surface,
    showDragHandle: true,
    constraints: BoxConstraints(maxWidth: 560),
  ),
);

/// The "a" tile and "station" read together as astation.
class AstationBrand extends StatelessWidget {
  const AstationBrand({super.key});
  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Astation',
    excludeSemantics: true,
    child: FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 31,
            height: 31,
            decoration: BoxDecoration(
              color: AppColors.ink,
              borderRadius: BorderRadius.circular(9),
            ),
            alignment: Alignment.center,
            child: const Text(
              'a',
              style: TextStyle(
                fontFamily: 'PlexSerif',
                height: 1,
                fontSize: 32,
                color: AppColors.surface,
              ),
            ),
          ),
          const SizedBox(width: 3),
          const Text(
            'station',
            style: TextStyle(
              fontWeight: FontWeight.w600,
              fontSize: 22,
              letterSpacing: -.8,
            ),
          ),
        ],
      ),
    ),
  );
}

/// The top of a sheet over the chat.
class SheetHeader extends StatelessWidget {
  const SheetHeader({
    super.key,
    required this.title,
    this.hint,
    required this.onClose,
    this.shrinks = false,
  });
  final String title;
  final String? hint;
  final VoidCallback onClose;

  /// What it is about goes on small.
  final bool shrinks;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (hint case final hint?) ...[
                const SizedBox(height: 2),
                Text(
                  hint,
                  style: const TextStyle(
                    fontSize: 12.5,
                    color: AppColors.muted,
                  ),
                ),
              ],
            ],
          ),
        ),
        IconButton(
          tooltip: shrinks ? 'Make it small' : 'Close',
          onPressed: onClose,
          icon: shrinks
              ? const CustomPaint(
                  size: Size.square(20),
                  painter: LineIcon(LineIcon.small),
                )
              : const Icon(Icons.close_rounded, size: 20),
        ),
      ],
    ),
  );
}

class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key, this.trailing});
  final String text;
  final Widget? trailing;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 24, bottom: 12),
    child: Row(
      children: [
        // Its own width, so the line gets all the rest.
        ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: MediaQuery.sizeOf(context).width * .6,
          ),
          child: Text(
            text.toUpperCase(),
            style: const TextStyle(
              fontFamily: 'PlexMono',
              fontSize: 10,
              letterSpacing: 1,
              color: AppColors.muted,
            ),
          ),
        ),
        const SizedBox(width: 12),
        const Expanded(child: Divider()),
        if (trailing != null) ...[const SizedBox(width: 8), trailing!],
      ],
    ),
  );
}

class QuietCard extends StatelessWidget {
  const QuietCard({
    super.key,
    required this.child,
    this.color = AppColors.surface,
    this.padding = const EdgeInsets.all(16),
  });
  final Widget child;
  final Color color;
  final EdgeInsets padding;
  @override
  Widget build(BuildContext context) => Container(
    padding: padding,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: AppColors.line),
    ),
    child: child,
  );
}
