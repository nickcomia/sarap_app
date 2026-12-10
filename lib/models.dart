import 'dart:math';

enum HealthGoal { lose, maintain, gain }

extension HealthGoalLabel on HealthGoal {
  String get label {
    switch (this) {
      case HealthGoal.lose:
        return 'Lose weight';
      case HealthGoal.maintain:
        return 'Maintain weight';
      case HealthGoal.gain:
        return 'Gain weight';
    }
  }
}

enum ActivityLevel { sedentary, light, moderate, active }

extension ActivityLevelData on ActivityLevel {
  String get label {
    switch (this) {
      case ActivityLevel.sedentary:
        return 'Sedentary';
      case ActivityLevel.light:
        return 'Light';
      case ActivityLevel.moderate:
        return 'Moderate';
      case ActivityLevel.active:
        return 'Active';
    }
  }

  // Standard activity multipliers used to convert BMR into daily energy
  // expenditure (TDEE).
  double get multiplier {
    switch (this) {
      case ActivityLevel.sedentary:
        return 1.2;
      case ActivityLevel.light:
        return 1.375;
      case ActivityLevel.moderate:
        return 1.55;
      case ActivityLevel.active:
        return 1.725;
    }
  }
}

enum BiologicalSex { female, male, notSaid }

extension BiologicalSexLabel on BiologicalSex {
  String get label {
    switch (this) {
      case BiologicalSex.female:
        return 'Female';
      case BiologicalSex.male:
        return 'Male';
      case BiologicalSex.notSaid:
        return 'Prefer not to say';
    }
  }
}

/// Holds every preference collected across the 4-step onboarding flow
/// (Figures 9-12) plus the derived health metrics used throughout the app.
class UserProfile {
  String name;
  String email;

  // Step 1 — Food Preferences
  Set<String> establishmentTypes = {};
  Set<String> cuisines = {};
  Set<String> mealTypes = {};

  // Step 2 — Taste & Budget
  double spiciness = 1; // 0..4 (None..Very Spicy)
  double sweetness = 1; // 0..4 (None..Very Sweet)
  double maxBudget = 150; // PHP, 30..500+
  Set<String> dietaryRestrictions = {};

  // Step 3 — Health Profile
  int age = 21;
  double heightCm = 165;
  double weightKg = 60;
  BiologicalSex sex = BiologicalSex.notSaid;
  ActivityLevel activityLevel = ActivityLevel.moderate;
  HealthGoal healthGoal = HealthGoal.maintain;

  /// Target body weight for Lose/Gain goals, set by the user in onboarding.
  /// Null means "unset" — callers fall back to a generic estimate.
  double? goalWeightKg;

  /// What this user has chosen or logged before (not saved in the profile doc).
  final TasteHistory taste = TasteHistory();

  UserProfile({this.name = 'Juan Dela Cruz', this.email = ''});

  /// True only when age, height and weight are all within believable ranges.
  /// Used by AppState to decide whether a calorie target can be trusted.
  bool get hasValidHealthData =>
      age >= 10 && age <= 100 &&
      heightCm >= 100 && heightCm <= 250 &&
      weightKg >= 25 && weightKg <= 300;

  double get bmi {
    final heightM = heightCm / 100;
    if (heightM <= 0) return 0;
    return weightKg / (heightM * heightM);
  }

  /// WHO BMI classification standard (World Health Organization,
  /// international cutoffs: <18.5 Underweight, 18.5-24.9 Normal,
  /// 25-29.9 Overweight, ≥30 Obese).
  String get bmiCategory {
    final b = bmi;
    if (b < 18.5) return 'Underweight';
    if (b < 25) return 'Normal';
    if (b < 30) return 'Overweight';
    return 'Obese';
  }

  /// Mifflin-St Jeor equation, as referenced in the manuscript's glossary.
  double get bmr {
    final base = (10 * weightKg) + (6.25 * heightCm) - (5 * age);
    switch (sex) {
      case BiologicalSex.male:
        return base + 5;
      case BiologicalSex.female:
        return base - 161;
      case BiologicalSex.notSaid:
        return base - 78; // neutral midpoint
    }
  }

  double get tdee => bmr * activityLevel.multiplier;

  /// Default horizon (in weeks) used to translate a total weight goal into
  /// a daily calorie adjustment, when the user hasn't picked their own pace.
  static const int _defaultGoalTimeframeWeeks = 12;

  /// 1 kg of body fat ≈ 7700 kcal — the standard conversion used to turn a
  /// weekly weight-change rate into a daily calorie deficit/surplus.
  static const double _kcalPerKg = 7700;

