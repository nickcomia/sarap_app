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
  bool _openEnded = false;
  String? _oldPriceText; // shown when the saved price was not a range (e.g. "₱₱")
  bool _saving = false;

  // Operating hours, one entry for each weekday. Day numbers follow
  // DateTime.weekday: 1 = Mon ... 7 = Sun.
  static const _dayNames = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  final Map<int, _DayState> _days = {for (var d = 1; d <= 7; d++) d: _DayState()};
  String? _hoursError;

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

      // Saved operating hours, one entry for each open day. Older restaurants
      // with a single set of hours show the same hours on every open day.
      // The same opening and closing time means the place is open all day.
      for (final e in r.weekSchedule.entries) {
        final o = _parseTime(e.value.opens);
        final c = _parseTime(e.value.closes);
        final s = _days[e.key]!;
        s.open = true;
        if (o != null && c != null && o == c) {
          s.h24 = true;
        } else {
          s.opens = o;
          s.closes = c;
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

  Future<void> _pickTime({required int day, required bool opening}) async {
    final s = _days[day]!;
    final initial = (opening ? s.opens : s.closes) ??
        (opening
            ? const TimeOfDay(hour: 8, minute: 0)
            : const TimeOfDay(hour: 20, minute: 0));
    final picked = await showTimePicker(
      context: context,
      initialTime: initial,
      helpText: '${_dayNames[day - 1]} ${opening ? 'opening' : 'closing'} time',
    );
    if (picked == null || !mounted) return;
    setState(() {
      if (opening) {
        s.opens = picked;
      } else {
        s.closes = picked;
      }
      _hoursError = null;
    });
  }

  void _copyToAll(int from) {
    final src = _days[from]!;
    setState(() {
      for (var d = 1; d <= 7; d++) {
        if (d == from) continue;
        final s = _days[d]!;
        s.open = src.open;
        s.h24 = src.h24;
        s.opens = src.opens;
        s.closes = src.closes;
      }
      _hoursError = null;
    });
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    final loc = parseLatLng(_locationCtrl.text);
    if (loc == null) return;

    // Operating hours, one entry for each open day. A day that is switched
    // off is closed. No open day at all means "no hours set".
    final dayHours = <int, Map<String, String>>{};
    String? hoursProblem;
    for (var d = 1; d <= 7; d++) {
      final s = _days[d]!;
      if (!s.open) continue;
      final name = _dayNames[d - 1];
      if (s.h24) {
        dayHours[d] = {'opens': '00:00', 'closes': '00:00'};
      } else if (s.opens == null || s.closes == null) {
        hoursProblem = '$name: set both the opening and the closing time, or switch the day off.';
        break;
      } else if (s.opens == s.closes) {
        hoursProblem = '$name: opening and closing time are the same. '
            'Use "24 hours" if the place never closes.';
        break;
      } else {
        dayHours[d] = {'opens': _fmt24(s.opens!), 'closes': _fmt24(s.closes!)};
      }
    }
    if (hoursProblem != null) {
      setState(() => _hoursError = hoursProblem);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(hoursProblem)));
      return;
    }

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

    setState(() => _saving = true);
    try {
      if (_isEdit) {
        await FirebaseService.updateRestaurant(
          id: widget.restaurant!.id,
          name: _nameCtrl.text.trim(),
          type: _type,
          cuisine: _cuisine,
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
    required bool enabled,
    required VoidCallback onTap,
    required VoidCallback onClear,
  }) {
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(12),
      child: InputDecorator(
        isEmpty: false,
        decoration: InputDecoration(
          labelText: label,
          enabled: enabled,
          suffixIcon: (value != null && enabled)
              ? IconButton(
                  tooltip: 'Clear',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: onClear,
                )
              : const Icon(Icons.access_time, size: 20),
        ),
        child: Text(
          value == null ? 'Not set' : _fmt12(value),
          style: TextStyle(color: value == null || !enabled ? AppColors.muted : null),
        ),
      ),
    );
  }

  String _hoursPreview() {
    final sched = <int, DayHours>{};
    for (var d = 1; d <= 7; d++) {
      final s = _days[d]!;
      if (!s.open) continue;
      if (s.h24) {
        sched[d] = const DayHours('00:00', '00:00');
      } else if (s.opens != null && s.closes != null) {
        sched[d] = DayHours(_fmt24(s.opens!), _fmt24(s.closes!));
      }
    }
    if (sched.isEmpty) {
      return 'No hours set. Diners will see "Hours not available" for this place.';
    }
    return 'Shown in the app as:\n${Restaurant.scheduleLabel(sched)}';
  }

  Widget _dayCard(int d) {
    final s = _days[d]!;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(14, 6, 8, 12),
      decoration: BoxDecoration(
        border: Border.all(color: AppColors.border),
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
              if (!s.open)
                const Text('Closed',
                    style: TextStyle(fontSize: 12.5, color: AppColors.muted)),
              const Spacer(),
              if (s.open) ...[
                FilterChip(
                  label: const Text('24 hours'),
                  selected: s.h24,
                  onSelected: (v) => setState(() {
                    s.h24 = v;
                    _hoursError = null;
                  }),
                ),
                IconButton(
                  tooltip: 'Copy these hours to all days',
                  icon: const Icon(Icons.copy_all, size: 20),
                  onPressed: () => _copyToAll(d),
                ),
              ],
              Switch(
                value: s.open,
                onChanged: (v) => setState(() {
                  s.open = v;
                  _hoursError = null;
                }),
              ),
            ],
          ),
          if (s.open && !s.h24)
            Padding(
              padding: const EdgeInsets.only(top: 6, right: 6),
              child: Row(
                children: [
                  Expanded(
                    child: _timeField(
                      label: 'Opens',
                      value: s.opens,
                      enabled: true,
                      onTap: () => _pickTime(day: d, opening: true),
                      onClear: () => setState(() {
                        s.opens = null;
                        _hoursError = null;
                      }),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _timeField(
                      label: 'Closes',
                      value: s.closes,
                      enabled: true,
                      onTap: () => _pickTime(day: d, opening: false),
                      onClear: () => setState(() {
                        s.closes = null;
                        _hoursError = null;
                      }),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _hoursSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Operating hours',
            style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5)),
        const SizedBox(height: 4),
        const Text(
            'Switch on the days it is open and set the times for each day. '
            'Use the copy button to give every day the same hours.',
            style: TextStyle(fontSize: 12, color: AppColors.muted)),
        const SizedBox(height: 10),
        for (var d = 1; d <= 7; d++) _dayCard(d),
        if (_hoursError != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(_hoursError!,
                style: TextStyle(color: Colors.red.shade700, fontSize: 12.5)),
          ),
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
                  decoration: const InputDecoration(labelText: 'Cuisine'),
                  items: _cuisines
                      .map((c) => DropdownMenuItem(value: c, child: Text(c)))
                      .toList(),
                  onChanged: (v) => setState(() => _cuisine = v!),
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

/// The editable hours of one weekday in the form.
class _DayState {
  bool open = false;
  bool h24 = false;
  TimeOfDay? opens;
  TimeOfDay? closes;
}