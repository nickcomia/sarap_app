import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart'
    show FirebaseFirestore, DocumentSnapshot;
import 'package:flutter/material.dart';
import 'models.dart';
import 'mock_data.dart';
import 'services/firebase_service.dart';
import 'services/location_service.dart';
import 'services/matching_engine.dart';
import 'services/notification_service.dart';
import 'services/ai_recommendation_service.dart';
import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';

/// A single, app-wide source of truth. Plain ChangeNotifier singleton —
/// simple to reason about, no extra state-management package needed.
///
/// Talks to Firebase Authentication + Cloud Firestore for anything that
/// needs to persist per-account (profile, saved places, meal plan), but
/// always keeps working locally (bundled mock restaurant data) if a
/// network call fails — so the app never gets stuck without internet.
class AppState extends ChangeNotifier {
  AppState._internal();
  static final AppState instance = AppState._internal();

  UserProfile profile = UserProfile();
  List<Restaurant> restaurants = MockData.restaurants();
  List<DayPlan> mealPlan = [];

  /// Explains to the user why the meal plan is empty or partly empty
  /// (no matches for budget/diet, incomplete health profile, etc.).
  String? planMessage;

  /// Required health fields (age, height, weight) that are missing from the
  /// saved profile. Empty when everything needed is present.
  List<String> missingHealthFields = [];

  /// True once we have either loaded the saved profile from Firestore or
  /// written the current profile to it. While false, the age/height/weight
  /// on [profile] are just placeholder defaults and must not be trusted.
  bool _healthProfileLoaded = false;

  bool get hasRequiredHealthData =>
      missingHealthFields.isEmpty && profile.hasValidHealthData;

  bool get hasAnyMeal =>
      mealPlan.any((d) => d.meals.any((m) => m.isFilled));

  // --- Moderation (strikes / bans / disabled account) ------------------
  int strikes = 0;
  DateTime? bannedUntil;
  bool accountDisabled = false;
  String? disabledReason;

  bool get isBanned =>
      bannedUntil != null && bannedUntil!.isAfter(DateTime.now());

  /// Reads strikes / bannedUntil / disabled state of the signed-in user.
  Future<void> loadModerationState() async {
    if (!isLoggedIn) return;
    // Make sure the live watch is running for this account, whichever way
    // the user signed in (email, Google, or an already signed-in start).
    startModerationWatch();
    try {
      final m = await FirebaseService.fetchModerationState();
      strikes = (m['strikes'] as int?) ?? 0;
      bannedUntil = m['bannedUntil'] as DateTime?;
      accountDisabled = m['disabled'] == true;
      disabledReason = m['disabledReason'] as String?;
      debugPrint(
          'MODERATION STATE: disabled=$accountDisabled strikes=$strikes');
      notifyListeners();
    } catch (_) {
      // Offline: keep whatever is known locally.
    }
  }

  /// Applies the result of a new violation right away, without waiting for
  /// another read from the server.
  void applyViolation(ViolationOutcome o) {
    strikes = o.strikes;
    bannedUntil = o.bannedUntil;
    accountDisabled = o.disabled;
    if (o.disabled) {
      disabledReason = 'Repeated use of hateful or abusive language.';
    }
    notifyListeners();
  }

  // --- Live moderation watch ----------------------------------------
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _moderationSub;
  String? _moderationWatchUid;

  /// Listens to the signed-in user's own record. When an admin disables,
  /// re-enables, bans or unbans the account, the state refreshes within
  /// seconds. Safe to call many times.
  void startModerationWatch() {
    final uid = FirebaseService.currentUid;
    if (uid == null) return;
    if (_moderationSub != null && _moderationWatchUid == uid) return;
    _moderationSub?.cancel();
    _moderationWatchUid = uid;
    debugPrint('MODERATION WATCH: started for $uid');
    _moderationSub = FirebaseFirestore.instance
        .collection('users')
        .doc(uid)
        .snapshots()
        .listen((snap) {
      debugPrint('MODERATION WATCH: snapshot status=${snap.data()?['status']} '
          'fromCache=${snap.metadata.isFromCache} '
          'pendingWrites=${snap.metadata.hasPendingWrites}');
      if (snap.metadata.hasPendingWrites) return;
      loadModerationState();
    }, onError: (e) {
      debugPrint('MODERATION WATCH ERROR: $e');
    });
  }

  void stopModerationWatch() {
    _moderationSub?.cancel();
    _moderationSub = null;
    _moderationWatchUid = null;
  }

  // Tanauan City centre, used to decide which restaurants are "local".
  static const _tanauanLat = 14.0863;
  static const _tanauanLng = 121.1497;
  static const _localRadiusKm = 15.0;

  // --- AI recommendations ---------------------------------------------
  List<AiPick> aiPicks = [];
  bool loadingAiPicks = false;

  /// True while [aiPicks] are the built-in top matches (shown instantly, and
  /// kept when the AI service is down). Real AI picks replace them as soon
  /// as they arrive, so the screen can label them differently.
  bool aiPicksAreFallback = false;

  // True while a request is running, so duplicate calls are ignored.
  bool _aiRequestRunning = false;

  // Each request gets a number. Only the newest one may change the state,
  // so an old request can never overwrite newer picks (or bring picks back
  // after sign-out).
  int _aiRequestId = 0;

  // After a failed AI request the app tries again a few times by itself.
  Timer? _aiRetryTimer;
  int _aiRetryCount = 0;
  static const _aiRetryDelays = [
    Duration(seconds: 20),
    Duration(seconds: 60),
    Duration(minutes: 3),
  ];

  // v2: the cache now remembers which shortlist the picks were built from.
  static const _aiCacheKey = 'ai_picks_cache_v2';
  static const _aiCacheMaxAge = Duration(hours: 2);

  /// Saved picks older than this are not shown, even as a backup.
  static const _aiStaleMaxAge = Duration(days: 7);

  /// Identifies the shortlist the AI sees. If the ranking has not changed,
  /// the cached picks are still valid and no new Gemini request is needed.
  String _shortlistKey() =>
      sortedByMatch.take(8).map((r) => r.id).join(',');

