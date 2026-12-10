import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../models.dart';
import '../../theme.dart';
import '../../services/firebase_service.dart';
import 'image_url_field.dart';
import 'location_input.dart';
import 'price_range.dart';

/// Adds a restaurant, or edits one when [restaurant] is given.
class AdminAddRestaurantScreen extends StatefulWidget {
  final Restaurant? restaurant;
  const AdminAddRestaurantScreen({super.key, this.restaurant});

  @override
  State<AdminAddRestaurantScreen> createState() => _AdminAddRestaurantScreenState();
}

class _AdminAddRestaurantScreenState extends State<AdminAddRestaurantScreen> {
  // Keys used to remember the last price range between new restaurants.
  static const _kLastMinPrice = 'lastMinPrice';
  static const _kLastMaxPrice = 'lastMaxPrice';
  static const _kLastOpenEnded = 'lastOpenEnded';

  final _formKey = GlobalKey<FormState>();
  final _nameCtrl = TextEditingController();
  final _addressCtrl = TextEditingController();
  final _descriptionCtrl = TextEditingController();
  final _tagsCtrl = TextEditingController();
  final _ratingCtrl = TextEditingController(text: '4.5');
  final _imageCtrl = TextEditingController();
  final _locationCtrl = TextEditingController();
  final _minPriceCtrl = TextEditingController();
  final _maxPriceCtrl = TextEditingController();

  String _type = 'Restaurant';
  String _cuisine = 'Filipino';

  /// Extra cuisines the place also serves, besides the main [_cuisine]
  /// (for example "Silog meals" or "Comfort food").
  final Set<String> _extraCuisines = {};
  bool _openEnded = false;
  String? _oldPriceText; // shown when the saved price was not a range (e.g. "₱₱")
  bool _saving = false;

  // Operating hours, one entry for each weekday. Day numbers follow
  // DateTime.weekday: 1 = Mon ... 7 = Sun.
  static const _dayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  final Map<int, _DayState> _days = {for (var d = 1; d <= 7; d++) d: _DayState()};

  /// Hours problems by weekday. Overlaps, duplicates and equal times show
  /// as soon as they happen; missing times show once the admin has tried to
  /// save. Kept up to date while they fix them.
  Map<int, String> _errors = {};
  bool _hoursChecked = false;

  /// Establishment types used by the app. Keep these identical to the chips
  /// in the onboarding screen, because matching compares the exact text.
  static const _baseTypes = [
    'Café',
    'Restaurant',
    'Karinderyá',
    'Fast food',
    'Eatery',
    'Bakeshop',
    'Street food',
  ];

  /// Cuisines used by the app. Keep these identical to the cuisine chips in
  /// the onboarding screen (Step1FoodPreferences), because matching compares
  /// the exact text.
  static const _baseCuisines = [
    'Filipino',
    'Asian fusion',
    'Comfort food',
    'Seafood',
    'Silog meals',
    'Bakery',
    'Western',
    'Coffee',
    'Pizza',
    'Chicken',
    'Fast food',
  ];

  bool get _isEdit => widget.restaurant != null;

  List<String> get _types =>
      _baseTypes.contains(_type) ? _baseTypes : [..._baseTypes, _type];

  /// If an older restaurant has a cuisine that is not in the list (for example
  /// "Coffee"), keep it selectable so the form still opens; the admin can then
  /// change it to one of the standard cuisines.
  List<String> get _cuisines =>
      _baseCuisines.contains(_cuisine) ? _baseCuisines : [..._baseCuisines, _cuisine];

  /// Older imported data wrote "Cafe", "Karinderya" and "Fastfood". Map them to
  /// the names used in the app so the dropdown and the matching agree.
  static String _canonicalType(String raw) {
    final key = raw.trim().toLowerCase().replaceAll('é', 'e').replaceAll('á', 'a').replaceAll(' ', '');
    switch (key) {
      case 'cafe':
        return 'Café';
      case 'karinderya':
        return 'Karinderyá';
      case 'fastfood':
        return 'Fast food';
      case 'bakery':
      case 'bakeshop':
        return 'Bakeshop';
      case 'streetfood':
        return 'Street food';
      default:
        return raw.trim();
    }
  }