  /// Safe weekly rate bounds (kg/week), per standard nutrition guidance:
  /// up to ~0.75 kg/week for loss, ~0.5 kg/week for gain. Below the low end,
  /// we still apply a sensible minimum so the plan has *some* effect.
  static const double _minLossRateKgPerWeek = 0.25;
  static const double _maxLossRateKgPerWeek = 0.75;
  static const double _minGainRateKgPerWeek = 0.15;
  static const double _maxGainRateKgPerWeek = 0.5;

  /// The weight actually being targeted. Falls back to a generic ±5kg
  /// guess if the user picked Lose/Gain but hasn't entered a goal weight
  /// yet, so the app still behaves sensibly before that field is filled.
  double get _effectiveGoalWeightKg {
    if (goalWeightKg != null) return goalWeightKg!;
    switch (healthGoal) {
      case HealthGoal.lose:
        return weightKg - 5;
      case HealthGoal.gain:
        return weightKg + 5;
      case HealthGoal.maintain:
        return weightKg;
    }
  }

  int get calorieDeficitOrSurplus {
    switch (healthGoal) {
      case HealthGoal.maintain:
        return 0;
      case HealthGoal.lose:
        final totalLossKg = (weightKg - _effectiveGoalWeightKg).clamp(0, 999);
        if (totalLossKg <= 0) return -500; // goal weight isn't actually lower — fall back
        var ratePerWeek = totalLossKg / _defaultGoalTimeframeWeeks;
        ratePerWeek = ratePerWeek.clamp(_minLossRateKgPerWeek, _maxLossRateKgPerWeek);
        final dailyDeficit = (ratePerWeek * _kcalPerKg) / 7;
        return -dailyDeficit.round();
      case HealthGoal.gain:
        final totalGainKg = (_effectiveGoalWeightKg - weightKg).clamp(0, 999);
        if (totalGainKg <= 0) return 300; // goal weight isn't actually higher — fall back
        var ratePerWeek = totalGainKg / _defaultGoalTimeframeWeeks;
        ratePerWeek = ratePerWeek.clamp(_minGainRateKgPerWeek, _maxGainRateKgPerWeek);
        final dailySurplus = (ratePerWeek * _kcalPerKg) / 7;
        return dailySurplus.round();
    }
  }

  int get dailyCalorieTarget => (tdee + calorieDeficitOrSurplus).round();

  /// Estimated weeks to reach the goal weight at the calculated safe rate —
  /// useful to show the user a realistic timeframe instead of just a number.
  int? get estimatedWeeksToGoal {
    if (healthGoal == HealthGoal.maintain || goalWeightKg == null) return null;
    final diffKg = (weightKg - goalWeightKg!).abs();
    if (diffKg <= 0) return 0;
    final dailyAdjustment = calorieDeficitOrSurplus.abs();
    if (dailyAdjustment == 0) return null;
    final weeklyKgChange = (dailyAdjustment * 7) / _kcalPerKg;
    return (diffKg / weeklyKgChange).ceil();
  }

  double get goalBmi {
    final heightM = heightCm / 100;
    if (heightM <= 0) return 22.0;
    final target = healthGoal == HealthGoal.maintain ? weightKg : _effectiveGoalWeightKg;
    final rawBmi = target / (heightM * heightM);
    return max(18.5, min(24.9, rawBmi));
  }
}

/// One opening period of a day, as 24-hour "HH:mm" text.
/// A closing time earlier than the opening time means it closes after
/// midnight. A closing time of "00:00" means the end of the day.
class TimeRange {
  final String opens;
  final String closes;
  const TimeRange(this.opens, this.closes);

  @override
  bool operator ==(Object other) =>
      other is TimeRange && other.opens == opens && other.closes == closes;

  @override
  int get hashCode => Object.hash(opens, closes);
}

enum DayStatus { open, closed, open24 }

/// The hours of one weekday: closed, open 24 hours, or one or more periods.
class DayHours {
  final DayStatus status;

  /// Only used when [status] is [DayStatus.open]. Sorted by opening time.
  final List<TimeRange> periods;

  const DayHours._(this.status, this.periods);
  const DayHours.closed()
      : status = DayStatus.closed,
        periods = const [];
  const DayHours.open24()
      : status = DayStatus.open24,
        periods = const [];

  factory DayHours.open(List<TimeRange> periods) {
    final sorted = [...periods]..sort((a, b) =>
        (Restaurant._minutesOf(a.opens) ?? 0)
            .compareTo(Restaurant._minutesOf(b.opens) ?? 0));
    return DayHours._(DayStatus.open, List.unmodifiable(sorted));
  }