  /// Checks a local cache first (instant, no network/LLM call) before
  /// falling back to a real Gemini request. The cache only counts when the
  /// shortlist is unchanged. Pass forceRefresh: true after preferences
  /// change, since a stale cache would show outdated reasoning.
  ///
  /// The picks section is never left empty: while the AI answers (or if it
  /// fails) the app shows the last saved picks, or the built-in top matches.
  /// Picks that are already on screen are never removed by a failed request,
  /// and a failed request is retried a few times automatically.
  Future<void> loadAiRecommendations({
    bool forceRefresh = false,
    bool isRetry = false,
  }) async {
    // Ignore duplicate calls while one is already running.
    if (_aiRequestRunning && !forceRefresh) return;
    if (!isRetry) _aiRetryCount = 0;

    final myId = ++_aiRequestId;
    _aiRequestRunning = true;
    _aiRetryTimer?.cancel();

    try {
      if (!forceRefresh) {
        final cached = await _loadCachedAiPicks();
        if (myId != _aiRequestId) return; // a newer request took over
        if (cached != null) {
          aiPicks = cached;
          aiPicksAreFallback = false;
          return; // finally block notifies listeners
        }
      }

      final key = _shortlistKey();
      final shortlist = sortedByMatch.take(8).toList();

      // Nothing on screen yet: show the best thing available right away
      // (last saved picks, else the built-in top matches) while the AI works.
      if (aiPicks.isEmpty) {
        await _showBestAvailablePicks(myId, shortlist);
        if (myId != _aiRequestId) return;
      }
      loadingAiPicks = aiPicks.isEmpty;
      notifyListeners();

      final fresh = await AiRecommendationService.getRecommendations(
        profile: profile,
        shortlist: shortlist,
      );
      if (myId != _aiRequestId) return; // signed out or replaced meanwhile

      if (fresh.isNotEmpty) {
        aiPicks = fresh;
        aiPicksAreFallback = false;
        _aiRetryCount = 0;
        await _saveAiPicksToCache(fresh, key);
      } else {
        // The AI gave nothing. Whatever is on screen stays. If it is the
        // built-in list, rebuild it in case the profile just changed.
        if (aiPicksAreFallback) {
          aiPicks = AiRecommendationService.fallbackPicks(
              profile: profile, shortlist: shortlist);
          aiPicksAreFallback = aiPicks.isNotEmpty;
        }
        _scheduleAiRetry();
      }
    } finally {
      if (myId == _aiRequestId) {
        _aiRequestRunning = false;
        loadingAiPicks = false;
      }
      notifyListeners();
    }
  }

  /// Fills an empty picks section: the last saved AI picks if there are any
  /// (up to a week old), otherwise the built-in top matches.
  Future<void> _showBestAvailablePicks(
      int myId, List<Restaurant> shortlist) async {
    final saved = await _loadCachedAiPicks(
        requireSameShortlist: false, maxAge: _aiStaleMaxAge);
    if (myId != _aiRequestId) return;

    final usable = (saved ?? const <AiPick>[])
        .where((p) => restaurants.any((r) => r.id == p.restaurantId))
        .toList();
    if (usable.isNotEmpty) {
      aiPicks = usable;
      aiPicksAreFallback = false;
      return;
    }
    aiPicks = AiRecommendationService.fallbackPicks(
        profile: profile, shortlist: shortlist);
    aiPicksAreFallback = aiPicks.isNotEmpty;
  }

  /// Tries the AI again after a short wait (20 s, then 1 min, then 3 min).
  void _scheduleAiRetry() {
    if (!isLoggedIn || _aiRetryCount >= _aiRetryDelays.length) return;
    final delay = _aiRetryDelays[_aiRetryCount++];
    _aiRetryTimer?.cancel();
    _aiRetryTimer = Timer(delay, () {
      if (isLoggedIn) loadAiRecommendations(forceRefresh: true, isRetry: true);
    });
  }

  /// Shows the last saved picks straight away on app start (no network),
  /// even before the final ranking is known. They are re-checked later.
  Future<void> _showCachedAiPicksQuickly() async {
    final cached = await _loadCachedAiPicks(requireSameShortlist: false);
    if (cached != null && aiPicks.isEmpty) {
      aiPicks = cached;
      aiPicksAreFallback = false;
      notifyListeners();
    }
  }