  /// Maps a saved cuisine to the exact name used in the app when it differs
  /// only by capitalization or spacing (for example "filipino" or "Silog Meals").
  static String _canonicalCuisine(String raw) {
    final key = raw.trim().toLowerCase().replaceAll(' ', '');
    for (final c in _baseCuisines) {
      if (c.toLowerCase().replaceAll(' ', '') == key) return c;
    }
    return raw.trim();
  }

  // --- Time helpers ---------------------------------------------------------

  /// "08:00" -> TimeOfDay, or null if it is not a valid time.
  static TimeOfDay? _parseTime(String? t) {
    if (t == null) return null;
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(t.trim());
    if (m == null) return null;
    final h = int.parse(m.group(1)!);
    final min = int.parse(m.group(2)!);
    if (h > 23 || min > 59) return null;
    return TimeOfDay(hour: h, minute: min);
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

  /// Stored form: "08:00".
  static String _fmt24(TimeOfDay t) => '${_two(t.hour)}:${_two(t.minute)}';

  /// Shown form: "8:00 AM".
  static String _fmt12(TimeOfDay t) {
    final h12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
    return '$h12:${_two(t.minute)} ${t.hour >= 12 ? 'PM' : 'AM'}';
  }

  @override
  void initState() {
    super.initState();
    final r = widget.restaurant;
    if (r != null) {
      _nameCtrl.text = r.name;
      if (r.cuisine.trim().isNotEmpty) _cuisine = _canonicalCuisine(r.cuisine);
      // Extra cuisines saved before. The main cuisine is not repeated here.
      _extraCuisines.addAll(r.cuisines.map(_canonicalCuisine));
      _extraCuisines.remove(_cuisine);
      _addressCtrl.text = r.address;
      _descriptionCtrl.text = r.description;
      _tagsCtrl.text = r.tags.join(', ');
      _ratingCtrl.text = r.rating.toString();
      _imageCtrl.text = r.imageUrl ?? '';
      _locationCtrl.text = '${r.latitude},${r.longitude}';
      if (r.type.isNotEmpty) _type = _canonicalType(r.type);
      final range = parsePriceRange(r.priceRange);
      if (r.priceMin != null && r.priceMax != null) {
        // The saved numbers win: the tier text ("₱₱") has no range in it.
        _minPriceCtrl.text = r.priceMin!.round().toString();
        _maxPriceCtrl.text = r.priceMax!.round().toString();
        _openEnded = range?.openEnded ?? false;
      } else if (range != null) {
        _minPriceCtrl.text = range.min.toString();
        _maxPriceCtrl.text = range.max.toString();
        _openEnded = range.openEnded;
      } else if (r.priceRange.isNotEmpty) {
        _oldPriceText = r.priceRange;
      }

      // Saved operating hours. weekSchedule already turns older single-hours
      // records into the same hours on every open day. A day that is not in
      // it is closed.
      for (final e in r.weekSchedule.entries) {
        final s = _days[e.key];
        if (s == null) continue;
        s.status = e.value.status;
        if (e.value.status == DayStatus.open) {
          s.periods = [
            for (final p in e.value.periods)
              _PeriodState(_parseTime(p.opens), _parseTime(p.closes))
          ];
        }
      }
    } else {
      // New restaurant: reuse the last price range the admin entered.
      _loadSavedPrice();
    }
  }

  /// Fills the price fields with the last saved range (new restaurants only).
  Future<void> _loadSavedPrice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        if (_minPriceCtrl.text.isEmpty) {
          _minPriceCtrl.text = prefs.getString(_kLastMinPrice) ?? '';
        }
        if (_maxPriceCtrl.text.isEmpty) {
          _maxPriceCtrl.text = prefs.getString(_kLastMaxPrice) ?? '';
        }
        _openEnded = prefs.getBool(_kLastOpenEnded) ?? false;
      });
    } catch (_) {
      // Storage unavailable: just start with empty fields.
    }
  }

  /// Remembers the price range so the next new restaurant starts with it.
  Future<void> _rememberPrice() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kLastMinPrice, _minPriceCtrl.text.trim());
      await prefs.setString(_kLastMaxPrice, _maxPriceCtrl.text.trim());
      await prefs.setBool(_kLastOpenEnded, _openEnded);
    } catch (_) {
      // Not critical: the restaurant is already saved.
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _addressCtrl.dispose();
    _descriptionCtrl.dispose();
    _tagsCtrl.dispose();
    _ratingCtrl.dispose();
    _imageCtrl.dispose();
    _locationCtrl.dispose();
    _minPriceCtrl.dispose();
    _maxPriceCtrl.dispose();
    super.dispose();
  }

  // --- Operating hours logic ------------------------------------------------

  /// Builds the week from the form and finds every problem with it.
  /// `week` holds the days that are usable; `errors` the days that are not
  /// valid (with a message each).
  ///
  /// With [strict] true (when saving) a day that is Open but has no period,
  /// or a period with a missing time, is an error. With [strict] false (live
  /// checking while editing) those unfinished rows are simply left out, so
  /// the admin is not told off for a row they have not filled in yet, but
  /// overlaps, duplicates and equal times are still reported at once.
  ({Map<int, DayHours> week, Map<int, String> errors}) _analyze({bool strict = true}) {
    final week = <int, DayHours>{};
    final errors = <int, String>{};
    for (var d = 1; d <= 7; d++) {
      final s = _days[d]!;
      if (s.status == DayStatus.closed) {
        week[d] = const DayHours.closed();
      } else if (s.status == DayStatus.open24) {
        week[d] = const DayHours.open24();
      } else {
        if (s.periods.isEmpty) {
          if (strict) {
            errors[d] = 'Add at least one opening period, or set the day to Closed.';
          }
          continue;
        }
        final incomplete = <int>[
          for (var i = 0; i < s.periods.length; i++)
            if (s.periods[i].opens == null || s.periods[i].closes == null) i + 1
        ];
        if (strict && incomplete.isNotEmpty) {
          errors[d] = incomplete.length == 1
              ? 'Period ${incomplete.first}: set both times, or remove it.'
              : 'Periods ${incomplete.join(', ')}: set both times, or remove them.';
          continue;
        }
        final complete = [
          for (final p in s.periods)
            if (p.opens != null && p.closes != null)
              TimeRange(_fmt24(p.opens!), _fmt24(p.closes!))
        ];
        if (complete.isEmpty) continue;
        week[d] = DayHours.open(complete);
      }
    }
    Restaurant.validateWeek(week).forEach((d, msg) => errors.putIfAbsent(d, () => msg));
    return (week: week, errors: errors);
  }

  /// Changes the hours form, and refreshes the messages straight away.
  void _edit(VoidCallback change) {
    setState(() {
      change();
      _errors = _analyze(strict: _hoursChecked).errors;
    });
  }

  /// Open, Closed and Open 24 Hours exclude each other: a day has exactly one
  /// status. The periods are kept while the day is Closed or Open 24 Hours,
  /// so switching back to Open brings them back.
  void _setStatus(int day, DayStatus status) {
    _edit(() {
      final s = _days[day]!;
      s.status = status;
      // Switching to Open with nothing to restore starts with one empty row.
      if (status == DayStatus.open && s.periods.isEmpty) {
        s.periods.add(_PeriodState());
      }
    });
  }

  /// Each day has its own list of periods, so adding or removing one never
  /// touches another day.
  void _addPeriod(int day) => _edit(() => _days[day]!.periods.add(_PeriodState()));

  /// Removes one period. Period numbers are worked out from the position in
  /// the list, so they renumber by themselves. Removing the last period
  /// leaves the day with no hours, so the day becomes Closed.
  void _removePeriod(int day, int index) {
    _edit(() {
      final s = _days[day]!;
      s.periods.removeAt(index);
      if (s.periods.isEmpty) s.status = DayStatus.closed;
    });
  }

  Future<void> _pickTime({
    required int day,
    required int index,
    required bool opening,
  }) async {
    final p = _days[day]!.periods[index];
    final initial = (opening ? p.opens : p.closes) ??
        (opening
            ? const TimeOfDay(hour: 8, minute: 0)
            : const TimeOfDay(hour: 20, minute: 0));
    final picked = await showTimePicker(
      context: context,
      initialTime: initial,
      helpText: '${_dayNames[day - 1]} ${opening ? 'opening' : 'closing'} time',
    );
    if (picked == null || !mounted) return;
    _edit(() {
      if (opening) {
        p.opens = picked;
      } else {
        p.closes = picked;
      }
    });
  }

  static bool _sameSet(Set<int> a, Set<int> b) =>
      a.length == b.length && a.containsAll(b);

  /// Copies one day's status and every one of its periods to the days the
  /// admin picks: all other days, weekdays, weekends, or single days. The
  /// source day is never changed (every period is copied, not shared), and
  /// the snackbar offers Undo.
  Future<void> _copyHours(int from) async {
    final others = [
      for (var d = 1; d <= 7; d++)
        if (d != from) d
    ];
    final presets = <String, Set<int>>{
      'All other days': others.toSet(),
      'Weekdays': {1, 2, 3, 4, 5}..remove(from),
      'Weekends': {6, 7}..remove(from),
    };
    final selected = <int>{};

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text('Copy ${_dayNames[from - 1]} hours to…'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Copies the status and all periods (${_daySummary(_days[from]!).toLowerCase()}).',
                    style: const TextStyle(fontSize: 12, color: AppColors.muted),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 0,
                    children: [
                      for (final e in presets.entries)
                        if (e.value.isNotEmpty)
                          ChoiceChip(
                            label: Text(e.key),
                            visualDensity: VisualDensity.compact,
                            selected: _sameSet(selected, e.value),
                            onSelected: (_) => setLocal(() {
                              final already = _sameSet(selected, e.value);
                              selected.clear();
                              if (!already) selected.addAll(e.value);
                            }),
                          ),
                    ],
                  ),
                  const Divider(height: 16),
                  for (final d in others)
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(_dayNames[d - 1]),
                      value: selected.contains(d),
                      onChanged: (v) => setLocal(() {
                        if (v == true) {
                          selected.add(d);
                        } else {
                          selected.remove(d);
                        }
                      }),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('Cancel')),
            ElevatedButton(
                onPressed: selected.isEmpty ? null : () => Navigator.of(ctx).pop(true),
                child: const Text('Copy')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;

    final src = _days[from]!;
    // What the target days looked like, so Undo can put it back.
    final before = {for (final d in selected) d: _days[d]!.copy()};

    _edit(() {
      for (final d in selected) {
        final t = _days[d]!;
        t.status = src.status;
        t.periods = [for (final p in src.periods) p.copy()];
      }
    });

    final ordered = selected.toList()..sort();
    final label = selected.length == others.length
        ? 'all other days'
        : ordered.map((d) => _dayNames[d - 1]).join(', ');
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text('Copied ${_dayNames[from - 1]} hours to $label'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () {
            if (!mounted) return;
            _edit(() {
              before.forEach((d, state) => _days[d] = state);
            });
          },
        ),
      ),
    );
  }

  Future<void> _save() async {
    final formOk = _formKey.currentState!.validate();

    // Check the hours too (strictly, now that the admin is saving), so every
    // problem shows at once.
    _hoursChecked = true;
    final result = _analyze(strict: true);
    setState(() => _errors = result.errors);
    if (!formOk) return;

    if (result.errors.isNotEmpty) {
      final first = result.errors.keys.reduce((a, b) => a < b ? a : b);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(
              'Fix the operating hours. ${_dayNames[first - 1]}: ${result.errors[first]}')));
      return;
    }

    final loc = parseLatLng(_locationCtrl.text);
    if (loc == null) return;

    final dayHours = result.week; // all 7 days, closed days included

    final minPrice = int.parse(_minPriceCtrl.text.trim());
    final maxPrice = int.parse(_maxPriceCtrl.text.trim());
    final priceText = formatPriceRange(minPrice, maxPrice, openEnded: _openEnded);

    final image = _imageCtrl.text.trim();
    final tags = _tagsCtrl.text
        .split(',')
        .map((t) => t.trim())
        .where((t) => t.isNotEmpty)
        .toList();
    final rating = double.tryParse(_ratingCtrl.text.trim()) ?? 4.5;

    // The extra cuisines, never repeating the main one.
    final extraCuisines = _extraCuisines.where((c) => c != _cuisine).toList();

    setState(() => _saving = true);
    try {
      if (_isEdit) {
        await FirebaseService.updateRestaurant(
          id: widget.restaurant!.id,
          name: _nameCtrl.text.trim(),
          type: _type,
          cuisine: _cuisine,
          cuisines: extraCuisines,
          priceRange: priceText,
          rating: rating,
          address: _addressCtrl.text.trim(),
          description: _descriptionCtrl.text.trim(),
          tags: tags,
          latitude: loc.lat,
          longitude: loc.lng,
          imageUrl: image.isEmpty ? null : image,
          priceMin: minPrice,
          priceMax: maxPrice,
          dayHours: dayHours,
        );
      } else {
        await FirebaseService.addRestaurant(
          name: _nameCtrl.text.trim(),
          type: _type,
          cuisine: _cuisine,
          cuisines: extraCuisines,
          priceRange: priceText,
          rating: rating,
          address: _addressCtrl.text.trim(),
          description: _descriptionCtrl.text.trim(),
          tags: tags,
          latitude: loc.lat,
          longitude: loc.lng,
          imageUrl: image.isEmpty ? null : image,
          priceMin: minPrice,
          priceMax: maxPrice,
          dayHours: dayHours,
        );
        // Keep this price range for the next new restaurant.
        await _rememberPrice();
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to save: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _delete() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete restaurant?'),
        content: Text(
            '"${widget.restaurant!.name}" and all of its menu items will be permanently deleted.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel')),
          TextButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _saving = true);
    try {
      await FirebaseService.deleteRestaurant(widget.restaurant!.id);
      if (mounted) Navigator.of(context).pop(true);
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to delete: $e')),
        );
      }
    }
  }

  String? _priceValidator(String? v) {
    final s = v?.trim() ?? '';
    if (s.isEmpty) return 'Required';
    final n = int.tryParse(s);
    if (n == null || n < 0) return 'Enter a whole number';
    return null;
  }

  // --- Operating hours UI ---------------------------------------------------

  /// A tap-to-pick field that looks like the other form fields.
  Widget _timeField({
    required String label,
    required TimeOfDay? value,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: InputDecorator(
        isEmpty: false,
        decoration: InputDecoration(
          labelText: label,
          isDense: true,
          suffixIcon: const Icon(Icons.access_time, size: 18),
        ),
        child: Text(
          value == null ? 'Not set' : _fmt12(value),
          style: TextStyle(color: value == null ? AppColors.muted : null),
        ),
      ),
    );
  }

  /// Small note under a period when it ends at midnight or after it.
  String? _periodHint(_PeriodState p) {
    final o = p.opens;
    final c = p.closes;
    if (o == null || c == null) return null;
    final om = o.hour * 60 + o.minute;
    final cm = c.hour * 60 + c.minute;
    if (om == cm) return null;
    if (cm == 0) return 'Closes at midnight';
    if (cm < om) return 'Overnight: closes at ${_fmt12(c)} the next day';
    return null;
  }

  Widget _periodRow(int d, int i) {
    final s = _days[d]!;
    final p = s.periods[i];
    final hint = _periodHint(p);
    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 2, 8),
      decoration: BoxDecoration(
        color: AppColors.border.withValues(alpha: 0.25),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (s.periods.length > 1)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text('Period ${i + 1}',
                  style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: AppColors.muted)),
            ),
          Row(
            children: [
              Expanded(
                child: _timeField(
                  label: 'Opens',
                  value: p.opens,
                  onTap: () => _pickTime(day: d, index: i, opening: true),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _timeField(
                  label: 'Closes',
                  value: p.closes,
                  onTap: () => _pickTime(day: d, index: i, opening: false),
                ),
              ),
              IconButton(
                tooltip: 'Remove these hours',
                visualDensity: VisualDensity.compact,
                icon: Icon(Icons.remove_circle_outline,
                    size: 22, color: Colors.red.shade400),
                onPressed: () => _removePeriod(d, i),
              ),
            ],
          ),
          if (hint != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(hint,
                  style: const TextStyle(fontSize: 11.5, color: AppColors.muted)),
            ),
        ],
      ),
    );
  }

  String _daySummary(_DayState s) {
    switch (s.status) {
      case DayStatus.closed:
        return 'Closed';
      case DayStatus.open24:
        return 'Open all day';
      case DayStatus.open:
        final n = s.periods.length;
        if (n == 0) return 'No hours yet';
        return n == 1 ? '1 period' : '$n periods';
    }
  }

  Widget _statusChip(int d, DayStatus status, String label) {
    final s = _days[d]!;
    return ChoiceChip(
      label: Text(label),
      selected: s.status == status,
      visualDensity: VisualDensity.compact,
      onSelected: (_) => _setStatus(d, status),
    );
  }

  Widget _dayCard(int d) {
    final s = _days[d]!;
    final error = _errors[d];
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 12),
      decoration: BoxDecoration(
        border: Border.all(color: error != null ? Colors.red.shade400 : AppColors.border),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(_dayNames[d - 1],
                  style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14)),
              const SizedBox(width: 10),
              Expanded(
                child: Text(_daySummary(s),
                    style: const TextStyle(fontSize: 12.5, color: AppColors.muted)),
              ),
              IconButton(
                tooltip: 'Copy these hours to other days',
                icon: const Icon(Icons.copy_all, size: 20),
                onPressed: () => _copyHours(d),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 0,
              children: [
                _statusChip(d, DayStatus.open, 'Open'),
                _statusChip(d, DayStatus.closed, 'Closed'),
                _statusChip(d, DayStatus.open24, 'Open 24 Hours'),
              ],
            ),
          ),
          if (s.status == DayStatus.open)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < s.periods.length; i++) _periodRow(d, i),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () => _addPeriod(d),
                      icon: const Icon(Icons.add, size: 18),
                      label: const Text('Add Hours'),
                    ),
                  ),
                ],
              ),
            ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(top: 4, right: 8),
              child: Text(error,
                  style: TextStyle(color: Colors.red.shade700, fontSize: 12.5)),
            ),
        ],
      ),
    );
  }

  String _hoursPreview() {
    final week = _analyze(strict: false).week;
    final shown = {
      for (final e in week.entries)
        if (e.value.status != DayStatus.closed) e.key: e.value
    };
    if (shown.isEmpty) {
      return 'No hours set. Diners will see "Hours not available" for this place.';
    }
    return 'Shown in the app as:\n${Restaurant.scheduleLabel(week)}';
  }

  Widget _hoursSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Operating hours',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5)),
        const SizedBox(height: 4),
        const Text(
            'Choose Open, Closed or Open 24 Hours for each day. A day can have '
            'several opening periods. Use the copy button to reuse a day\'s hours.',
            style: TextStyle(fontSize: 12, color: AppColors.muted)),
        const SizedBox(height: 10),
        for (var d = 1; d <= 7; d++) _dayCard(d),
        const SizedBox(height: 6),
        Text(_hoursPreview(),
            style: const TextStyle(fontSize: 12, color: AppColors.muted)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(_isEdit ? 'Edit restaurant' : 'Add restaurant'),
        actions: [
          if (_isEdit)
            IconButton(
              tooltip: 'Delete restaurant',
              onPressed: _saving ? null : _delete,
              icon: const Icon(Icons.delete_outline),
            ),
        ],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 700),
          child: Form(
            key: _formKey,
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                ImageUrlField(controller: _imageCtrl),
                const SizedBox(height: 20),
                TextFormField(
                  controller: _nameCtrl,
                  decoration: const InputDecoration(labelText: 'Restaurant name'),
                  validator: (v) => (v == null || v.trim().isEmpty) ? 'Required' : null,
                ),
                const SizedBox(height: 14),
                DropdownButtonFormField<String>(
                  initialValue: _type,
                  decoration: const InputDecoration(labelText: 'Establishment type'),
                  items: _types
                      .map((t) => DropdownMenuItem(value: t, child: Text(t)))
                      .toList(),
                  onChanged: (v) => setState(() => _type = v!),
                ),
                const SizedBox(height: 14),
                DropdownButtonFormField<String>(
                  initialValue: _cuisine,
                  isExpanded: true,
                  menuMaxHeight: 320,
                  decoration: const InputDecoration(labelText: 'Main cuisine'),
                  items: _cuisines
                      .map((c) => DropdownMenuItem(value: c, child: Text(c)))
                      .toList(),
                  onChanged: (v) => setState(() {
                    _cuisine = v!;
                    // The main cuisine is never also an "also serves" choice.
                    _extraCuisines.remove(v);
                  }),
                ),
                const SizedBox(height: 10),
                const Text('Also serves',
                    style: TextStyle(fontSize: 12.5, color: AppColors.muted)),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 0,
                  children: [
                    for (final c in _baseCuisines)
                      if (c != _cuisine)
                        FilterChip(
                          label: Text(c),
                          visualDensity: VisualDensity.compact,
                          selected: _extraCuisines.contains(c),
                          onSelected: (v) => setState(() {
                            if (v) {
                              _extraCuisines.add(c);
                            } else {
                              _extraCuisines.remove(c);
                            }
                          }),
                        ),
                  ],
                ),
                const SizedBox(height: 14),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextFormField(
                        controller: _minPriceCtrl,
                        decoration: const InputDecoration(
                            labelText: 'Lowest price (₱)', prefixText: '₱ '),
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                        validator: _priceValidator,
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextFormField(
                        controller: _maxPriceCtrl,
                        decoration: const InputDecoration(
                            labelText: 'Highest price (₱)', prefixText: '₱ '),
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                        validator: (v) {
                          final base = _priceValidator(v);
                          if (base != null) return base;
                          final lo = int.tryParse(_minPriceCtrl.text.trim());
                          final hi = int.parse(v!.trim());
                          if (lo != null && hi < lo) return 'Must be at least the lowest price';
                          return null;
                        },
                        onChanged: (_) => setState(() {}),
                      ),
                    ),
                  ],
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('No upper limit (show the highest price with +)'),
                  value: _openEnded,
                  onChanged: (v) => setState(() => _openEnded = v),
                ),
                Builder(builder: (context) {
                  final lo = int.tryParse(_minPriceCtrl.text.trim());
                  final hi = int.tryParse(_maxPriceCtrl.text.trim());
                  final preview = (lo != null && hi != null && hi >= lo)
                      ? 'Shown in the app as: ${formatPriceRange(lo, hi, openEnded: _openEnded)}'
                      : (_oldPriceText != null
                          ? 'Saved price was "$_oldPriceText". Enter the actual lowest and highest price.'
                          : 'Enter the cheapest and the most expensive item on the menu.');
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(preview,
                        style: const TextStyle(fontSize: 12, color: AppColors.muted)),
                  );
                }),
                const SizedBox(height: 8),
                TextFormField(
                  controller: _ratingCtrl,
                  decoration: const InputDecoration(labelText: 'Rating (1-5)'),
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                ),
                const SizedBox(height: 14),
                TextFormField(
                  controller: _addressCtrl,
                  decoration: const InputDecoration(labelText: 'Address'),
                  validator: (v) => (v == null || v.trim().isEmpty) ? 'Required' : null,
                ),
                const SizedBox(height: 20),
                _hoursSection(),
                const SizedBox(height: 20),
                TextFormField(
                  controller: _descriptionCtrl,
                  decoration: const InputDecoration(labelText: 'Short description'),
                  maxLines: 2,
                ),
                const SizedBox(height: 14),
                TextFormField(
                  controller: _tagsCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Tags (comma-separated)',
                    hintText: 'Budget-friendly, Halal, Breakfast',
                  ),
                ),
                const SizedBox(height: 14),
                LocationField(controller: _locationCtrl),
                const SizedBox(height: 28),
                ElevatedButton(
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(
                              strokeWidth: 2.4, color: Colors.white))
                      : Text(_isEdit ? 'Save changes' : 'Save restaurant'),
                ),
                const SizedBox(height: 20),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One opening period in the form. Either time can still be empty.
class _PeriodState {
  TimeOfDay? opens;
  TimeOfDay? closes;
  _PeriodState([this.opens, this.closes]);
  _PeriodState copy() => _PeriodState(opens, closes);
}

/// The editable hours of one weekday in the form.
class _DayState {
  DayStatus status = DayStatus.closed;
  List<_PeriodState> periods = [];

  /// An independent copy (used by Copy and Undo, so two days never share a
  /// period object).
  _DayState copy() => _DayState()
    ..status = status
    ..periods = [for (final p in periods) p.copy()];
}