  /// Older single-period form. The same opening and closing time meant
  /// "open all day".
  factory DayHours(String opens, String closes) => opens == closes
      ? const DayHours.open24()
      : DayHours.open([TimeRange(opens, closes)]);

  /// First period (kept so older code that read one opens/closes still works).
  String get opens => periods.isEmpty ? '00:00' : periods.first.opens;
  String get closes => periods.isEmpty ? '00:00' : periods.first.closes;

  @override
  bool operator ==(Object other) {
    if (other is! DayHours ||
        other.status != status ||
        other.periods.length != periods.length) {
      return false;
    }
    for (var i = 0; i < periods.length; i++) {
      if (periods[i] != other.periods[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(status, Object.hashAll(periods));
}

class Restaurant {
  final String id;
  final String name;

  /// One or more establishment types separated by commas, for example
  /// "Café", "Fast food", or "Restaurant, Bar".
  final String type;

  /// The main cuisine, for example "Filipino".
  final String cuisine;

  /// Extra cuisines this place also serves, for example ["Silog meals",
  /// "Comfort food"]. Empty for older records. Use [allCuisines] to get the
  /// main cuisine and the extra ones together.
  final List<String> cuisines;
  double distanceKm; // live-updated from GPS once location is available
  int matchPercent; // computed live by MatchingEngine against the user's profile

  /// Calories of this restaurant's usable menu dishes. Filled in by
  /// AppState once the menus are loaded; empty means "no menu data yet".
  /// Used by MatchingEngine to judge how well the restaurant fits the
  /// user's health goal.
  List<int> menuCalories = [];

  /// Price level ₱, ₱₱ or ₱₱₱. Worked out from [priceMin] and [priceMax]
  /// whenever the administrator enters them.
  final String priceRange;

  /// Lowest and highest dish price in pesos, entered by the administrator.
  final double? priceMin;
  final double? priceMax;
  final double rating;
  final String address;
  final String description;
  final List<String> tags;
  final int accentColorValue; // fallback color swatch used until a real photo exists
  final double latitude;
  final double longitude;
  final String? imageUrl; // real cover photo, uploaded via the admin screen

  /// Opening and closing time as 24-hour "HH:mm" text (for example "08:00"),
  /// entered by the administrator. Null means the hours are not known yet.
  /// A closing time earlier than the opening time means it closes after
  /// midnight (for example 17:00 to 01:00).
  final String? opensAt;
  final String? closesAt;

  /// Days the restaurant is closed, as DateTime weekday numbers
  /// (1 = Monday ... 7 = Sunday).
  final List<int> closedDays;

  /// Hours for each weekday (1 = Monday ... 7 = Sunday). A day may be closed,
  /// open 24 hours, or have several opening periods (see [DayHours]). A day
  /// that is not in the map is closed. Null means the restaurant still uses
  /// the older single [opensAt]/[closesAt]/[closedDays] hours.
  final Map<int, DayHours>? dayHours;
  bool isSaved;

  Restaurant({
    required this.id,
    required this.name,
    required this.type,
    required this.cuisine,
    this.cuisines = const [],
    required this.distanceKm,
    required this.matchPercent,
    required this.priceRange,
    this.priceMin,
    this.priceMax,
    required this.rating,
    required this.address,
    required this.description,
    required this.tags,
    required this.accentColorValue,
    this.latitude = 14.0863, // defaults to roughly Tanauan City center
    this.longitude = 121.1497,
    this.imageUrl,
    this.opensAt,
    this.closesAt,
    this.closedDays = const [],
    this.dayHours,
    this.isSaved = false,
  });

  /// The main [cuisine] first, then any extra [cuisines], without duplicates
  /// (compared ignoring capital letters).
  List<String> get allCuisines {
    final seen = <String>{};
    return [
      if (cuisine.trim().isNotEmpty) cuisine.trim(),
      ...cuisines.map((c) => c.trim()),
    ].where((c) => c.isNotEmpty && seen.add(c.toLowerCase())).toList();
  }

  /// True when a usable lowest and highest price are stored.
  bool get hasPriceRange =>
      priceMin != null && priceMax != null && priceMin! > 0 && priceMax! >= priceMin!;

  /// A middle price that one expensive dish cannot pull up
  /// (the geometric mean of the lowest and highest price).
  double? get typicalPrice => hasPriceRange ? sqrt(priceMin! * priceMax!) : null;

  // --- Opening hours --------------------------------------------------------

  /// Minutes after midnight for an "HH:mm" text, or null if it is not valid.
  static int? _minutesOf(String? t) {
    if (t == null) return null;
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(t.trim());
    if (m == null) return null;
    final h = int.parse(m.group(1)!);
    final min = int.parse(m.group(2)!);
    if (h > 23 || min > 59) return null;
    return h * 60 + min;
  }

  /// The hours of every open weekday. Uses [dayHours] when present, otherwise
  /// turns the older single hours into the same hours on every day that is
  /// not closed. Empty means the hours are not known.
  Map<int, DayHours> get weekSchedule {
    final per = dayHours;
    if (per != null && per.isNotEmpty) return per;
    final o = opensAt;
    final c = closesAt;
    if (_minutesOf(o) == null || _minutesOf(c) == null) return const {};
    return {
      for (var d = 1; d <= 7; d++)
        if (!closedDays.contains(d)) d: DayHours(o!, c!)
    };
  }

  /// True when opening hours are stored.
  bool get hasHours => _hasOpenDay;

  /// Whether the restaurant is open at [now]: true or false when the hours
  /// are known, null when they are not. A closing time earlier than the
  /// opening time means it closes after midnight, and that late part still
  /// belongs to the day it opened on.
  bool? isOpenAt(DateTime now) {
    if (!_hasOpenDay) return null;
    final t = (now.weekday - 1) * 1440 + now.hour * 60 + now.minute;
    for (final s in _openStretches()) {
      if (t >= s[0] && t < s[1]) return true;
    }
    return false;
  }

  /// The current time in the Philippines (UTC+8), as a DateTime whose
  /// weekday, hour and minute are Philippine local time. Restaurant hours
  /// are Philippine hours, so a diner with a different device time zone
  /// still gets the right answer.
  static DateTime philippineNow() =>
      DateTime.now().toUtc().add(const Duration(hours: 8));

  /// Open right now (Philippine time)? Null when the hours are not known.
  bool? get isOpenNow => isOpenAt(philippineNow());

  /// "Closes at 5:00 PM", "Reopens at 1:00 PM" or "Opens tomorrow at
  /// 8:00 AM" for the current moment. Null when unknown or always open.
  String? get statusDetailNow => statusDetail(philippineNow());

  /// Gaps between today's opening periods (Philippine time).
  List<String> get breaksToday => breaksOn(philippineNow().weekday);

  /// Every opening period of today (Philippine time), one text per period,
  /// for example ["8:00 AM – 12:00 PM", "1:00 PM – 8:00 PM"]. See [periodsOn].
  List<String> get periodsToday => periodsOn(philippineNow().weekday);

  /// The opening periods of [weekday] (1 = Monday ... 7 = Sunday), one text
  /// per period. Returns ["Open 24 hours"] for an all-day place,
  /// ["Closed"] for a closed day and ["Hours not available"] when the
  /// restaurant has no hours at all.
  List<String> periodsOn(int weekday) {
    if (!_hasOpenDay) return const ['Hours not available'];
    final h = weekSchedule[weekday];
    if (h == null || h.status == DayStatus.closed) return const ['Closed'];
    if (h.status == DayStatus.open24) return const ['Open 24 hours'];
    return [
      for (final p in h.periods)
        '${_clock(_minutesOf(p.opens) ?? 0)} – ${_clock(_minutesOf(p.closes) ?? 0)}'
    ];
  }

  static const int _weekMinutes = 7 * 1440;

  bool get _hasOpenDay =>
      weekSchedule.values.any((h) => h.status != DayStatus.closed);

  /// Every open stretch of the week as [start, end) minutes counted from
  /// Monday 00:00, with touching or overlapping stretches merged. Overnight
  /// periods run into the next day, and Sunday night runs into Monday (the
  /// week repeats, so copies a week before and after are included).
  List<List<int>> _openStretches() {
    final raw = <List<int>>[];
    weekSchedule.forEach((day, h) {
      final base = (day - 1) * 1440;
      if (h.status == DayStatus.open24) {
        raw.add([base, base + 1440]);
      } else if (h.status == DayStatus.open) {
        for (final p in h.periods) {
          final o = _minutesOf(p.opens) ?? 0;
          final c = _minutesOf(p.closes) ?? 0;
          if (o == c) {
            raw.add([base, base + 1440]); // older "open all day"
          } else {
            raw.add([base + o, base + (c > o ? c : c + 1440)]);
          }
        }
      }
    });
    if (raw.isEmpty) return const [];

    final all = <List<int>>[
      for (final s in raw)
        for (final k in const [-1, 0, 1])
          [s[0] + k * _weekMinutes, s[1] + k * _weekMinutes]
    ]..sort((a, b) => a[0].compareTo(b[0]));

    final merged = <List<int>>[all.first];
    for (final s in all.skip(1)) {
      if (s[0] <= merged.last[1]) {
        if (s[1] > merged.last[1]) merged.last[1] = s[1];
      } else {
        merged.add([s[0], s[1]]);
      }
    }
    return merged;
  }

  /// A short note about what happens next, for the moment [now]:
  /// "Closes at 5:00 PM", "Reopens at 1:00 PM" (a break between periods),
  /// "Opens at 8:00 AM", "Opens tomorrow at 8:00 AM" or "Opens Tue 8:00 AM".
  /// Null when the hours are unknown or the place never closes.
  String? statusDetail(DateTime now) {
    if (!_hasOpenDay) return null;
    const names = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final t = (now.weekday - 1) * 1440 + now.hour * 60 + now.minute;
    final dayStart = t - (t % 1440);
    final stretches = _openStretches();

    String clockOf(int abs) => _clock(((abs % _weekMinutes) + _weekMinutes) % 1440);
    String nameOf(int abs) =>
        names[(((abs % _weekMinutes) + _weekMinutes) % _weekMinutes) ~/ 1440];

    for (final s in stretches) {
      if (t >= s[0] && t < s[1]) {
        if (s[1] - s[0] >= _weekMinutes) return null; // open all the time
        final end = s[1];
        final soon = end <= dayStart + 1440 ||
            (end <= dayStart + 2880 && end - t <= 720);
        return soon
            ? 'Closes at ${clockOf(end)}'
            : 'Closes ${nameOf(end)} ${clockOf(end)}';
      }
    }

    // Closed now. It is a "break" only when one of TODAY's own opening
    // periods has already started: hours that merely ran past midnight from
    // yesterday do not count, so a bar that closed at 1:00 AM says
    // "Opens at 5:00 PM" at 3:00 AM, not "Reopens".
    final todays = weekSchedule[t ~/ 1440 + 1];
    final minuteOfDay = t % 1440;
    var openedToday = false;
    if (todays != null) {
      if (todays.status == DayStatus.open24) {
        openedToday = true;
      } else if (todays.status == DayStatus.open) {
        openedToday = todays.periods
            .any((p) => (_minutesOf(p.opens) ?? 0) <= minuteOfDay);
      }
    }

    for (final s in stretches) {
      if (s[0] > t) {
        final start = s[0];
        if (start < dayStart + 1440) {
          return openedToday
              ? 'Reopens at ${clockOf(start)}'
              : 'Opens at ${clockOf(start)}';
        }
        if (start < dayStart + 2880) return 'Opens tomorrow at ${clockOf(start)}';
        return 'Opens ${nameOf(start)} ${clockOf(start)}';
      }
    }
    return null;
  }

  /// Temporary closures between the opening periods of [weekday], for
  /// example ["12:00 PM – 1:00 PM"]. Empty when there are none.
  List<String> breaksOn(int weekday) {
    final h = weekSchedule[weekday];
    if (h == null || h.status != DayStatus.open) return const [];
    final spans = <List<int>>[];
    for (final p in h.periods) {
      final o = _minutesOf(p.opens);
      final c = _minutesOf(p.closes);
      if (o == null || c == null || o == c) return const [];
      spans.add([o, c > o ? c : c + 1440]);
    }
    if (spans.length < 2) return const [];
    spans.sort((a, b) => a[0].compareTo(b[0]));
    final out = <String>[];
    // Track the latest end so a long period that contains a shorter one
    // never produces a false gap.
    var latestEnd = spans.first[1];
    for (var i = 1; i < spans.length; i++) {
      if (spans[i][0] > latestEnd) {
        out.add('${_clock(latestEnd)} – ${_clock(spans[i][0])}');
      }
      if (spans[i][1] > latestEnd) latestEnd = spans[i][1];
    }
    return out;
  }

  static String _clock(int minutes) {
    final h24 = (minutes ~/ 60) % 24;
    final m = minutes % 60;
    final h12 = h24 % 12 == 0 ? 12 : h24 % 12;
    final suffix = h24 >= 12 ? 'PM' : 'AM';
    return '$h12:${m.toString().padLeft(2, '0')} $suffix';
  }

  /// Text for a week of hours. Same hours every open day:
  /// "8:00 AM – 9:00 PM · Closed Sat". Different hours: one line per group
  /// of days, for example "Mon–Thu: 10:00 AM – 8:00 PM". A day with several
  /// periods lists them separated by commas.
  static String scheduleLabel(Map<int, DayHours> all) {
    final sched = {
      for (final e in all.entries)
        if (e.value.status != DayStatus.closed) e.key: e.value
    };
    if (sched.isEmpty) return 'Hours not available';
    const names = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

    String range(DayHours h) {
      if (h.status == DayStatus.open24) return 'Open 24 hours';
      return h.periods
          .map((p) =>
              '${_clock(_minutesOf(p.opens) ?? 0)} – ${_clock(_minutesOf(p.closes) ?? 0)}')
          .join(', ');
    }

    String span(int a, int b) =>
        a == b ? names[a - 1] : '${names[a - 1]}–${names[b - 1]}';

    final distinct = sched.values.toSet();
    if (distinct.length == 1) {
      final closed = [
        for (var d = 1; d <= 7; d++)
          if (!sched.containsKey(d)) names[d - 1]
      ];
      final r = range(distinct.first);
      return closed.isEmpty ? r : '$r · Closed ${closed.join(', ')}';
    }

    final lines = <String>[];
    var start = 1;
    while (start <= 7) {
      final h = sched[start];
      var end = start;
      while (end < 7 && sched[end + 1] == h) {
        end++;
      }
      lines.add('${span(start, end)}: ${h == null ? 'Closed' : range(h)}');
      start = end + 1;
    }
    return lines.join('\n');
  }

  /// Checks a week of hours. Returns weekday (1..7) -> message for every
  /// day with a problem; an empty map means the week is valid.
  /// Checks: missing or equal times, duplicate periods, overlapping periods
  /// (overnight periods included), and overnight hours that run into the
  /// next day's own periods. Messages name the times involved, because the
  /// periods of a day are sorted by opening time when they are stored.
  static Map<int, String> validateWeek(Map<int, DayHours> week) {
    const names = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final errors = <int, String>{};
    final spill = <int, int>{}; // weekday -> minutes it runs into the next day

    for (final e in week.entries) {
      final d = e.key;
      final h = e.value;
      if (h.status != DayStatus.open) continue;
      if (h.periods.isEmpty) {
        errors[d] = 'Add at least one opening period, or set the day to Closed.';
        continue;
      }

      // Each span: [start, end, originalOpen, originalClose] where end may
      // be past 1440 for an overnight period.
      final spans = <List<int>>[];
      final seen = <TimeRange>{};
      String? err;
      for (final p in h.periods) {
        final o = _minutesOf(p.opens);
        final c = _minutesOf(p.closes);
        if (o == null || c == null) {
          err = 'Enter every time like 08:00.';
          break;
        }
        if (o == c) {
          err = 'Opening and closing time are both ${_clock(o)}. '
              'Use Open 24 Hours if the place never closes.';
          break;
        }
        if (!seen.add(p)) {
          err = 'Duplicate period ${_clock(o)} – ${_clock(c)}. Remove one of them.';
          break;
        }
        spans.add([o, c > o ? c : c + 1440, o, c]);
      }

      if (err == null) {
        spans.sort((a, b) => a[0].compareTo(b[0]));
        for (var i = 1; i < spans.length; i++) {
          if (spans[i][0] < spans[i - 1][1]) {
            err = 'Overlap: ${_clock(spans[i - 1][2])} – ${_clock(spans[i - 1][3])} '
                'and ${_clock(spans[i][2])} – ${_clock(spans[i][3])}. '
                'Change or remove one of them.';
            break;
          }
        }
      }

      if (err != null) {
        errors[d] = err;
      } else {
        final over = spans.map((s) => s[1] - 1440).fold<int>(0, (a, b) => a > b ? a : b);
        if (over > 0) spill[d] = over;
      }
    }

    // Overnight hours must not run into the next day's own hours.
    spill.forEach((d, minutes) {
      final next = d == 7 ? 1 : d + 1;
      final nh = week[next];
      if (nh == null || nh.status == DayStatus.closed) return;
      var clash = nh.status == DayStatus.open24;
      if (nh.status == DayStatus.open) {
        for (final p in nh.periods) {
          final o = _minutesOf(p.opens);
          if (o != null && o < minutes) clash = true;
        }
      }
      if (clash) {
        errors.putIfAbsent(
            next,
            () => 'Overlaps with ${names[d - 1]} hours that run past midnight '
                'until ${_clock(minutes)}.');
      }
    });
    return errors;
  }

  String get hoursLabel => scheduleLabel(weekSchedule);

  /// "₱200 – ₱1,240" when a range is known, otherwise the ₱ level.
  String get priceLabel {
    if (!hasPriceRange) return priceRange;
    if (priceMin == priceMax) return _peso(priceMin!);
    return '${_peso(priceMin!)} – ${_peso(priceMax!)}';
  }

  /// Each establishment type of this restaurant, e.g. ['Restaurant', 'Bar'].
  List<String> get types =>
      type.split(',').map((t) => t.trim()).where((t) => t.isNotEmpty).toList();

  static String _peso(double v) {
    final digits = v.round().toString();
    final withCommas = digits.replaceAllMapped(
        RegExp(r'\B(?=(\d{3})+(?!\d))'), (m) => ',');
    return '₱$withCommas';
  }

  /// Price level from the typical price. The cut-offs match the budget
  /// slider: up to ₱100, up to ₱250, and above.
  static String priceTierFor(double min, double max) {
    final typical = sqrt(min * max);
    if (typical <= 100) return '₱';
    if (typical <= 250) return '₱₱';
    return '₱₱₱';
  }
}

/// A single dish/product on a restaurant's menu — added via the in-app
/// admin screen, including a real photo taken on-site.
class MenuItem {
  final String id;
  final String restaurantId;
  final String name;
  final double price;

  /// Estimated calories for ONE serving of this dish, as entered by the
  /// administrator. [servingSize] says what that serving is.
  final int calories;
  final List<String> mealTypes; // e.g. ['Breakfast', 'Lunch']
  final List<String> dietaryTags; // e.g. ['No pork', 'Halal']

  /// What one serving is, for example "1 slice", "16 oz cup" or
  /// "1 plate (about 250 g)". Null means the administrator has not said.
  final String? servingSize;
  final String? imageUrl;

  MenuItem({
    required this.id,
    required this.restaurantId,
    required this.name,
    required this.price,
    required this.calories,
    required this.mealTypes,
    required this.dietaryTags,
    this.servingSize,
    this.imageUrl,
  });
}

enum MealSlot { breakfast, lunch, merienda, dinner }

extension MealSlotLabel on MealSlot {
  String get label {
    switch (this) {
      case MealSlot.breakfast:
        return 'Breakfast';
      case MealSlot.lunch:
        return 'Lunch';
      case MealSlot.merienda:
        return 'Merienda';
      case MealSlot.dinner:
        return 'Dinner';
    }
  }
}

class MealEntry {
  final MealSlot slot;
  String? dishName;
  String? restaurantName;
  int? calories;

  /// What one serving is, e.g. "1 slice" or "16 oz cup". Null when unknown
  /// (manual logs, plans saved before this field existed).
  String? servingSize;

  /// True once the diner marks this planned meal as eaten.
  bool eaten;

  bool get isFilled => dishName != null;

  MealEntry({
    required this.slot,
    this.dishName,
    this.restaurantName,
    this.calories,
    this.servingSize,
    this.eaten = false,
  });
}

class DayPlan {
  final String dayLabel; // Mon, Tue, ... (the weekday of [date])
  final List<MealEntry> meals;

  /// The calendar date of this day. A plan covers 7 days in a row starting
  /// from the day it was made. Null only for plans saved by older versions.
  final DateTime? date;
  DayPlan({required this.dayLabel, required this.meals, this.date});

  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
  ];

  /// "2026-11-26", or '' when there is no date.
  String get dateKey {
    final d = date;
    if (d == null) return '';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${d.year}-${two(d.month)}-${two(d.day)}';
  }

  /// "Thu Nov 26", or just "Thu" when there is no date.
  String get displayLabel {
    final d = date;
    if (d == null) return dayLabel;
    return '$dayLabel ${_months[d.month - 1]} ${d.day}';
  }

  bool get isToday {
    final d = date;
    if (d == null) return false;
    final n = DateTime.now();
    return d.year == n.year && d.month == n.month && d.day == n.day;
  }

  int get totalCalories =>
      meals.fold(0, (sum, m) => sum + (m.calories ?? 0));
}

/// One AI-generated restaurant recommendation with a short explanation.
class AiPick {
  final String restaurantId;
  final String reason;

  AiPick({required this.restaurantId, required this.reason});

  factory AiPick.fromJson(Map<String, dynamic> json) {
    return AiPick(
      restaurantId: json['restaurantId'] ?? '',
      reason: json['reason'] ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'restaurantId': restaurantId,
        'reason': reason,
      };
}

enum ReviewStatus { pending, approved, rejected }

/// A user's written review of a restaurant. New reviews are saved as
/// [ReviewStatus.pending] and only show to other users once an admin
/// approves them.
class Review {
  final String id;
  final String restaurantId;
  final String userId;
  final String userName;
  final int rating; // 1..5
  final String text;
  final String? dish; // what the reviewer ate (optional)
  final ReviewStatus status;
  final String? rejectReason;
  final DateTime? createdAt;

  const Review({
    required this.id,
    required this.restaurantId,
    required this.userId,
    required this.userName,
    required this.rating,
    required this.text,
    this.dish,
    this.status = ReviewStatus.pending,
    this.rejectReason,
    this.createdAt,
  });
}
/// One meal the user deliberately chose or logged in the meal plan.
/// Saved at users/{uid}/mealLog/{id}.
class MealChoice {
  final String dishName;
  final String? restaurantId;
  final String? restaurantName;
  final String? cuisine;
  final List<String> dietaryTags;
  final int calories;
  final MealSlot slot;
  final String dayLabel;

  /// The plan day's calendar date as "2026-11-26". Null for older records.
  final String? date;

  /// 'picked' (swap/fill picker), 'manual' (log sheet) or 'restaurant_page'.
  final String source;
  final bool homeCooked;

  const MealChoice({
    required this.dishName,
    this.restaurantId,
    this.restaurantName,
    this.cuisine,
    this.dietaryTags = const <String>[],
    required this.calories,
    required this.slot,
    required this.dayLabel,
    this.date,
    required this.source,
    this.homeCooked = false,
  });

  Map<String, dynamic> toMap() => {
        'dishName': dishName,
        'restaurantId': restaurantId,
        'restaurantName': restaurantName,
        'cuisine': cuisine,
        'dietaryTags': dietaryTags,
        'calories': calories,
        'slot': slot.name,
        'dayLabel': dayLabel,
        'date': date,
        'source': source,
        'homeCooked': homeCooked,
      };

  factory MealChoice.fromMap(Map<String, dynamic> m) {
    final tags = m['dietaryTags'];
    return MealChoice(
      dishName: (m['dishName'] ?? '').toString(),
      restaurantId: m['restaurantId'] as String?,
      restaurantName: m['restaurantName'] as String?,
      cuisine: m['cuisine'] as String?,
      dietaryTags: tags is List
          ? tags.map((e) => e.toString()).toList()
          : const <String>[],
      calories: (m['calories'] as num?)?.toInt() ?? 0,
      slot: MealSlot.values.firstWhere(
        (s) => s.name == m['slot'],
        orElse: () => MealSlot.lunch,
      ),
      dayLabel: (m['dayLabel'] ?? '').toString(),
      date: m['date'] as String?,
      source: (m['source'] ?? 'manual').toString(),
      homeCooked: m['homeCooked'] == true,
    );
  }
}

/// Counts of what one user has chosen before. Used to nudge the match score,
/// the meal planner and the AI prompt toward foods the user really picks.
class TasteHistory {
  final Map<String, int> dishCounts = {};
  final Map<String, int> cuisineCounts = {};
  final Map<String, int> restaurantCounts = {}; // by restaurant id
  final Map<String, String> _dishLabels = {};
  final Map<String, String> _cuisineLabels = {};
  int total = 0;
  int _cuisineTotal = 0;

  static String dishKey(String name) => name.toLowerCase().trim();
  static String _norm(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  void clear() {
    dishCounts.clear();
    cuisineCounts.clear();
    restaurantCounts.clear();
    _dishLabels.clear();
    _cuisineLabels.clear();
    total = 0;
    _cuisineTotal = 0;
  }

  void add(MealChoice c) {
    final dish = c.dishName.trim();
    if (dish.isEmpty) return;
    total++;
    final k = dishKey(dish);
    dishCounts[k] = (dishCounts[k] ?? 0) + 1;
    _dishLabels.putIfAbsent(k, () => dish);

    final cuisine = c.cuisine?.trim() ?? '';
    if (cuisine.isNotEmpty) {
      final ck = _norm(cuisine);
      cuisineCounts[ck] = (cuisineCounts[ck] ?? 0) + 1;
      _cuisineLabels.putIfAbsent(ck, () => cuisine);
      _cuisineTotal++;
    }

    final rid = c.restaurantId;
    if (rid != null && rid.isNotEmpty) {
      restaurantCounts[rid] = (restaurantCounts[rid] ?? 0) + 1;
    }
  }

  /// Too little history makes the numbers noise, so it is ignored below 3.
  bool get isUseful => total >= 3;

  int cuisineCount(String cuisine) => cuisineCounts[_norm(cuisine)] ?? 0;

  /// Share (0..1) of this user's choices that were this cuisine.
  double cuisineShare(String cuisine) =>
      _cuisineTotal == 0 ? 0 : cuisineCount(cuisine) / _cuisineTotal;

  List<String> topDishes(int n) => _top(dishCounts, _dishLabels, n);
  List<String> topCuisines(int n) => _top(cuisineCounts, _cuisineLabels, n);

  static List<String> _top(
      Map<String, int> counts, Map<String, String> labels, int n) {
    final entries = counts.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return entries.take(n).map((e) {
      // Dish names can be typed by the user, so keep them short and one line.
      var t = (labels[e.key] ?? e.key).replaceAll(RegExp(r'[\r\n"]'), ' ').trim();
      if (t.length > 40) t = t.substring(0, 40);
      return t;
    }).toList();
  }
}