  Future<List<AiPick>?> _loadCachedAiPicks(
      {bool requireSameShortlist = true, Duration? maxAge}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_aiCacheKey);
      if (raw == null) return null;
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final cachedAt = DateTime.tryParse(decoded['cachedAt'] ?? '');
      if (cachedAt == null) return null;
      if (DateTime.now().difference(cachedAt) > (maxAge ?? _aiCacheMaxAge)) {
        return null;
      }
      if (requireSameShortlist && decoded['key'] != _shortlistKey()) {
        return null;
      }
      return (decoded['picks'] as List)
          .map((e) => AiPick.fromJson(e as Map<String, dynamic>))
          .toList();
    } catch (_) {
      return null;
    }
  }

  Future<void> _saveAiPicksToCache(List<AiPick> picks, String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final data = {
        'cachedAt': DateTime.now().toIso8601String(),
        'key': key,
        'picks': picks.map((p) => p.toJson()).toList(),
      };
      await prefs.setString(_aiCacheKey, jsonEncode(data));
    } catch (_) {
      // Non-fatal — picks just won't be cached for next time.
    }
  }

  Future<void> _clearAiPicksCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_aiCacheKey);
    } catch (_) {}
  }

  int homeTabIndex = 0; // For You, Meal Plan, Saved, Profile

  // --- Appearance -----------------------------------------------------
  ThemeMode themeMode = ThemeMode.light;
  bool get isDarkMode => themeMode == ThemeMode.dark;

  void toggleTheme() {
    themeMode = isDarkMode ? ThemeMode.light : ThemeMode.dark;
    notifyListeners();
  }

  // --- Live location ------------------------------------------------
  double? userLat;
  double? userLng;
  bool locationDenied = false;

  /// Fetches the device's current GPS position (asking for permission
  /// if needed) and recomputes every restaurant's distance from it. If
  /// location can't be obtained for any reason, the existing estimated
  /// distances are left untouched.
  Future<void> refreshLocation() async {
    final pos = await LocationService.getCurrentLocation();
    if (pos == null) {
      locationDenied = true;
      notifyListeners();
      return;
    }
    userLat = pos.latitude;
    userLng = pos.longitude;
    locationDenied = false;
    for (final r in restaurants) {
      r.distanceKm = double.parse(
        LocationService.distanceKm(pos.latitude, pos.longitude, r.latitude, r.longitude)
            .toStringAsFixed(1),
      );
    }
    notifyListeners();
  }

  bool get isLoggedIn => FirebaseService.currentUid != null;

  void setHomeTab(int index) {
    homeTabIndex = index;
    notifyListeners();
  }

  // ------------------------------------------------------------------
  // Auth
  // ------------------------------------------------------------------

  /// Registers a new account via Firebase. Throws [ApiException] on
  /// failure (e.g. email already used, weak password, no internet) so
  /// the UI can show the message.
  Future<void> register({
    required String name,
    required String email,
    required String password,
  }) async {
    final result = await FirebaseService.register(name: name, email: email, password: password);
    profile.name = result['name'];
    profile.email = result['email'];
    // Brand-new account: nothing has been entered yet, so the placeholder
    // defaults must not count as real health data.
    missingHealthFields = ['age', 'height', 'weight'];
    _healthProfileLoaded = false;
    notifyListeners();
    startModerationWatch();
    // Not awaited: registering the push token must not delay the screen.
    NotificationService.registerTokenForCurrentUser().catchError((_) {});
  }

  Future<void> login({required String email, required String password}) async {
    final result = await FirebaseService.login(email: email, password: password);
    startModerationWatch();
    // Never let a previous account's plan linger while this one loads.
    mealPlan = [];
    planMessage = null;
    profile.name = result['name'];
    profile.email = result['email'];
    notifyListeners();
    // Not awaited: registering the push token must not delay sign-in.
    NotificationService.registerTokenForCurrentUser().catchError((_) {});

    // Load this account's own profile, saved places, meal plan and
    // moderation state at the same time (they don't depend on each other).
    await Future.wait([
      loadProfileFromServer(),
      loadSavedFromServer(),
      loadMealPlanFromServer(),
      loadMealHistoryFromServer(),
      loadModerationState(),
    ]);
  }

  /// Downloads users/{uid} and profiles/{uid} into [profile]. Also records
  /// which required health fields are missing, so the app can ask for them
  /// instead of calculating a target from placeholder defaults.
  Future<void> loadProfileFromServer() async {
    if (!isLoggedIn) return;
    try {
      // The two documents are independent, so read them together.
      final docs = await Future.wait([
        FirebaseService.fetchUserDoc(),
        FirebaseService.fetchProfileDoc(),
      ]);
      final userData = docs[0];
      final profileData = docs[1];

      if (userData != null) {
        profile.name = userData['name'] ?? profile.name;
        profile.email = userData['email'] ?? profile.email;
      }

      if (profileData != null) {
        profile.establishmentTypes =
            Set<String>.from(profileData['establishmentTypes'] ?? []);
        profile.cuisines = Set<String>.from(profileData['cuisines'] ?? []);
        profile.mealTypes = Set<String>.from(profileData['mealTypes'] ?? []);
        profile.spiciness =
            (profileData['spiciness'] as num?)?.toDouble() ?? profile.spiciness;
        profile.sweetness =
            (profileData['sweetness'] as num?)?.toDouble() ?? profile.sweetness;
        profile.maxBudget =
            (profileData['maxBudget'] as num?)?.toDouble() ?? profile.maxBudget;
        profile.dietaryRestrictions =
            Set<String>.from(profileData['dietaryRestrictions'] ?? []);
        profile.age = (profileData['age'] as num?)?.toInt() ?? profile.age;
        profile.heightCm =
            (profileData['heightCm'] as num?)?.toDouble() ?? profile.heightCm;
        profile.weightKg =
            (profileData['weightKg'] as num?)?.toDouble() ?? profile.weightKg;
        profile.sex = BiologicalSex.values.firstWhere(
          (e) => e.name == profileData['sex'],
          orElse: () => profile.sex,
        );
        profile.activityLevel = ActivityLevel.values.firstWhere(
          (e) => e.name == profileData['activityLevel'],
          orElse: () => profile.activityLevel,
        );
        profile.healthGoal = HealthGoal.values.firstWhere(
          (e) => e.name == profileData['healthGoal'],
          orElse: () => profile.healthGoal,
        );
        profile.goalWeightKg = (profileData['goalWeightKg'] as num?)?.toDouble();
        missingHealthFields = _findMissingHealthFields(profileData);
        _healthProfileLoaded = true;
      } else {
        missingHealthFields = ['age', 'height', 'weight'];
        _healthProfileLoaded = true;
      }
      // The match score now depends on the health goal and calorie target,
      // so refresh it as soon as the saved profile is known.
      MatchingEngine.recomputeAll(profile, restaurants);
      notifyListeners();
    } catch (_) {
      // Offline or Firebase unreachable. If we never managed to load the
      // saved profile, the age/height/weight are only placeholder defaults,
      // so never let them pass as real health data.
      if (!_healthProfileLoaded) {
        missingHealthFields = ['age', 'height', 'weight'];
        notifyListeners();
      }
    }
  }

  List<String> _findMissingHealthFields(Map<String, dynamic> data) {
    bool bad(dynamic v) => v is! num || v <= 0;
    return [
      if (bad(data['age'])) 'age',
      if (bad(data['heightCm'])) 'height',
      if (bad(data['weightKg'])) 'weight',
    ];
  }

  /// Called once at app startup. Firebase Auth silently keeps the user
  /// logged in across app restarts, but AppState.profile always starts as
  /// a fresh UserProfile() with placeholder defaults ("Juan Dela Cruz",
  /// default BMI, etc.) — nothing re-downloads the real saved profile
  /// unless this runs. Without it, a returning logged-in user sees the
  /// demo/placeholder data instead of their own, every time they reopen
  /// the app.
  ///
  /// Only quick, cache-first reads are awaited here, all at the same time.
  /// The slow work (server refresh, menu calories, meal plan generation,
  /// AI picks) runs in the background so the first screen appears fast.
  Future<void> loadCurrentUserIfLoggedIn() async {
    if (!isLoggedIn) return;
    if (!FirebaseService.isEmailVerified) {
      // Shouldn't normally happen (the app shows the Verify screen first),
      // but guards against an edge case.
      await logoutFromServer();
      return;
    }
    startModerationWatch();
    try {
      // If the user opened an email-change verification link, copy the
      // new address from Firebase Auth into their Firestore user doc.
      // Started now, awaited after the profile has loaded.
      final emailSync = FirebaseService.syncEmailFromAuth();

      // Last saved AI picks appear immediately (no network).
      _showCachedAiPicksQuickly();

      await Future.wait([
        loadProfileFromServer(),
        loadRestaurantsFromServer(),
        loadSavedFromServer(),
        loadMealPlanFromServer(),
        loadMealHistoryFromServer(),
        loadModerationState(),
      ]);

      // Not awaited: this needs the internet and must never hold up start-up.
      emailSync.then((changedEmail) {
        if (changedEmail != null) {
          profile.email = changedEmail;
          notifyListeners();
        }
      });

      // Not awaited: building a plan fetches every menu, so it must not
      // hold up the first screen.
      if (!hasAnyMeal || planIsStale) generateMealPlan();
    } catch (_) {
      // Offline or Firebase unreachable — keep whatever local state exists
      // rather than blocking app startup.
    }
  }

  Future<void> logoutFromServer() async {
    try {
      await FirebaseService.logout();
    } catch (_) {
      // Not fatal — we're resetting local state regardless.
    }
    resetForSignOut();
  }

  // ------------------------------------------------------------------
  // Profile sync — call after onboarding steps change profile fields.
  // ------------------------------------------------------------------

  Future<void> syncProfileToServer() async {
    if (!isLoggedIn) return;
    try {
      await FirebaseService.updateProfile(profile);
      // updateProfile writes every health field, so nothing is missing now.
      missingHealthFields = [];
      _healthProfileLoaded = true;
    } catch (_) {
      // Offline/Firebase unreachable — profile still lives locally.
    }
    // Preferences changed — recompute how well each restaurant fits.
    MatchingEngine.recomputeAll(profile, restaurants);
    notifyListeners();

    // Preferences changed — cached AI reasoning is now stale.
    await _clearAiPicksCache();
    loadAiRecommendations(forceRefresh: true);
  }

  // ------------------------------------------------------------------
  // Restaurants
  // ------------------------------------------------------------------

  bool _refreshingRestaurants = false;

  /// Tries to load restaurants from Firestore; falls back to the
  /// bundled sample data if that fails or the collection is empty
  /// (e.g. you haven't run the seed script yet).
  Future<void> loadRestaurantsFromServer() async {
    try {
      // Cache-first: instant on every launch after the first.
      final cached = await FirebaseService.fetchRestaurants();
      debugPrint('FETCHED COUNT: ${cached.length}');
      if (cached.isNotEmpty) _applyRestaurants(cached);
    } catch (e) {
      debugPrint('FETCH ERROR: $e');
    }
    MatchingEngine.recomputeAll(profile, restaurants);
    notifyListeners();

    // Not awaited on purpose: refresh from the server without blocking.
    _refreshRestaurantsInBackground();
  }

  Future<void> _refreshRestaurantsInBackground() async {
    // Skip if a refresh is already running (this used to pile up).
    if (_refreshingRestaurants) return;
    _refreshingRestaurants = true;
    try {
      final fresh = await FirebaseService.fetchRestaurants(forceServer: true);
      if (fresh.isNotEmpty) {
        _applyRestaurants(fresh);
        MatchingEngine.recomputeAll(profile, restaurants);
        notifyListeners();
      }
    } catch (e) {
      debugPrint('BACKGROUND REFRESH ERROR: $e');
    }

    // The menus' calories feed the health-goal part of the match score.
    await _refreshMenuCalories();
    _refreshingRestaurants = false;
  }

  /// Loads every restaurant's menu once and keeps the calories of its
  /// usable dishes on the Restaurant, so the match score can judge how well
  /// a restaurant suits the user's goal (for example, Lose weight). Needs
  /// no extra setup: it reuses the same query as the meal planner. If it
  /// fails, restaurants simply keep their score without the health part.
  Future<void> _refreshMenuCalories() async {
    try {
      final items = await _allMenuItems();
      final byRestaurant = <String, List<int>>{};
      for (final item in items) {
        if (!MatchingEngine.isUsable(item)) continue;
        byRestaurant.putIfAbsent(item.restaurantId, () => <int>[]).add(item.calories);
      }
      for (final r in restaurants) {
        r.menuCalories = byRestaurant[r.id] ?? <int>[];
      }
      MatchingEngine.recomputeAll(profile, restaurants);
      notifyListeners();

      // The ranking is final now. This reuses the saved picks when the
      // shortlist is unchanged, and only asks Gemini when it really changed.
      loadAiRecommendations();
    } catch (e) {
      debugPrint('MENU CALORIES ERROR: $e');
    }
  }

  /// Swaps in a new restaurant list while keeping what the app already
  /// knows locally (saved hearts, GPS distances and menu calories), so a
  /// background refresh doesn't visibly reset them.
  void _applyRestaurants(List<Restaurant> incoming) {
    final savedIds = {for (final r in restaurants) if (r.isSaved) r.id};
    final distanceById = {for (final r in restaurants) r.id: r.distanceKm};
    final caloriesById = {for (final r in restaurants) r.id: r.menuCalories};
    for (final r in incoming) {
      r.isSaved = savedIds.contains(r.id);
      if (userLat != null) {
        final d = distanceById[r.id];
        if (d != null) r.distanceKm = d;
      }
      final c = caloriesById[r.id];
      if (c != null) r.menuCalories = c;
    }
    restaurants = incoming;
  }

  void toggleSaved(String restaurantId) {
    final r = restaurants.firstWhere((r) => r.id == restaurantId);
    r.isSaved = !r.isSaved;
    notifyListeners();

    if (isLoggedIn) {
      FirebaseService.toggleSaved(restaurantId).catchError((_) => false);
    }
  }

  Future<void> loadSavedFromServer() async {
    if (!isLoggedIn) return;
    try {
      final ids = await FirebaseService.fetchSavedIds();
      for (final r in restaurants) {
        r.isSaved = ids.contains(r.id);
      }
      notifyListeners();
    } catch (_) {
      // Keep whatever local saved-state already exists.
    }
  }

  List<Restaurant> get savedRestaurants =>
      restaurants.where((r) => r.isSaved).toList();

  List<Restaurant> get sortedByMatch {
    final list = [...restaurants];
    list.sort((a, b) => b.matchPercent.compareTo(a.matchPercent));
    return list;
  }

  // ------------------------------------------------------------------
  // Meal plan
  // ------------------------------------------------------------------

  bool _isLocal(Restaurant r) =>
      LocationService.distanceKm(_tanauanLat, _tanauanLng, r.latitude, r.longitude) <=
      _localRadiusKm;

  /// Every network step of the meal planner gives up after this long, so a
  /// dead connection ends in a visible, recoverable message instead of an
  /// endless spinner.
  static const _networkTimeout = Duration(seconds: 15);

  // --- Short-lived menu cache ---------------------------------------------
  // Swapping, replacing and generating used to download every restaurant and
  // every menu item EVERY time. The data is now reused for a couple of
  // minutes. Confirming a swap (chooseOption) still re-checks fresh data.
  static const _menuCacheTtl = Duration(minutes: 2);

  List<MenuItem>? _menuItemsCache;
  DateTime? _menuItemsAt;
  _EligibleMenu? _eligibleCache;
  DateTime? _eligibleAt;

  bool _isFresh(DateTime? at) =>
      at != null && DateTime.now().difference(at) < _menuCacheTtl;

  /// Every available menu item, downloaded at most once per cache window.
  Future<List<MenuItem>> _allMenuItems({bool fresh = false}) async {
    if (!fresh && _menuItemsCache != null && _isFresh(_menuItemsAt)) {
      return _menuItemsCache!;
    }
    final items = await FirebaseService.fetchAllMenuItems();
    _menuItemsCache = items;
    _menuItemsAt = DateTime.now();
    return items;
  }

  void _clearMenuCache() {
    _menuItemsCache = null;
    _menuItemsAt = null;
    _eligibleCache = null;
    _eligibleAt = null;
  }

  /// Dietary tags found on the dishes the meal planner can use (visible,
  /// local, valid price and calories). Used by onboarding so diners can pick
  /// tags the admin added. Returns an empty list if menus can't be loaded.
  Future<List<String>> loadDietaryTagOptions() async {
    try {
      final menu = await _loadEligibleMenu();
      if (menu == null) return [];
      final byKey = <String, String>{};
      for (final item in menu.items) {
        for (final tag in item.dietaryTags) {
          final t = tag.trim();
          if (t.isEmpty) continue;
          byKey.putIfAbsent(t.toLowerCase(), () => t);
        }
      }
      return byKey.values.toList()
        ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    } catch (_) {
      return [];
    }
  }

  /// Fresh from Firestore: only restaurants that are visible AND local,
  /// and only their menu items that are available AND have a usable price
  /// and calorie value. Returns null if the data could not be loaded.
  /// Reuses a copy from the last couple of minutes unless [fresh] is true.
  Future<_EligibleMenu?> _loadEligibleMenu({bool fresh = false}) async {
    if (!fresh && _eligibleCache != null && _isFresh(_eligibleAt)) {
      return _eligibleCache;
    }
    try {
      final menu = await _fetchEligibleMenu(fresh: fresh).timeout(_networkTimeout);
      _eligibleCache = menu;
      _eligibleAt = DateTime.now();
      return menu;
    } catch (_) {
      return null;
    }
  }

  Future<_EligibleMenu> _fetchEligibleMenu({bool fresh = false}) async {
    // Prefer the server copy so a restaurant the admin just hid can't slip
    // through from a stale cache; fall back to the cache offline.
    List<Restaurant> fetched;
    try {
      fetched = await FirebaseService.fetchRestaurants(forceServer: true);
    } catch (_) {
      fetched = await FirebaseService.fetchRestaurants();
    }
    final local = fetched.where(_isLocal).toList();
    final localIds = {for (final r in local) r.id};

    // fetchAllMenuItems already drops items marked unavailable.
    final items = await _allMenuItems(fresh: fresh);
    final localItems =
        items.where((i) => localIds.contains(i.restaurantId)).toList();
    final usable = localItems.where(MatchingEngine.isUsable).toList();
    return _EligibleMenu(
      usable,
      {for (final r in local) r.id: r.name},
      localItems.length - usable.length,
    );
  }

  static String _skippedNote(int skipped) => skipped == 0
      ? ''
      : ' $skipped menu item(s) were skipped because their price or calories '
          'are missing or invalid.';

  // --- Meal plan generation ---------------------------------------------

  bool _generating = false;
  bool get isGenerating => _generating;

  /// Builds the 7-day meal plan from real Firestore menu items. Repeated
  /// calls while one is already running are ignored, so tapping "generate"
  /// several times can never create duplicate or interleaved plans.
  Future<void> generateMealPlan() async {
    if (_generating) return;
    _generating = true;
    notifyListeners();
    final watch = Stopwatch()..start();
    try {
      await _generateMealPlan();
    } finally {
      _generating = false;
      debugPrint('PLAN GENERATION: ${watch.elapsedMilliseconds} ms');
      notifyListeners();
    }
  }

  Future<void> _generateMealPlan() async {
    planMessage = null;

    if (!hasRequiredHealthData) {
      final what = missingHealthFields.isEmpty
          ? 'age, height and weight'
          : missingHealthFields.join(', ');
      planMessage = 'Complete your health profile ($what) so SARAP can '
          'calculate your calorie target.';
      ensureEmptyMealPlanIfNeeded();
      notifyListeners();
      return;
    }

    final menu = await _loadEligibleMenu();
    if (menu == null) {
      planMessage = 'Could not load menus. Check your connection and try again.';
      ensureEmptyMealPlanIfNeeded();
      notifyListeners();
      return;
    }

    final built =
        MatchingEngine.buildMealPlan(profile, menu.items, menu.namesById);
    final filled =
        built.fold<int>(0, (n, d) => n + d.meals.where((m) => m.isFilled).length);

    if (filled == 0) {
      final hadPlan = hasAnyMeal;
      planMessage = MatchingEngine.explainNoMatches(profile, menu.items) +
          (hadPlan ? ' Your previous plan was kept.' : '') +
          _skippedNote(menu.skipped);
      ensureEmptyMealPlanIfNeeded();
      notifyListeners();
      return; // do NOT overwrite the saved plan
    }

    // Save first, show second: a plan that failed to save is never
    // presented as the user's plan.
    if (isLoggedIn) {
      try {
        await FirebaseService.saveMealPlan(built).timeout(_networkTimeout);
      } catch (_) {
        planMessage = 'Could not save the new plan. Check your connection and '
            'try again — your previous plan was kept.';
        ensureEmptyMealPlanIfNeeded();
        notifyListeners();
        return;
      }
    }

    mealPlan = built;
    if (isLoggedIn) {
      FirebaseService.clearAllEatenTicks().catchError((_) {});
    }
    final emptySlots = built.length * MealSlot.values.length - filled;
    final note = _skippedNote(menu.skipped);
    if (emptySlots > 0) {
      planMessage = '$emptySlots meal slot(s) have no dish that fits your budget '
          'and dietary restrictions, so they were left empty.$note';
    } else if (note.isNotEmpty) {
      planMessage = note.trim();
    }
    notifyListeners();
  }

  static const _weekdayOrder = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];

  /// An empty plan for the next 7 days, starting today (no Firestore write).
  List<DayPlan> _emptyWeekFromToday() {
    final now = DateTime.now();
    return [
      for (var i = 0; i < 7; i++)
        () {
          final d = DateTime(now.year, now.month, now.day + i);
          return DayPlan(
            dayLabel: _weekdayOrder[d.weekday - 1],
            date: d,
            meals: MealSlot.values.map((s) => MealEntry(slot: s)).toList(),
          );
        }()
    ];
  }

  /// True when the saved plan should be replaced: it was saved without dates
  /// (older version), or its last day is already in the past.
  bool get planIsStale {
    if (mealPlan.isEmpty) return false;
    if (mealPlan.any((d) => d.date == null)) return true;
    final last = mealPlan.map((d) => d.date!).reduce((a, b) => a.isAfter(b) ? a : b);
    final now = DateTime.now();
    return last.isBefore(DateTime(now.year, now.month, now.day));
  }

  /// Rebuilds the plan from the saved slot documents, one day for each saved
  /// date, in date order. Any slot without a saved doc stays empty ("Tap to
  /// log..."), so nothing silently disappears.
  Future<void> loadMealPlanFromServer() async {
    if (!isLoggedIn) return;
    try {
      final entries = await FirebaseService.fetchMealPlanEntries();

      final byDay = <String, Map<MealSlot, MealEntry>>{};
      final dayDates = <String, DateTime>{};
      for (final e in entries) {
        final dayLabel = e['dayLabel'] as String?;
        if (dayLabel == null) continue;
        final slot = MealSlot.values.byName(e['slot']);
        final slots = byDay.putIfAbsent(dayLabel,
            () => {for (final s in MealSlot.values) s: MealEntry(slot: s)});
        final parsed = DateTime.tryParse((e['date'] ?? '').toString());
        if (parsed != null) {
          dayDates[dayLabel] = DateTime(parsed.year, parsed.month, parsed.day);
        }
        slots[slot] = MealEntry(
          slot: slot,
          dishName: e['dishName'],
          restaurantName: e['restaurantName'],
          calories: e['calories'] == null ? null : int.parse(e['calories'].toString()),
          servingSize: e['servingSize'] as String?, // NEW
        );
      }

      if (byDay.isEmpty) {
        mealPlan = _emptyWeekFromToday();
      } else {
        final labels = byDay.keys.toList();
        final allDated = labels.every(dayDates.containsKey);
        labels.sort((a, b) => allDated
            ? dayDates[a]!.compareTo(dayDates[b]!)
            : _weekdayOrder.indexOf(a).compareTo(_weekdayOrder.indexOf(b)));
        mealPlan = [
          for (final l in labels)
            DayPlan(
              dayLabel: l,
              date: dayDates[l],
              meals: [for (final s in MealSlot.values) byDay[l]![s]!],
            )
        ];
      }
      notifyListeners();
      await _loadEatenTicks();
    } catch (_) {
      // Keep whatever local meal plan already exists.
    }
  }

  /// Local-only empty plan for the next 7 days — no Firestore write.
  /// Used as a safety net if the meal plan tab is opened before/without
  /// being logged in, so the user still sees "Tap to log..." for every
  /// slot instead of a blank loading spinner.
  void ensureEmptyMealPlanIfNeeded() {
    if (mealPlan.isNotEmpty) return;
    mealPlan = _emptyWeekFromToday();
    notifyListeners();
  }

  // --- Calorie arithmetic -------------------------------------------------

  int get dailyTarget => hasRequiredHealthData ? profile.dailyCalorieTarget : 0;

  /// Target minus what the day already holds. Deliberately NOT clamped at
  /// zero: a negative value means the user is over target by that many kcal.
  int remainingFor(DayPlan day) => dailyTarget - day.totalCalories;

  static const _maxMealCalories = 10000;
  static bool _validCalories(int? c) =>
      c != null && c > 0 && c <= _maxMealCalories;

  // --- Writing one slot ---------------------------------------------------

  /// The single place a slot changes. The write goes to Firestore first and
  /// the on-screen state only changes after it succeeded, so a failed write
  /// never shows an unsaved meal as saved, and a retry can never count the
  /// calories twice (a slot is overwritten, never appended to).
  Future<bool> _commitSlot(
    int dayIndex,
    MealSlot slot, {
    required String? dishName,
    required String? restaurantName,
    required int? calories,
    String? servingSize, // NEW: what one serving is, when known
    String? source, // set only for meals the user chose on purpose
    MenuItem? item,
    Restaurant? restaurant,
  }) async {
    if (dayIndex < 0 || dayIndex >= mealPlan.length) return false;
    final day = mealPlan[dayIndex];
    final entry = day.meals.firstWhere((m) => m.slot == slot);
    final watch = Stopwatch()..start();

    if (isLoggedIn) {
      try {
        await FirebaseService.replaceMeal(
          dayLabel: day.dayLabel,
          date: day.dateKey.isEmpty ? null : day.dateKey,
          slot: slot,
          dishName: dishName,
          restaurantName: restaurantName,
          calories: calories,
          servingSize: servingSize, // NEW
        ).timeout(_networkTimeout);
      } catch (_) {
        planMessage = 'Could not save your change. Check your connection and '
            'try again — nothing was changed.';
        notifyListeners();
        return false;
      }
    }

    entry.dishName = dishName;
    entry.restaurantName = restaurantName;
    entry.calories = calories;
    entry.servingSize = servingSize; // NEW
    if (entry.eaten) {
      entry.eaten = false;
      if (isLoggedIn) {
        FirebaseService.deleteEatenTick(day.dayLabel, slot).catchError((_) {});
      }
    }
    if (source != null && dishName != null) {
      _recordMealChoice(
        dayLabel: day.dayLabel,
        date: day.dateKey.isEmpty ? null : day.dateKey,
        slot: slot,
        dishName: dishName,
        restaurantName: restaurantName,
        calories: calories,
        source: source,
        item: item,
        restaurant: restaurant,
      );
    }
    planMessage = null;
    debugPrint('SLOT COMMIT: ${watch.elapsedMilliseconds} ms');
    notifyListeners();
    // A meal the diner chose or logged on purpose counts as eaten right away,
    // so there is nothing to tick. Meals the app generates stay unticked. If
    // this save fails, the meal is still saved and can be ticked by hand.
    if (source != null && dishName != null && isLoggedIn) {
      setMealEaten(dayIndex, slot, true).catchError((_) => null);
    }
    return true;
  }

  // --- What the user chose (feeds suggestions and the admin analytics) ---

  Restaurant? _restaurantById(String id) {
    for (final r in restaurants) {
      if (r.id == id) return r;
    }
    return null;
  }

  Restaurant? _restaurantByName(String name) {
    for (final r in restaurants) {
      if (r.name == name) return r;
    }
    return null;
  }

  void _recordMealChoice({
    required String dayLabel,
    String? date,
    required MealSlot slot,
    required String dishName,
    required String? restaurantName,
    required int? calories,
    required String source,
    MenuItem? item,
    Restaurant? restaurant,
  }) {
    final homeCooked = restaurantName == 'Home-cooked';
    final r = restaurant ??
        ((restaurantName == null || homeCooked)
            ? null
            : _restaurantByName(restaurantName));
    final choice = MealChoice(
      dishName: dishName,
      restaurantId: r?.id ?? item?.restaurantId,
      restaurantName: restaurantName,
      cuisine: r?.cuisine,
      dietaryTags: item?.dietaryTags ?? const <String>[],
      calories: calories ?? 0,
      slot: slot,
      dayLabel: dayLabel,
      date: date,
      source: source,
      homeCooked: homeCooked,
    );
    profile.taste.add(choice);
    MatchingEngine.recomputeAll(profile, restaurants);
    // Saved in the background: a failed save never blocks the meal plan.
    FirebaseService.logMealChoice(choice).catchError((_) {});
  }

  /// Loads this user's recent choices so suggestions can use them.
  Future<void> loadMealHistoryFromServer() async {
    if (!isLoggedIn) return;
    try {
      final list = await FirebaseService.fetchMealHistory();
      profile.taste.clear();
      for (final c in list.reversed) {
        if (c.source == 'eaten') continue;
        profile.taste.add(c);
      }
      MatchingEngine.recomputeAll(profile, restaurants);
      notifyListeners();
    } catch (_) {
      // Offline or blocked: suggestions simply work without history.
    }
  }

  /// Swaps one slot for another random eligible dish. If nothing else
  /// qualifies the slot is left as it was.
  Future<void> replaceMeal(int dayIndex, MealSlot slot) async {
    if (!hasRequiredHealthData) {
      planMessage = 'Complete your health profile so SARAP can calculate '
          'your calorie target.';
      notifyListeners();
      return;
    }

    final menu = await _loadEligibleMenu();
    if (menu == null) {
      planMessage = 'Could not load menus. Check your connection and try again.';
      notifyListeners();
      return;
    }

    final day = mealPlan[dayIndex];
    final entry = day.meals.firstWhere((m) => m.slot == slot);
    final alt = MatchingEngine.pickForSlot(
      profile,
      menu.items,
      menu.namesById,
      slot,
      excludeDish: entry.dishName,
    );

    if (alt == null) {
      planMessage = 'No other dish fits your budget and dietary restrictions '
          'for ${slot.label.toLowerCase()}.';
      notifyListeners();
      return;
    }

    await _commitSlot(dayIndex, slot,
        dishName: alt.dishName,
        restaurantName: alt.restaurantName,
        calories: alt.calories,
        servingSize: alt.servingSize); // NEW
  }

  /// Manually sets a meal slot's contents — used by the "log what I ate"
  /// edit sheet, for both restaurant meals and home-cooked meals.
  /// Returns false (with [planMessage] set) if the input is invalid or the
  /// save failed.
  Future<bool> setMeal(
    int dayIndex,
    MealSlot slot, {
    required String dishName,
    required String restaurantName,
    required int calories,
  }) async {
    if (dishName.trim().isEmpty || !_validCalories(calories)) {
      planMessage = 'Enter a dish name and calories between 1 and '
          '$_maxMealCalories.';
      notifyListeners();
      return false;
    }
    return _commitSlot(dayIndex, slot,
        dishName: dishName.trim(),
        restaurantName: restaurantName,
        calories: calories,
        source: 'manual');
  }

  /// Clears a meal slot back to empty.
  Future<bool> clearMeal(int dayIndex, MealSlot slot) =>
      _commitSlot(dayIndex, slot,
          dishName: null, restaurantName: null, calories: null);

  // --- "I ate this" tick ----------------------------------------------------

  Future<void> _loadEatenTicks() async {
    try {
      final ticks = await FirebaseService.fetchEatenTicks();
      for (final tick in ticks) {
        final dayIndex =
            mealPlan.indexWhere((day) => day.dayLabel == tick['dayLabel']);
        if (dayIndex < 0) continue;

        for (final meal in mealPlan[dayIndex].meals) {
          if (meal.slot.name == tick['slot'] &&
              meal.isFilled &&
              meal.dishName == tick['dishName']) {
            meal.eaten = true;
          }
        }
      }
      notifyListeners();
    } catch (_) {
      // Offline: ticks simply do not show until the next load.
    }
  }

  Future<String?> setMealEaten(
      int dayIndex, MealSlot slot, bool eaten) async {
    if (dayIndex < 0 || dayIndex >= mealPlan.length) {
      return 'The meal plan is not ready yet.';
    }

    final day = mealPlan[dayIndex];
    final entry = day.meals.firstWhere((meal) => meal.slot == slot);
    if (!entry.isFilled) return 'Pick a meal first.';
    if (entry.eaten == eaten) return null;

    if (isLoggedIn) {
      try {
        if (eaten) {
          final restaurantName = entry.restaurantName;
          final homeCooked = restaurantName == 'Home-cooked';
          final restaurant = (restaurantName == null || homeCooked)
              ? null
              : _restaurantByName(restaurantName);

          final choice = MealChoice(
            dishName: entry.dishName!,
            restaurantId: restaurant?.id,
            restaurantName: restaurantName,
            cuisine: restaurant?.cuisine,
            calories: entry.calories ?? 0,
            slot: slot,
            dayLabel: day.dayLabel,
            date: day.dateKey.isEmpty ? null : day.dateKey,
            source: 'eaten',
            homeCooked: homeCooked,
          );

          await FirebaseService.markMealEaten(
            dayLabel: day.dayLabel,
            slot: slot,
            choice: choice,
          ).timeout(_networkTimeout);
        } else {
          await FirebaseService
              .unmarkMealEaten(day.dayLabel, slot)
              .timeout(_networkTimeout);
        }
      } catch (_) {
        return 'Could not save that. Check your connection and try again.';
      }
    }

    entry.eaten = eaten;
    notifyListeners();
    return null;
  }

  // --- Swap / empty-slot pickers -------------------------------------------

  /// Assumption pending clarification MP-CL-01: a swap candidate may differ
  /// from the current dish by at most this fraction of its calories
  /// (400 kcal lunch -> 450 kcal replacement is +12.5%, so it qualifies).
  /// The value lives in MatchingEngine.swapCalorieTolerance.

  /// Dishes the user may pick for [slot] on [dayIndex].
  ///  - Filled slot  -> swap: other eligible dishes within the calorie range.
  ///  - Empty slot   -> only dishes that fit the day's remaining calories
  ///                    (a dish equal to the allowance is accepted).
  /// Uses menu data from the last couple of minutes (instant) unless
  /// [fresh] is true: local, visible, available, budget- and diet-compliant,
  /// with a valid price and calorie value.
  Future<OptionResult> loadOptions(int dayIndex, MealSlot slot,
      {bool fresh = false}) async {
    if (!hasRequiredHealthData) {
      return OptionResult(const [],
          'Complete your health profile first so SARAP can calculate your '
          'calorie target.',
          failed: true);
    }
    if (dayIndex < 0 || dayIndex >= mealPlan.length) {
      return OptionResult(const [], 'The meal plan is not ready yet.',
          failed: true);
    }

    final menu = await _loadEligibleMenu(fresh: fresh);
    if (menu == null) {
      return OptionResult(const [],
          'Could not load menus. Check your connection and try again.',
          failed: true);
    }

    final day = mealPlan[dayIndex];
    final entry = day.meals.firstWhere((m) => m.slot == slot);
    final slotName = slot.label.toLowerCase();
    final isSwap = entry.isFilled;
    final skipped = _skippedNote(menu.skipped);

    List<MenuItem> found;
    String? emptyMsg;
    int? allowance;
    int reference;

    if (isSwap) {
      final current = entry.calories ?? 0;
      reference = current;
      final tol = (current * MatchingEngine.swapCalorieTolerance).round();
      found = MatchingEngine.eligibleForSlot(
        profile,
        menu.items,
        slot,
        minCalories: current - tol,
        maxCalories: current + tol,
        excludeDish: entry.dishName,
      );
      emptyMsg = 'No other dish fits your budget, dietary restrictions and '
          'calorie range for $slotName. Your current meal was kept.$skipped';
    } else {
      allowance = remainingFor(day);
      reference = allowance;
      if (allowance <= 0) {
        return OptionResult(
          const [],
          'No calories left for ${day.dayLabel} ($allowance kcal remaining), '
          'so no $slotName dish can be suggested without going over your target.',
          allowance: allowance,
        );
      }
      found = MatchingEngine.eligibleForSlot(profile, menu.items, slot,
          maxCalories: allowance);
      if (found.isEmpty) {
        final anyFit = MatchingEngine.eligibleForSlot(profile, menu.items, slot);
        emptyMsg = anyFit.isEmpty
            ? MatchingEngine.explainNoMatches(profile, menu.items) + skipped
            : 'No $slotName dish fits within your remaining $allowance kcal.'
                '$skipped';
      }
    }

    found.sort((a, b) => (a.calories - reference)
        .abs()
        .compareTo((b.calories - reference).abs()));

    final options = [
      for (final i in found)
        MealOption(i, menu.namesById[i.restaurantId] ?? 'Unknown')
    ];
    return OptionResult(options, options.isEmpty ? emptyMsg : null,
        isSwap: isSwap, allowance: allowance);
  }

  /// Commits the user's pick. The options are re-checked against FRESH data
  /// first, so a dish that was hidden or changed while the picker was open
  /// is rejected and the original meal stays untouched.
  /// Returns null on success, otherwise a message to show.
  Future<String?> chooseOption(
      int dayIndex, MealSlot slot, MealOption option) async {
    final fresh = await loadOptions(dayIndex, slot, fresh: true);
    if (fresh.failed) return fresh.message;

    final match = fresh.options.where((o) => o.item.id == option.item.id);
    if (match.isEmpty) {
      return 'That dish is no longer available or no longer fits. '
          'The list was refreshed — please choose again.';
    }
    final chosen = match.first;
    final ok = await _commitSlot(dayIndex, slot,
        dishName: chosen.item.name,
        restaurantName: chosen.restaurantName,
        calories: chosen.item.calories,
        servingSize: chosen.item.servingSize, // NEW
        source: 'picked',
        item: chosen.item,
        restaurant: _restaurantById(chosen.item.restaurantId));
    return ok ? null : planMessage;
  }

  /// Adds a dish discovered on a restaurant page to a chosen day and slot.
  /// Applies the same rules as the planner: local, valid price/calories,
  /// budget, dietary restrictions, and the day's remaining calories.
  /// Returns null on success, otherwise a message to show.
  Future<String?> addMenuItemToPlan(
    MenuItem item,
    Restaurant restaurant,
    int dayIndex,
    MealSlot slot,
  ) async {
    if (!hasRequiredHealthData) {
      return 'Complete your health profile first so SARAP can calculate '
          'your calorie target.';
    }
    ensureEmptyMealPlanIfNeeded();
    if (dayIndex < 0 || dayIndex >= mealPlan.length) {
      return 'The meal plan is not ready yet.';
    }
    if (!_isLocal(restaurant)) {
      return 'Only restaurants in Tanauan City can be added to your plan.';
    }
    if (!MatchingEngine.isUsable(item)) {
      return 'This dish has no valid price or calories, so it cannot be planned.';
    }
    if (!MatchingEngine.fitsProfile(profile, item)) {
      return 'This dish does not fit your budget or dietary restrictions.';
    }

    final day = mealPlan[dayIndex];
    final entry = day.meals.firstWhere((m) => m.slot == slot);
    final allowance = remainingFor(day) + (entry.calories ?? 0);
    if (item.calories > allowance) {
      return 'This dish (${item.calories} kcal) is more than the '
          '${allowance < 0 ? 0 : allowance} kcal left for ${day.dayLabel}.';
    }

    final ok = await _commitSlot(dayIndex, slot,
        dishName: item.name,
        restaurantName: restaurant.name,
        calories: item.calories,
        servingSize: item.servingSize, // NEW
        source: 'restaurant_page',
        item: item,
        restaurant: restaurant);
    return ok ? null : planMessage;
  }

  void resetForSignOut() {
    stopModerationWatch();
    profile = UserProfile();
    mealPlan = [];
    planMessage = null;
    missingHealthFields = [];
    _healthProfileLoaded = false;
    aiPicks = [];
    aiPicksAreFallback = false;
    _aiRetryTimer?.cancel();
    _aiRetryCount = 0;
    // Cancel any AI request still running so it cannot bring picks back.
    _aiRequestId++;
    _aiRequestRunning = false;
    loadingAiPicks = false;
    homeTabIndex = 0;
    strikes = 0;
    bannedUntil = null;
    accountDisabled = false;
    disabledReason = null;
    _clearMenuCache();
    for (final r in restaurants) {
      r.isSaved = false;
    }
    MatchingEngine.recomputeAll(profile, restaurants);
    notifyListeners();
    _clearAiPicksCache();
  }

  void refresh() => notifyListeners();
}

/// Menu items that are allowed in a plan (active, available, from visible
/// local restaurants, with a valid price and calories) plus the restaurant
/// names to display for them. [skipped] counts local items that were left
/// out because their price or calories were missing or invalid.
class _EligibleMenu {
  final List<MenuItem> items;
  final Map<String, String> namesById;
  final int skipped;
  _EligibleMenu(this.items, this.namesById, this.skipped);
}

/// One dish the user can pick for a slot, with its restaurant's name.
class MealOption {
  final MenuItem item;
  final String restaurantName;
  MealOption(this.item, this.restaurantName);
}

/// What the swap / empty-slot picker should show.
class OptionResult {
  final List<MealOption> options;

  /// Why [options] is empty (or why loading failed). Null when there are options.
  final String? message;

  /// True when the options could not be loaded at all (offline, incomplete
  /// profile) as opposed to "loaded fine, nothing fits".
  final bool failed;

  /// True when the slot already had a meal (swap), false for an empty slot.
  final bool isSwap;

  /// Calories left for the day (empty-slot mode only).
  final int? allowance;

  OptionResult(this.options, this.message,
      {this.failed = false, this.isSwap = false, this.allowance});
}