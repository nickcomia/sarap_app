import 'dart:io';
import 'dart:typed_data';
import 'cache_first.dart';
import 'package:firebase_auth/firebase_auth.dart' as fb_auth;
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models.dart';
import '../mock_data.dart';

/// Thrown on any auth/database failure with a message safe to show the
/// user directly (kept as the same name/shape the app previously used
/// for the PHP backend, so screens didn't need to change).
class ApiException implements Exception {
  final String message;
  ApiException(this.message);
  @override
  String toString() => message;
}

/// Result of recording a moderation violation for the signed-in user.
class ViolationOutcome {
  final int strikes;
  final DateTime? bannedUntil;
  final bool disabled;
  final String message; // safe to show the user

  ViolationOutcome({
    required this.strikes,
    required this.bannedUntil,
    required this.disabled,
    required this.message,
  });
}

/// Wraps Firebase Authentication + Cloud Firestore. Data layout:
///
///   users/{uid}                 -> { name, email, createdAt,
///                                    strikes, bannedUntil, status, ... }
///   profiles/{uid}               -> onboarding + health profile fields
///   restaurants/{restaurantId}   -> sample Tanauan City restaurants
///                                   (cuisine: main cuisine text;
///                                   cuisines: extra cuisines list, optional;
///                                   weekSchedule: { "1": {status,
///                                   periods:[{opens, closes}], opens, closes}, ... }
///                                   1 = Monday ... 7 = Sunday; status is
///                                   "open", "closed" or "open24"; a missing
///                                   day is closed)
///   reviews/{autoId}             -> user reviews (pending/approved/rejected)
///   moderationActions/{id}       -> audit trail of warnings, bans, disables
///   users/{uid}/saved/{restaurantId}     -> bookmark marker docs
///   users/{uid}/mealPlan/{day_slot}      -> one doc per meal slot
class FirebaseService {
  static final _auth = fb_auth.FirebaseAuth.instance;
  static final _db = FirebaseFirestore.instance;
  static final _storage = FirebaseStorage.instance;

  static String? get currentUid => _auth.currentUser?.uid;
  static String? get currentEmail => _auth.currentUser?.email;

  // ------------------------------------------------------------------
  // Auth
  // ------------------------------------------------------------------

  static Future<Map<String, dynamic>> register({
    required String name,
    required String email,
    required String password,
  }) async {
    try {
      final cred = await _auth.createUserWithEmailAndPassword(email: email, password: password);
      final uid = cred.user!.uid;
      await cred.user!.updateDisplayName(name);
      await cred.user!.sendEmailVerification();

      await _db.collection('users').doc(uid).set({
        'name': name,
        'email': email,
        'createdAt': FieldValue.serverTimestamp(),
      });
      // Default profile row the app fills in as onboarding progresses.
      await _db.collection('profiles').doc(uid).set(_defaultProfileMap());
      _cacheOnboarding(uid, false);

      return {'userId': uid, 'name': name, 'email': email};
    } on fb_auth.FirebaseAuthException catch (e) {
      throw ApiException(_friendlyAuthError(e));
    }
  }

  static Future<Map<String, dynamic>> login({
    required String email,
    required String password,
  }) async {
    try {
      final cred = await _auth.signInWithEmailAndPassword(email: email, password: password);

      // Do NOT resend the email or sign out here: the app shows the Verify
      // screen, which has its own resend button with a cool-down. Sending a
      // new email on every login attempt is what triggers Firebase's
      // "blocked all requests from this device" error.
      if (!isEmailVerified) {
        throw ApiException(
          'Please verify your email first. Check your inbox and spam folder.',
        );
      }

      final uid = cred.user!.uid;
      final doc = await _db.collection('users').doc(uid).get();
      final data = doc.data() ?? {};
      return {
        'userId': uid,
        'name': data['name'] ?? cred.user!.displayName ?? '',
        'email': data['email'] ?? email,
      };
    } on fb_auth.FirebaseAuthException catch (e) {
      throw ApiException(_friendlyAuthError(e));
    }
  }

  static Future<void> logout() async => _auth.signOut();

  /// Writes/updates the users/{uid} doc for a Google Sign-In account.
  /// Google's flow never calls register(), so without this, cold-start
  /// rehydration (fetchUserDoc) finds nothing and falls back to defaults.
  /// Safe to call on every Google sign-in (new or returning) — merge:true
  /// means it won't clobber anything else already there.
  ///
  /// Also creates the profiles/{uid} doc for first-time Google users, with
  /// onboardingCompleted = false, so onboarding is enforced for them.
  static Future<void> syncGoogleUserDoc({
    required String name,
    required String email,
  }) async {
    final uid = currentUid;
    if (uid == null) return;
    await _db.collection('users').doc(uid).set({
      'name': name,
      'email': email,
      'createdAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    final profileRef = _db.collection('profiles').doc(uid);
    if (!(await profileRef.get()).exists) {
      await profileRef.set(_defaultProfileMap());
    }
  }

  /// Whether the currently signed-in user's email is verified. Returns
  /// true for providers that don't need this check (e.g. there's no
  /// signed-in user at all — caller should check isLoggedIn separately).
  static bool get isEmailVerified {
    final user = _auth.currentUser;
    if (user == null) return false;
    // Only email/password accounts need email verification. Google and
    // Facebook accounts are already verified by the provider (Facebook
    // users otherwise show emailVerified == false and would be signed
    // out on every app start).
    final usesPassword =
        user.providerData.any((p) => p.providerId == 'password');
    return !usesPassword || user.emailVerified;
  }

  /// Resends Firebase's built-in email verification link to the current
  /// user. No-op if already verified or not logged in.
  static Future<void> resendVerificationEmail() async {
    final user = _auth.currentUser;
    if (user == null || user.emailVerified) return;
    try {
      await user.sendEmailVerification();
    } on fb_auth.FirebaseAuthException catch (e) {
      throw ApiException(_friendlyAuthError(e));
    }
  }

  /// Refreshes the account from the server and says whether the email is
  /// verified now. Used by the Verify screen.
  static Future<bool> checkEmailVerified() async {
    final user = _auth.currentUser;
    if (user == null) return false;
    await user.reload();
    return _auth.currentUser?.emailVerified ?? false;
  }

  /// Sends Firebase's built-in password reset email. Throws [ApiException]
  /// only for a malformed email address — deliberately does NOT distinguish
  /// "no account found" from "email sent", so the UI can show one generic
  /// message and avoid revealing whether an email is registered.
  static Future<void> sendPasswordResetEmail(String email) async {
    try {
      await _auth.sendPasswordResetEmail(email: email);
    } on fb_auth.FirebaseAuthException catch (e) {
      if (e.code == 'invalid-email') {
        throw ApiException('Enter a valid email address');
      }
      // user-not-found, etc. — silently succeed from the caller's view.
    }
  }

  /// Starts an email change. Re-checks the current password first (Firebase
  /// requires a recent sign-in for this), then sends a verification link to
  /// the NEW address. The account's email only changes once that link is
  /// opened. Throws [ApiException] with a message safe to show the user.
  static Future<void> requestEmailChange({
    required String newEmail,
    required String currentPassword,
  }) async {
    final user = _auth.currentUser;
    final oldEmail = user?.email;
    if (user == null || oldEmail == null) {
      throw ApiException('You are not signed in');
    }
    try {
      final cred = fb_auth.EmailAuthProvider.credential(
        email: oldEmail,
        password: currentPassword,
      );
      await user.reauthenticateWithCredential(cred);
      await user.verifyBeforeUpdateEmail(newEmail);
    } on fb_auth.FirebaseAuthException catch (e) {
      if (e.code == 'wrong-password' || e.code == 'invalid-credential') {
        throw ApiException('Your current password is incorrect');
      }
      if (e.code == 'too-many-requests') {
        throw ApiException('Too many attempts — please try again later');
      }
      throw ApiException(_friendlyAuthError(e));
    }
  }

  /// Call on app start: if the user opened the verification link, Firebase
  /// Auth now has the new email but users/{uid} still has the old one. This
  /// refreshes the auth user and copies the new email into Firestore.
  /// Returns the new email if it changed, otherwise null. Never throws.
  static Future<String?> syncEmailFromAuth() async {
    try {
      final user = _auth.currentUser;
      if (user == null) return null;
      await user.reload();
      final fresh = _auth.currentUser?.email;
      if (fresh == null) return null;
      final doc = await _db.collection('users').doc(user.uid).get();
      if (doc.data()?['email'] == fresh) return null;
      await _db
          .collection('users')
          .doc(user.uid)
          .set({'email': fresh}, SetOptions(merge: true));
      return fresh;
    } catch (_) {
      return null;
    }
  }

  // ------------------------------------------------------------------
  // Profile
  // ------------------------------------------------------------------

  static Future<void> updateProfile(UserProfile profile) async {
    final uid = currentUid;
    if (uid == null) return;
    await _db.collection('profiles').doc(uid).set({
      'establishmentTypes': profile.establishmentTypes.toList(),
      'cuisines': profile.cuisines.toList(),
      'mealTypes': profile.mealTypes.toList(),
      'spiciness': profile.spiciness,
      'sweetness': profile.sweetness,
      'maxBudget': profile.maxBudget,
      'dietaryRestrictions': profile.dietaryRestrictions.toList(),
      'age': profile.age,
      'heightCm': profile.heightCm,
      'weightKg': profile.weightKg,
      'sex': profile.sex.name,
      'activityLevel': profile.activityLevel.name,
      'healthGoal': profile.healthGoal.name,
      'goalWeightKg': profile.goalWeightKg,
    }, SetOptions(merge: true));
  }

  /// Fetches the users/{uid} doc (name, email) for the currently logged-in
  /// account — used on cold app start to rehydrate the real profile instead
  /// of showing UserProfile()'s placeholder defaults.
  static Future<Map<String, dynamic>?> fetchUserDoc() async {
    final uid = currentUid;
    if (uid == null) return null;
    final doc = await getDocCacheFirst(_db.collection('users').doc(uid));
    return doc.data();
  }

  /// Fetches the profiles/{uid} doc (onboarding + health fields) for the
  /// currently logged-in account — same cold-start rehydration purpose.
  static Future<Map<String, dynamic>?> fetchProfileDoc() async {
    final uid = currentUid;
    if (uid == null) return null;
    final doc = await getDocCacheFirst(_db.collection('profiles').doc(uid));
    return doc.data();
  }

  /// Whether the signed-in user has finished the onboarding flow.
  /// Reads straight from the server (not the cache) so the answer is
  /// always current. Accounts created before this flag existed have no
  /// 'onboardingCompleted' field and count as completed.
  static Future<bool> isOnboardingComplete() async {
    final uid = currentUid;
    if (uid == null) return false;
    final doc = await _db.collection('profiles').doc(uid).get();
    // A missing doc means a brand-new account.
    final done = doc.exists && doc.data()?['onboardingCompleted'] != false;
    _cacheOnboarding(uid, done);
    return done;
  }

  /// The onboarding answer saved on THIS device the last time it was known,
  /// or null if never saved. Instant and works without internet, so the app
  /// can pick its first screen without waiting for the network.
  static Future<bool?> cachedOnboardingComplete() async {
    final uid = currentUid;
    if (uid == null) return null;
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool('onboarding_done_$uid');
    } catch (_) {
      return null;
    }
  }

  static Future<void> _cacheOnboarding(String uid, bool done) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('onboarding_done_$uid', done);
    } catch (_) {}
  }

  /// Call when the user finishes the last onboarding step.
  static Future<void> markOnboardingComplete() async {
    final uid = currentUid;
    if (uid == null) return;
    await _db
        .collection('profiles')
        .doc(uid)
        .set({'onboardingCompleted': true}, SetOptions(merge: true));
    _cacheOnboarding(uid, true);
  }

  static Map<String, dynamic> _defaultProfileMap() => {
        'establishmentTypes': [],
        'cuisines': [],
        'mealTypes': [],
        'spiciness': 1,
        'sweetness': 1,
        'maxBudget': 150,
        'dietaryRestrictions': [],
        'age': 21,
        'heightCm': 165,
        'weightKg': 60,
        'sex': 'notSaid',
        'activityLevel': 'moderate',
        'healthGoal': 'maintain',
        'onboardingCompleted': false,
      };

  // ------------------------------------------------------------------
  // Restaurants
  // ------------------------------------------------------------------

  static Future<List<Restaurant>> fetchRestaurants({
    bool forceServer = false, // kept so existing callers still compile
    bool includeUnavailable = false,
  }) async {
    // Cache-first unless the caller asks for the server copy: the first
    // paint is instant, and AppState refreshes from the server afterwards.
    // (forceServer used to be ignored, so every call waited on the network.)
    if (!forceServer) {
      try {
        final cached = await _db
            .collection('restaurants')
            .get(const GetOptions(source: Source.cache));
        if (cached.docs.isNotEmpty) {
          return cached.docs
              .where((d) => includeUnavailable || d.data()['available'] != false)
              .map(_restaurantFromDoc)
              .toList();
        }
      } catch (_) {
        // Nothing cached yet (first launch): fall through to the server.
      }
    }

    final snap = await _db.collection('restaurants').get();

    if (snap.docs.isEmpty) {
      // First run: seed the bundled sample data, then read it back.
      await _seedRestaurants();
      final reseeded = await _db.collection('restaurants').get();
      return reseeded.docs
          .where((d) => includeUnavailable || d.data()['available'] != false)
          .map(_restaurantFromDoc)
          .toList();
    }

    return snap.docs
        .where((d) => includeUnavailable || d.data()['available'] != false)
        .map(_restaurantFromDoc)
        .toList();
  }

  static Restaurant _restaurantFromDoc(QueryDocumentSnapshot<Map<String, dynamic>> d) {
    final r = d.data();
    return Restaurant(
      id: d.id,
      name: r['name'] ?? '',
      type: r['type'] ?? '',
      cuisine: r['cuisine'] ?? '',
      cuisines: _asStringList(r['cuisines']),
      distanceKm: (r['distanceKm'] as num?)?.toDouble() ?? 0,
      matchPercent: (r['matchPercent'] as num?)?.toInt() ?? 0,
      priceRange: r['priceRange'] ?? '₱',
      priceMin: (r['priceMin'] as num?)?.toDouble(),
      priceMax: (r['priceMax'] as num?)?.toDouble(),
      rating: (r['rating'] as num?)?.toDouble() ?? 0,
      address: r['address'] ?? '',
      description: r['description'] ?? '',
      tags: List<String>.from(r['tags'] ?? []),
      accentColorValue: (r['accentColorValue'] as num?)?.toInt() ?? 0xFFFFB199,
      latitude: (r['latitude'] as num?)?.toDouble() ?? 14.0863,
      longitude: (r['longitude'] as num?)?.toDouble() ?? 121.1497,
      imageUrl: r['imageUrl'],
      dayHours: _weekScheduleFromData(r),
    );
  }

  static Future<void> _seedRestaurants() async {
    final batch = _db.batch();
    for (final r in MockData.restaurants()) {
      batch.set(_db.collection('restaurants').doc(r.id), {
        'name': r.name,
        'type': r.type,
        'cuisine': r.cuisine,
        'cuisines': r.cuisines,
        'distanceKm': r.distanceKm,
        'matchPercent': r.matchPercent,
        'priceRange': r.priceRange,
        'priceMin': r.priceMin,
        'priceMax': r.priceMax,
        'rating': r.rating,
        'address': r.address,
        'description': r.description,
        'tags': r.tags,
        'accentColorValue': r.accentColorValue,
        'latitude': r.latitude,
        'longitude': r.longitude,
        'imageUrl': r.imageUrl,
      });
    }
    await batch.commit();
  }

  // ------------------------------------------------------------------
  // Admin: add real restaurants & menu items (with photos)
  // ------------------------------------------------------------------

  /// Uploads a photo file to Firebase Storage under [folder] and returns
  /// its public download URL. Used for both restaurant cover photos and
  /// individual menu item photos.
  static Future<String> uploadImage(File file, String folder) async {
    final fileName = '${DateTime.now().millisecondsSinceEpoch}.jpg';
    final ref = _storage.ref().child('$folder/$fileName');
    await ref.putFile(file);
    return await ref.getDownloadURL();
  }

  /// Same as uploadImage, but takes raw bytes so it also works on web
  /// (dart:io File is not available in browsers).
  static Future<String> uploadImageBytes(Uint8List bytes, String folder) async {
    final fileName = '${DateTime.now().millisecondsSinceEpoch}.jpg';
    final ref = _storage.ref().child('$folder/$fileName');
    await ref.putData(bytes, SettableMetadata(contentType: 'image/jpeg'));
    return await ref.getDownloadURL();
  }

  /// Creates a brand-new restaurant document (used by the in-app admin
  /// "Add restaurant" screen). Returns the new restaurant's id.
  static Future<String> addRestaurant({
    required String name,
    required String type,
    required String cuisine,
    // Extra cuisines besides the main one, e.g. ['Silog meals', 'Comfort food'].
    List<String> cuisines = const [],
    String? priceRange, // optional: derived from priceMin/priceMax when given
    num? priceMin, // lowest dish price in PHP (int or double)
    num? priceMax, // highest dish price in PHP (int or double)
    required double rating,
    required String address,
    required String description,
    required List<String> tags,
    required double latitude,
    required double longitude,
    String? imageUrl,
    // One entry per weekday (1 = Monday ... 7 = Sunday). A day may be closed,
    // open 24 hours, or have several periods. See DayHours in models.dart.
    Map<int, DayHours>? dayHours,
  }) async {
    final doc = _db.collection('restaurants').doc();
    await doc.set({
      'name': name,
      'type': type,
      'cuisine': cuisine,
      'cuisines': cuisines,
      'distanceKm': 0.0,
      'matchPercent': 80, // placeholder until the matching algorithm runs
      ..._priceFields(priceRange, priceMin, priceMax),
      'rating': rating,
      'address': address,
      'description': description,
      'tags': tags,
      'accentColorValue': 0xFFFFB199,
      'latitude': latitude,
      'longitude': longitude,
      'imageUrl': imageUrl,
      ..._hoursFields(dayHours, creating: true),
    });
    return doc.id;
  }

  // ---- Opening hours ----

  /// "H:mm" or "HH:mm" text -> "HH:mm", or null if it is not a valid time.
  static String? _cleanTime(dynamic value) {
    if (value == null) return null;
    final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(value.toString().trim());
    if (m == null) return null;
    final h = int.parse(m.group(1)!);
    final min = int.parse(m.group(2)!);
    if (h > 23 || min > 59) return null;
    return '${h.toString().padLeft(2, '0')}:${min.toString().padLeft(2, '0')}';
  }

  /// Closed days stored as weekday numbers 1..7. Anything else is ignored.
  /// Only used to read restaurants saved before per-day hours existed.
  static List<int> _asDayList(dynamic value) {
    if (value is! List) return [];
    return [
      for (final v in value)
        if (v is num && v >= 1 && v <= 7) v.toInt()
    ];
  }

  /// Reads a restaurant's week schedule (weekday 1..7 -> hours). A day that
  /// is missing from the result is closed; an empty result means "no hours".
  ///
  /// Understands three shapes, so no migration is needed:
  ///  1. newest:  weekSchedule.N = { status, periods: [{opens, closes}, ...] }
  ///  2. previous: weekSchedule.N = { opens, closes }  (same times = 24 hours)
  ///  3. oldest:  opensAt / closesAt / closedDays on the restaurant document
  static Map<int, DayHours> _weekScheduleFromData(Map<String, dynamic> r) {
    final out = <int, DayHours>{};
    final raw = r['weekSchedule'];

    if (raw is Map) {
      raw.forEach((k, v) {
        final day = int.tryParse(k.toString());
        if (day == null || day < 1 || day > 7 || v is! Map) return;

        final status = v['status'];
        if (status == 'closed') return;
        if (status == 'open24') {
          out[day] = const DayHours.open24();
          return;
        }

        final periods = <TimeRange>[];
        final list = v['periods'];
        if (list is List) {
          for (final p in list) {
            if (p is! Map) continue;
            final o = _cleanTime(p['opens']);
            final c = _cleanTime(p['closes']);
            if (o != null && c != null && o != c) periods.add(TimeRange(o, c));
          }
        }
        if (periods.isNotEmpty) {
          out[day] = DayHours.open(periods);
          return;
        }

        // Shape 2: a single opens/closes pair.
        final o = _cleanTime(v['opens']);
        final c = _cleanTime(v['closes']);
        if (o != null && c != null) out[day] = DayHours(o, c);
      });
      return out;
    }

    // Shape 3.
    final o = _cleanTime(r['opensAt']);
    final c = _cleanTime(r['closesAt']);
    if (o == null || c == null) return out;
    final closed = _asDayList(r['closedDays']).toSet();
    for (var d = 1; d <= 7; d++) {
      if (!closed.contains(d)) out[d] = DayHours(o, c);
    }
    return out;
  }

  /// True when the restaurant document carries opening hours in ANY stored
  /// format, including a week the administrator deliberately set to closed
  /// on every day (which reads back as an empty schedule, because closed
  /// days are left out of [_weekScheduleFromData]).
  static bool _hasStoredHours(Map<String, dynamic> r) {
    if (_weekScheduleFromData(r).isNotEmpty) return true;
    final raw = r['weekSchedule'];
    if (raw is Map) {
      for (final v in raw.values) {
        if (v is Map && v['status'] == 'closed') return true;
      }
    }
    return false;
  }

  /// One day as stored in Firestore. 'opens'/'closes' repeat the first
  /// period so app versions that only know one period per day still show
  /// sensible hours.
  static Map<String, dynamic> _dayToMap(DayHours h) {
    if (h.status == DayStatus.closed) {
      return {'status': 'closed', 'periods': <Map<String, String>>[]};
    }
    if (h.status == DayStatus.open24) {
      return {
        'status': 'open24',
        'periods': <Map<String, String>>[],
        'opens': '00:00',
        'closes': '00:00',
      };
    }
    final periods = <Map<String, String>>[];
    for (final p in h.periods) {
      final o = _cleanTime(p.opens);
      final c = _cleanTime(p.closes);
      if (o == null || c == null) throw ApiException('Enter the time like 08:00');
      periods.add({'opens': o, 'closes': c});
    }
    // An "open" day with no periods has no hours: store it as closed rather
    // than failing on periods.first.
    if (periods.isEmpty) {
      return {'status': 'closed', 'periods': <Map<String, String>>[]};
    }
    return {
      'status': 'open',
      'periods': periods,
      'opens': periods.first['opens'],
      'closes': periods.first['closes'],
    };
  }

  /// The hours fields to store. A null [dayHours] leaves the stored hours
  /// alone, so a caller that does not know about hours never wipes them.
  /// Only weekSchedule (and the removal of the three older fields) is
  /// touched; nothing else on the restaurant is overwritten.
  static Map<String, dynamic> _hoursFields(Map<int, DayHours>? dayHours,
      {bool creating = false}) {
    if (dayHours == null) return {};

    // Last line of defence: the admin form already checks this.
    const names = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final problems = Restaurant.validateWeek(dayHours);
    if (problems.isNotEmpty) {
      final d = problems.keys.reduce((a, b) => a < b ? a : b);
      throw ApiException('${names[d - 1]}: ${problems[d]}');
    }

    final week = <String, Map<String, dynamic>>{};
    final days = dayHours.keys.toList()..sort();
    for (final d in days) {
      if (d < 1 || d > 7) continue;
      week['$d'] = _dayToMap(dayHours[d]!);
    }

    final out = <String, dynamic>{'weekSchedule': week};
    if (!creating) {
      out['opensAt'] = FieldValue.delete();
      out['closesAt'] = FieldValue.delete();
      out['closedDays'] = FieldValue.delete();
    }
    return out;
  }

  /// Typical hours for a kind of place. These are placeholders, to be
  /// corrected by the administrator with each restaurant's real hours.
  static (String, String) _defaultHoursFor(String type) {
    final t = type.split(',').first.trim().toLowerCase();
    if (t.contains('bar')) return ('17:00', '01:00');
    if (t.contains('caf') || t.contains('coffee')) return ('08:00', '20:00');
    if (t.contains('bake')) return ('06:00', '19:00');
    if (t.contains('fast')) return ('08:00', '22:00');
    if (t.contains('karinder')) return ('06:00', '19:00');
    if (t.contains('eatery')) return ('07:00', '20:00');
    if (t.contains('restaurant')) return ('10:00', '21:00');
    return ('09:00', '21:00');
  }

  /// Gives every restaurant that has no opening hours typical hours for its
  /// type, the same for all seven days. Restaurants that already have hours
  /// (in any of the stored formats, including a week set to closed on every
  /// day) are not touched. Returns how many restaurants were updated.
  static Future<int> fillMissingHours() async {
    final snap = await _db.collection('restaurants').get();
    final batch = _db.batch();
    var n = 0;
    for (final d in snap.docs) {
      final m = d.data();
      if (_hasStoredHours(m)) continue;
      final h = _defaultHoursFor((m['type'] ?? '').toString());
      final day = DayHours.open([TimeRange(h.$1, h.$2)]);
      batch.update(d.reference, {
        'weekSchedule': {
          for (var dayNo = 1; dayNo <= 7; dayNo++) '$dayNo': _dayToMap(day),
        },
        'opensAt': FieldValue.delete(),
        'closesAt': FieldValue.delete(),
        'closedDays': FieldValue.delete(),
      });
      n++;
    }
    if (n > 0) await batch.commit();
    return n;
  }

  /// Turns the admin's price inputs into the fields stored on a restaurant.
  /// With a lowest and highest price, the tier shown in the app (₱, ₱₱, ₱₱₱)
  /// is derived automatically, so the two can never disagree. Without them
  /// (old forms), the tier passed in is kept.
  static Map<String, dynamic> _priceFields(String? tier, num? min, num? max) {
    if (min != null || max != null) {
      if (min == null || max == null) {
        throw ApiException('Enter both the lowest and the highest price');
      }
      final lo = min.toDouble();
      final hi = max.toDouble();
      if (!lo.isFinite || !hi.isFinite || lo <= 0) {
        throw ApiException('The lowest price must be greater than 0');
      }
      if (hi < lo) {
        throw ApiException('The highest price cannot be lower than the lowest price');
      }
      if (hi > 100000) {
        throw ApiException('The highest price looks too large — check the amount');
      }
      return {
        'priceRange': Restaurant.priceTierFor(lo, hi),
        'priceMin': lo,
        'priceMax': hi,
      };
    }
    return {'priceRange': tier ?? '₱₱', 'priceMin': null, 'priceMax': null};
  }

  /// Rejects menu values that would break calorie arithmetic or create a
  /// "free" meal. Throws [ApiException] with a message safe to show.
  static void _validateMenuValues({double? price, int? calories}) {
    if (price != null && (!price.isFinite || price <= 0)) {
      throw ApiException('Enter a price greater than 0');
    }
    if (calories != null && (calories <= 0 || calories > 10000)) {
      throw ApiException('Enter calories between 1 and 10000');
    }
  }

  /// Adds a menu item (dish/product) under a restaurant, with its own
  /// photo. Stored at restaurants/{restaurantId}/menuItems/{itemId}.
  static Future<void> addMenuItem({
    required String restaurantId,
    required String name,
    required double price,
    required int calories,
    required List<String> mealTypes,
    required List<String> dietaryTags,
    String? servingSize, // e.g. "1 slice", "16 oz cup", "1 plate (about 250 g)"
    String? imageUrl,
  }) async {
    _validateMenuValues(price: price, calories: calories);
    await _db
        .collection('restaurants')
        .doc(restaurantId)
        .collection('menuItems')
        .add({
      'name': name,
      'price': price,
      'calories': calories,
      'mealTypes': mealTypes,
      'dietaryTags': dietaryTags,
      'servingSize': _cleanServing(servingSize),
      'imageUrl': imageUrl,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  static Future<List<MenuItem>> fetchMenuItems(
    String restaurantId, {
    bool includeUnavailable = false,
  }) async {
    final snap = await _db
        .collection('restaurants')
        .doc(restaurantId)
        .collection('menuItems')
        .get();
    return snap.docs
        .where((d) => includeUnavailable || d.data()['available'] != false)
        .map((d) {
      final m = d.data();
      return MenuItem(
        id: d.id,
        restaurantId: restaurantId,
        name: m['name'] ?? '',
        price: _asDouble(m['price']),
        calories: _asInt(m['calories']),
        mealTypes: _asStringList(m['mealTypes']),
        dietaryTags: _asStringList(m['dietaryTags']),
        servingSize: _cleanServing(m['servingSize']),
        imageUrl: m['imageUrl'],
      );
    }).toList();
  }

  /// Fetches every restaurant's menu items in a single Firestore round
  /// trip using a collection group query, instead of one .get() call
  /// per restaurant (what fetchMenuItems() does one at a time). Each
  /// MenuItem already carries its own restaurantId, so callers can group
  /// them locally if needed.
  static Future<List<MenuItem>> fetchAllMenuItems({bool includeUnavailable = false}) async {
    final snap = await _db.collectionGroup('menuItems').get();
    return snap.docs
        .where((d) => includeUnavailable || d.data()['available'] != false)
        .map((d) {
      final m = d.data();
      final restaurantId = d.reference.parent.parent!.id;
      return MenuItem(
        id: d.id,
        restaurantId: restaurantId,
        name: m['name'] ?? '',
        price: _asDouble(m['price']),
        calories: _asInt(m['calories']),
        mealTypes: _asStringList(m['mealTypes']),
        dietaryTags: _asStringList(m['dietaryTags']),
        servingSize: _cleanServing(m['servingSize']),
        imageUrl: m['imageUrl'],
      );
    }).toList();
  }

  // ---- Admin: availability, edit, delete ----

  /// restaurantId -> visible in the app? (missing field counts as visible)
  static Future<Map<String, bool>> fetchRestaurantAvailability() async {
    final snap = await _db.collection('restaurants').get();
    return {for (final d in snap.docs) d.id: d.data()['available'] != false};
  }

  /// menuItemId -> visible in the app? (missing field counts as visible)
  static Future<Map<String, bool>> fetchMenuItemAvailability(
      String restaurantId) async {
    final snap = await _db
        .collection('restaurants')
        .doc(restaurantId)
        .collection('menuItems')
        .get();
    return {for (final d in snap.docs) d.id: d.data()['available'] != false};
  }

  static Future<void> setRestaurantAvailable(String id, bool available) async {
    await _db.collection('restaurants').doc(id).update({'available': available});
  }

  static Future<void> setMenuItemAvailable(
      String restaurantId, String itemId, bool available) async {
    await _db
        .collection('restaurants')
        .doc(restaurantId)
        .collection('menuItems')
        .doc(itemId)
        .update({'available': available});
  }

  static Future<void> updateRestaurant({
    required String id,
    required String name,
    required String type,
    required String cuisine,
    // Extra cuisines besides the main one, e.g. ['Silog meals', 'Comfort food'].
    List<String> cuisines = const [],
    String? priceRange, // optional: derived from priceMin/priceMax when given
    num? priceMin, // lowest dish price in PHP (int or double)
    num? priceMax, // highest dish price in PHP (int or double)
    required double rating,
    required String address,
    required String description,
    required List<String> tags,
    required double latitude,
    required double longitude,
    String? imageUrl,
    // One entry per weekday (1 = Monday ... 7 = Sunday). A day may be closed,
    // open 24 hours, or have several periods. See DayHours in models.dart.
    // null = leave the stored hours unchanged.
    Map<int, DayHours>? dayHours,
  }) async {
    await _db.collection('restaurants').doc(id).update({
      'name': name,
      'type': type,
      'cuisine': cuisine,
      'cuisines': cuisines,
      ..._priceFields(priceRange, priceMin, priceMax),
      'rating': rating,
      'address': address,
      'description': description,
      'tags': tags,
      'latitude': latitude,
      'longitude': longitude,
      'imageUrl': imageUrl,
      ..._hoursFields(dayHours),
    });
  }

  /// Deletes a restaurant AND its menu items (Firestore does not delete
  /// sub-collections automatically).
  static Future<void> deleteRestaurant(String id) async {
    final ref = _db.collection('restaurants').doc(id);
    final items = await ref.collection('menuItems').get();
    final batch = _db.batch();
    for (final d in items.docs) {
      batch.delete(d.reference);
    }
    batch.delete(ref);
    await batch.commit();
  }

  static Future<void> updateMenuItem({
    required String restaurantId,
    required String itemId,
    required String name,
    required double price,
    required int calories,
    required List<String> mealTypes,
    required List<String> dietaryTags,
    String? servingSize, // e.g. "1 slice", "16 oz cup", "1 plate (about 250 g)"
    String? imageUrl,
  }) async {
    _validateMenuValues(price: price, calories: calories);
    await _db
        .collection('restaurants')
        .doc(restaurantId)
        .collection('menuItems')
        .doc(itemId)
        .update({
      'name': name,
      'price': price,
      'calories': calories,
      'mealTypes': mealTypes,
      'dietaryTags': dietaryTags,
      'servingSize': _cleanServing(servingSize),
      'imageUrl': imageUrl,
    });
  }

  static Future<void> deleteMenuItem(String restaurantId, String itemId) async {
    await _db
        .collection('restaurants')
        .doc(restaurantId)
        .collection('menuItems')
        .doc(itemId)
        .delete();
  }

  // ---- Admin: dashboard, users, reports, content ----

  static const _monthNames = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
  ];
  static String _shortDate(DateTime d) => '${_monthNames[d.month - 1]} ${d.day}';

  /// Counts map -> list of {name, count}, biggest first.
  static List<Map<String, dynamic>> _ranked(Map<String, int> m, {int? take}) {
    final list = m.entries
        .map((e) => <String, dynamic>{'name': e.key, 'count': e.value})
        .toList()
      ..sort((a, b) => (b['count'] as int).compareTo(a['count'] as int));
    return take == null ? list : list.take(take).toList();
  }

  // The dashboard numbers are kept for a few minutes, so opening the
  // dashboard again does not re-read every collection. The reload button
  // should call fetchDashboardStats(forceRefresh: true).
  static const _statsCacheTtl = Duration(minutes: 5);
  static Map<String, dynamic>? _statsCache;
  static DateTime? _statsCachedAt;

  /// Numbers for the admin dashboard: growth, coverage, popularity, diner
  /// demand, reviews and moderation. Reuses the result from the last few
  /// minutes unless [forceRefresh] is true.
  static Future<Map<String, dynamic>> fetchDashboardStats(
      {bool forceRefresh = false}) async {
    final at = _statsCachedAt;
    if (!forceRefresh &&
        _statsCache != null &&
        at != null &&
        DateTime.now().difference(at) < _statsCacheTtl) {
      return _statsCache!;
    }
    final stats = await _loadDashboardStats();
    _statsCache = stats;
    _statsCachedAt = DateTime.now();
    return stats;
  }

  /// Numbers for the admin dashboard: growth, coverage, popularity, diner
  /// demand, reviews and moderation. Only counts and totals are produced,
  /// never one diner's details. Every extended part is best effort: if a
  /// Firestore rule blocks it, that part is reported as unavailable and the
  /// rest of the dashboard still loads.
  static Future<Map<String, dynamic>> _loadDashboardStats() async {
    final now = DateTime.now();

    // Best-effort reads never throw: a blocked one comes back as null.
    Future<QuerySnapshot<Map<String, dynamic>>?> soft(
        Future<QuerySnapshot<Map<String, dynamic>>> f) async {
      try {
        return await f;
      } catch (_) {
        return null;
      }
    }

    // Start every read at once instead of one after another.
    final usersF = _db.collection('users').get();
    final restF = _db.collection('restaurants').get();
    final itemsF = _db.collectionGroup('menuItems').get();
    final savedF = soft(_db.collectionGroup('saved').get());
    final profilesF = soft(_db.collection('profiles').get());
    final plansF = soft(_db.collectionGroup('mealPlan').get());
    final reviewsF = soft(_db.collection('reviews').get());
    final mealLogF = soft(_db.collectionGroup('mealLog').get());
    final appealsF = soft(_db.collection('appeals').get());
    final actionsF = soft(_db.collection('moderationActions').get());

    // Users, restaurants and menu items are required for the dashboard.
    await Future.wait([usersF, restF, itemsF]);
    final usersSnap = await usersF;

    // ---- Users: growth and moderation state ----
    var newUsers = 0;
    final weekCounts = List<int>.filled(8, 0);
    var withStrikes = 0, bannedNow = 0, disabledUsers = 0, totalStrikes = 0;
    for (final d in usersSnap.docs) {
      final m = d.data();
      final ts = m['createdAt'];
      if (ts is Timestamp) {
        final days = now.difference(ts.toDate()).inDays;
        if (days < 7) newUsers++;
        final w = days ~/ 7;
        if (w >= 0 && w < 8) weekCounts[w]++;
      }
      final strikes = _asInt(m['strikes']);
      if (strikes > 0) {
        withStrikes++;
        totalStrikes += strikes;
      }
      final b = m['bannedUntil'];
      if (b is Timestamp && b.toDate().isAfter(now)) bannedNow++;
      if (m['status'] == 'disabled') disabledUsers++;
    }
    final signups = [
      for (var i = 7; i >= 0; i--)
        <String, dynamic>{
          'name': _shortDate(now.subtract(Duration(days: 7 * i + 6))),
          'count': weekCounts[i],
        }
    ];

    // ---- Restaurants and menus ----
    final restSnap = await restF;
    final itemsSnap = await itemsF;
    final itemsPer = <String, int>{};
    for (final d in itemsSnap.docs) {
      final rid = d.reference.parent.parent!.id;
      itemsPer[rid] = (itemsPer[rid] ?? 0) + 1;
    }

    final names = <String, String>{};
    // Every cuisine of a restaurant: its main cuisine plus any extra ones.
    final cuisinesOf = <String, List<String>>{};
    final typeCounts = <String, int>{};
    final cuisineCounts = <String, int>{};
    final tagSupply = <String, int>{};
    final rated = <Map<String, dynamic>>[];
    final noMenuNames = <String>[];
    final buckets = <String, int>{
      '4.5 and above': 0,
      '4.0 to 4.4': 0,
      '3.0 to 3.9': 0,
      'Below 3.0': 0,
      'Not rated': 0,
    };
    var ratingSum = 0.0, ratingN = 0, hidden = 0;
    for (final d in restSnap.docs) {
      final m = d.data();
      final name = (m['name'] ?? '').toString();
      names[d.id] = name;
      final type = (m['type'] ?? 'Other').toString();
      typeCounts[type] = (typeCounts[type] ?? 0) + 1;
      final cuisine = (m['cuisine'] ?? 'Other').toString();
      final allCuisines = <String>[];
      final seenCuisine = <String>{};
      for (final c in [cuisine, ..._asStringList(m['cuisines'])]) {
        final t = c.trim();
        if (t.isNotEmpty && seenCuisine.add(t.toLowerCase())) allCuisines.add(t);
      }
      cuisinesOf[d.id] = allCuisines;
      for (final c in allCuisines) {
        cuisineCounts[c] = (cuisineCounts[c] ?? 0) + 1;
      }
      for (final t in _asStringList(m['tags'])) {
        final k = t.toLowerCase().trim();
        if (k.isNotEmpty) tagSupply[k] = (tagSupply[k] ?? 0) + 1;
      }
      final rating = (m['rating'] as num?)?.toDouble() ?? 0;
      if (rating > 0) {
        ratingSum += rating;
        ratingN++;
        rated.add({'name': name, 'rating': rating});
        if (rating >= 4.5) {
          buckets['4.5 and above'] = buckets['4.5 and above']! + 1;
        } else if (rating >= 4.0) {
          buckets['4.0 to 4.4'] = buckets['4.0 to 4.4']! + 1;
        } else if (rating >= 3.0) {
          buckets['3.0 to 3.9'] = buckets['3.0 to 3.9']! + 1;
        } else {
          buckets['Below 3.0'] = buckets['Below 3.0']! + 1;
        }
      } else {
        buckets['Not rated'] = buckets['Not rated']! + 1;
      }
      if (m['available'] == false) hidden++;
      if ((itemsPer[d.id] ?? 0) == 0) noMenuNames.add(name);
    }
    rated.sort((a, b) => (b['rating'] as double).compareTo(a['rating'] as double));
    final topRated = rated.take(5).toList();
    final lowRated = rated.reversed.take(5).toList();

    // ---- Saved places (needs the admin read rule for "saved") ----
    final saved = <String, int>{};
    var savedOk = true;
    try {
      final s = await savedF;
      if (s == null) throw StateError('saved blocked');
      for (final d in s.docs) {
        saved[d.id] = (saved[d.id] ?? 0) + 1;
      }
    } catch (_) {
      savedOk = false;
    }
    final savesByCuisine = <String, int>{};
    final mostSaved = <String, int>{};
    final noSaveNames = <String>[];
    if (savedOk) {
      saved.forEach((id, n) {
        for (final c in cuisinesOf[id] ?? const <String>[]) {
          savesByCuisine[c] = (savesByCuisine[c] ?? 0) + n;
        }
        mostSaved[names[id] ?? id] = n;
      });
      for (final id in names.keys) {
        if (!saved.containsKey(id)) noSaveNames.add(names[id]!);
      }
    }

    // ---- Diner profiles: demand (best effort) ----
    var profilesOk = true;
    var profileCount = 0, onboarded = 0;
    var budgetSum = 0.0, budgetN = 0;
    final goalMix = <String, int>{};
    final demandCuisines = <String, int>{};
    final demandDiets = <String, int>{};
    try {
      final ps = await profilesF;
      if (ps == null) throw StateError('profiles blocked');
      profileCount = ps.docs.length;
      const goalLabels = {
        'lose': 'Lose weight',
        'maintain': 'Maintain weight',
        'gain': 'Gain weight',
      };
      for (final d in ps.docs) {
        final m = d.data();
        if (m['onboardingCompleted'] == false) continue;
        onboarded++;
        final g = goalLabels[m['healthGoal']];
        if (g != null) goalMix[g] = (goalMix[g] ?? 0) + 1;
        for (final c in _asStringList(m['cuisines'])) {
          demandCuisines[c] = (demandCuisines[c] ?? 0) + 1;
        }
        for (final c in _asStringList(m['dietaryRestrictions'])) {
          demandDiets[c] = (demandDiets[c] ?? 0) + 1;
        }
        final b = (m['maxBudget'] as num?)?.toDouble();
        if (b != null && b > 0) {
          budgetSum += b;
          budgetN++;
        }
      }
    } catch (_) {
      profilesOk = false;
    }

    // ---- Meal plans (best effort) ----
    var plansOk = true;
    final planUsers = <String>{};
    try {
      final mp = await plansF;
      if (mp == null) throw StateError('plans blocked');
      for (final d in mp.docs) {
        if (d.data()['dishName'] != null) {
          planUsers.add(d.reference.parent.parent!.id);
        }
      }
    } catch (_) {
      plansOk = false;
    }

    // ---- Reviews (best effort) ----
    var reviewsOk = true;
    var rApproved = 0, rPending = 0, rRejected = 0;
    var rSum = 0.0;
    final reviewers = <String>{};
    final reviewedCounts = <String, int>{};
    try {
      final rs = await reviewsF;
      if (rs == null) throw StateError('reviews blocked');
      for (final d in rs.docs) {
        final m = d.data();
        reviewers.add((m['userId'] ?? '').toString());
        final st = m['status'];
        if (st == 'approved') {
          rApproved++;
          rSum += _asInt(m['rating']).toDouble();
          final n = names[m['restaurantId']] ?? (m['restaurantName'] ?? '').toString();
          if (n.isNotEmpty) reviewedCounts[n] = (reviewedCounts[n] ?? 0) + 1;
        } else if (st == 'rejected') {
          rRejected++;
        } else {
          rPending++;
        }
      }
    } catch (_) {
      reviewsOk = false;
    }

    // ---- What diners chose (best effort; counts only, never one diner) ----
    var mealLogOk = true;
    var mealLogCount = 0, mealLogHome = 0;
    var mealLogEaten = 0;
    final mealLogUsers = <String>{};
    final dishLabels = <String, String>{};
    final dishCounts = <String, int>{};
    final eatenCuisines = <String, int>{};
    final eatenPlaces = <String, int>{};
    final slotCounts = <String, int>{};
    final slotKcal = <String, int>{};
    try {
      final ml = await mealLogF;
      if (ml == null) throw StateError('mealLog blocked');
      for (final d in ml.docs) {
        final m = d.data();
        if (m['source'] == 'eaten') {
          mealLogEaten++; // a tick copies a meal already counted as chosen
          continue;
        }
        mealLogCount++;
        final owner = d.reference.parent.parent;
        if (owner != null) mealLogUsers.add(owner.id);
        final slotName = (m['slot'] ?? 'other').toString();
        final slotLabel = slotName.isEmpty
            ? 'Other'
            : slotName[0].toUpperCase() + slotName.substring(1);
        slotCounts[slotLabel] = (slotCounts[slotLabel] ?? 0) + 1;
        slotKcal[slotLabel] = (slotKcal[slotLabel] ?? 0) + _asInt(m['calories']);
        if (m['homeCooked'] == true) {
          mealLogHome++;
          continue; // free-text home meals stay out of the rankings
        }
        final dish = (m['dishName'] ?? '').toString().trim();
        if (dish.isNotEmpty) {
          final k = dish.toLowerCase();
          dishLabels.putIfAbsent(k, () => dish);
          dishCounts[k] = (dishCounts[k] ?? 0) + 1;
        }
        final cu = (m['cuisine'] ?? '').toString().trim();
        if (cu.isNotEmpty) eatenCuisines[cu] = (eatenCuisines[cu] ?? 0) + 1;
        final pl = (m['restaurantName'] ?? '').toString().trim();
        if (pl.isNotEmpty) eatenPlaces[pl] = (eatenPlaces[pl] ?? 0) + 1;
      }
    } catch (_) {
      mealLogOk = false;
    }
    final chosenDishes = <String, int>{
      for (final e in dishCounts.entries) dishLabels[e.key]!: e.value
    };
    final avgKcalBySlot = [
      for (final e in slotCounts.entries)
        <String, dynamic>{
          'name': e.key,
          'count': e.value == 0 ? 0 : ((slotKcal[e.key] ?? 0) / e.value).round(),
        }
    ];

    // ---- Appeals and moderation actions (best effort) ----
    var appealsOk = true;
    var aPending = 0, aApproved = 0, aRejected = 0;
    try {
      final as = await appealsF;
      if (as == null) throw StateError('appeals blocked');
      for (final d in as.docs) {
        final st = d.data()['status'];
        if (st == 'approved') {
          aApproved++;
        } else if (st == 'rejected') {
          aRejected++;
        } else {
          aPending++;
        }
      }
    } catch (_) {
      appealsOk = false;
    }
    var actionsOk = true;
    final actionCounts = <String, int>{};
    try {
      final ms = await actionsF;
      if (ms == null) throw StateError('actions blocked');
      const actionLabels = {
        'warning': 'Warnings',
        'temporary_ban': 'Temporary bans',
        'disabled': 'Accounts disabled',
      };
      for (final d in ms.docs) {
        final a = d.data()['action']?.toString() ?? 'other';
        final label = actionLabels[a] ?? 'Other actions';
        actionCounts[label] = (actionCounts[label] ?? 0) + 1;
      }
    } catch (_) {
      actionsOk = false;
    }

    return {
      // headline numbers (used by the Overview page too)
      'users': usersSnap.docs.length,
      'newUsers': newUsers,
      'restaurants': restSnap.docs.length,
      'hiddenRestaurants': hidden,
      'menuItems': itemsSnap.docs.length,
      'avgRating': ratingN == 0 ? 0.0 : ratingSum / ratingN,
      'byType': _ranked(typeCounts),
      'mostSaved': _ranked(mostSaved, take: 10),
      'totalSaves': saved.values.fold<int>(0, (a, b) => a + b),
      'savedOk': savedOk,
      // growth and coverage
      'signups': signups,
      'byCuisine': _ranked(cuisineCounts),
      'ratingBuckets': buckets.entries
          .map((e) => <String, dynamic>{'name': e.key, 'count': e.value})
          .toList(),
      'topRated': topRated,
      'lowRated': lowRated,
      'noMenuCount': noMenuNames.length,
      'noMenuNames': noMenuNames.take(6).toList(),
      'noSaveCount': noSaveNames.length,
      'noSaveNames': noSaveNames.take(6).toList(),
      'savesByCuisine': _ranked(savesByCuisine),
      'tagSupply': tagSupply,
      // diner demand
      'profilesOk': profilesOk,
      'profileCount': profileCount,
      'onboardedCount': onboarded,
      'goalMix': _ranked(goalMix),
      'demandCuisines': _ranked(demandCuisines, take: 8),
      'demandDiets': _ranked(demandDiets, take: 8),
      'avgBudget': budgetN == 0 ? null : budgetSum / budgetN,
      'plansOk': plansOk,
      'usersWithPlan': planUsers.length,
      // what diners chose
      'mealLogOk': mealLogOk,
      'mealLogCount': mealLogCount,
      'mealLogEaten': mealLogEaten,
      'mealLogUsers': mealLogUsers.length,
      'mealLogHomeCooked': mealLogHome,
      'topChosenDishes': _ranked(chosenDishes, take: 10),
      'topChosenCuisines': _ranked(eatenCuisines, take: 8),
      'topChosenPlaces': _ranked(eatenPlaces, take: 8),
      'mealsBySlot': _ranked(slotCounts),
      'avgKcalBySlot': avgKcalBySlot,
      // reviews and moderation
      'reviewsOk': reviewsOk,
      'reviewsApproved': rApproved,
      'reviewsPending': rPending,
      'reviewsRejected': rRejected,
      'avgReviewRating': rApproved == 0 ? null : rSum / rApproved,
      'reviewers': reviewers.where((e) => e.isNotEmpty).length,
      'mostReviewed': _ranked(reviewedCounts, take: 5),
      'usersWithStrikes': withStrikes,
      'totalStrikes': totalStrikes,
      'bannedNow': bannedNow,
      'disabledUsers': disabledUsers,
      'appealsOk': appealsOk,
      'appealsPending': aPending,
      'appealsApproved': aApproved,
      'appealsRejected': aRejected,
      'actionsOk': actionsOk,
      'actionsByType': _ranked(actionCounts),
    };
  }

  /// Every document of [collection] as a map (with its id). Timestamps are
  /// converted to DateTime; newest createdAt first.
  static Future<List<Map<String, dynamic>>> adminListDocs(String collection) async {
    final snap = await _db.collection(collection).get();
    final list = snap.docs.map((d) {
      final m = <String, dynamic>{'id': d.id};
      d.data().forEach((k, v) {
        m[k] = v is Timestamp ? v.toDate() : v;
      });
      return m;
    }).toList();
    list.sort((a, b) {
      final x = a['createdAt'];
      final y = b['createdAt'];
      if (x is DateTime && y is DateTime) return y.compareTo(x);
      if (x is DateTime) return -1;
      if (y is DateTime) return 1;
      return 0;
    });
    return list;
  }

  /// Creates (id == null) or merges into (id given) a document.
  static Future<void> adminSaveDoc(
      String collection, String? id, Map<String, dynamic> data) async {
    if (id == null) {
      await _db
          .collection(collection)
          .add({...data, 'createdAt': FieldValue.serverTimestamp()});
    } else {
      await _db.collection(collection).doc(id).set(data, SetOptions(merge: true));
    }
  }

  static Future<void> adminDeleteDoc(String collection, String id) async {
    await _db.collection(collection).doc(id).delete();
  }

  /// Removes everything the app stores for one user: users/{uid} with its
  /// saved + mealPlan subcollections, and profiles/{uid}.
  /// This does NOT delete the login itself (Firebase Authentication);
  /// that has to be done in the Firebase console.
  static Future<void> adminDeleteUserData(String uid) async {
    final userRef = _db.collection('users').doc(uid);

    // Subcollections first: deleting a document does not delete them.
    for (final sub in const ['saved', 'mealPlan', 'mealLog', 'mealEaten', 'planHistory']) {
      final snap = await userRef.collection(sub).get();
      for (var i = 0; i < snap.docs.length; i += 400) {
        final subBatch = _db.batch();
        for (final d in snap.docs.skip(i).take(400)) {
          subBatch.delete(d.reference);
        }
        await subBatch.commit();
      }
    }

    final batch = _db.batch();
    batch.delete(_db.collection('profiles').doc(uid));
    batch.delete(userRef);
    await batch.commit();
  }

  /// '<restaurantId>/<itemId>' -> { proteinG, carbsG, fatG } for every menu item.
  static Future<Map<String, Map<String, dynamic>>> fetchNutritionExtras() async {
    final snap = await _db.collectionGroup('menuItems').get();
    return {
      for (final d in snap.docs)
        '${d.reference.parent.parent!.id}/${d.id}': {
          'proteinG': d.data()['proteinG'],
          'carbsG': d.data()['carbsG'],
          'fatG': d.data()['fatG'],
        }
    };
  }

  static Future<void> updateMenuItemNutrition({
    required String restaurantId,
    required String itemId,
    required int calories,
    double? proteinG,
    double? carbsG,
    double? fatG,
  }) async {
    _validateMenuValues(calories: calories);
    await _db
        .collection('restaurants')
        .doc(restaurantId)
        .collection('menuItems')
        .doc(itemId)
        .update({
      'calories': calories,
      'proteinG': proteinG,
      'carbsG': carbsG,
      'fatG': fatG,
    });
  }

  /// Numeric Firestore fields sometimes get entered as strings (e.g. via
  /// the console). Handle both shapes safely.
  static double _asDouble(dynamic value) {
    if (value == null) return 0;
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value) ?? 0;
    return 0;
  }

  static int _asInt(dynamic value) {
    if (value == null) return 0;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value) ?? 0;
    return 0;
  }

  /// The serving size text of a dish ("1 slice", "16 oz"). Empty or missing
  /// means "not specified" and is stored/returned as null.
  static String? _cleanServing(dynamic value) {
    if (value == null) return null;
    final t = value.toString().trim().replaceAll(RegExp(r'\s+'), ' ');
    if (t.isEmpty) return null;
    return t.length > 40 ? t.substring(0, 40) : t;
  }

  /// Firestore fields that should be arrays sometimes get entered as a
  /// plain string (e.g. via the console). Handle both shapes safely.
  static List<String> _asStringList(dynamic value) {
    if (value == null) return [];
    if (value is List) return List<String>.from(value);
    if (value is String) return [value];
    return [];
  }

  // ------------------------------------------------------------------
  // Saved places
  // ------------------------------------------------------------------

  static Future<List<String>> fetchSavedIds() async {
    final uid = currentUid;
    if (uid == null) return [];
    final snap = await getCacheFirst(
        _db.collection('users').doc(uid).collection('saved'));
    return snap.docs.map((d) => d.id).toList();
  }

  static Future<bool> toggleSaved(String restaurantId) async {
    final uid = currentUid;
    if (uid == null) return false;
    final ref = _db.collection('users').doc(uid).collection('saved').doc(restaurantId);
    final doc = await ref.get();
    if (doc.exists) {
      await ref.delete();
      return false;
    } else {
      await ref.set({'savedAt': FieldValue.serverTimestamp()});
      return true;
    }
  }

  // ------------------------------------------------------------------
  // Meal plan
  // ------------------------------------------------------------------

  /// Replaces the whole saved plan in one atomic batch. Slot documents have
  /// fixed ids (day_slot), so running this twice can never leave duplicates.
  /// The existing docs are read from the SERVER on purpose: offline this
  /// throws instead of silently queuing a write that would land later.
  static Future<void> saveMealPlan(List<DayPlan> plan) async {
    final uid = currentUid;
    if (uid == null) return;
    final col = _db.collection('users').doc(uid).collection('mealPlan');

    final batch = _db.batch();
    final existing = await col.get(const GetOptions(source: Source.server));

    // Keep a record of the meals the diner actually ate in the plan that is
    // about to be replaced (the ones ticked as eaten). Meals that were only
    // planned are not kept. It is written in the same batch, so either both
    // happen or neither.
    final tickSnap = await _db
        .collection('users')
        .doc(uid)
        .collection('mealEaten')
        .get(const GetOptions(source: Source.server));
    final ticked = {
      for (final t in tickSnap.docs) t.id: (t.data()['dishName'] ?? '').toString()
    };
    final eatenMeals = [
      for (final d in existing.docs)
        if (d.data()['dishName'] != null &&
            ticked[d.id] == d.data()['dishName'].toString())
          d.data()
    ];
    if (eatenMeals.isNotEmpty) {
      batch.set(
        _db.collection('users').doc(uid).collection('planHistory').doc(),
        {
          'meals': eatenMeals,
          'mealCount': eatenMeals.length,
          'totalCalories': eatenMeals.fold<int>(
              0, (sum, m) => sum + _asInt(m['calories'])),
          'eatenOnly': true,
          'archivedAt': FieldValue.serverTimestamp(),
        },
      );
    }

    for (final d in existing.docs) {
      batch.delete(d.reference);
    }
    for (final day in plan) {
      for (final meal in day.meals) {
        final id = '${day.dayLabel}_${meal.slot.name}';
        batch.set(col.doc(id), {
          'dayLabel': day.dayLabel,
          'date': day.dateKey.isEmpty ? null : day.dateKey,
          'slot': meal.slot.name,
          'dishName': meal.dishName,
          'restaurantName': meal.restaurantName,
          'calories': meal.calories,
          'servingSize': meal.servingSize, // NEW
        });
      }
    }
    await batch.commit();
  }

  /// The signed-in diner's earlier meal plans, newest first. Each item has
  /// 'archivedAt' (DateTime?), 'mealCount', 'totalCalories' and 'meals'.
  static Future<List<Map<String, dynamic>>> fetchPlanHistory(
      {int limit = 40}) async {
    final uid = currentUid;
    if (uid == null) return [];
    final snap = await _db
        .collection('users')
        .doc(uid)
        .collection('planHistory')
        .orderBy('archivedAt', descending: true)
        .limit(limit)
        .get();
    return snap.docs.map((d) {
      final m = d.data();
      final ts = m['archivedAt'];
      return <String, dynamic>{
        'id': d.id,
        ...m,
        'archivedAt': ts is Timestamp ? ts.toDate() : null,
      };
    }).toList();
  }

  static Future<List<Map<String, dynamic>>> fetchMealPlanEntries() async {
    final uid = currentUid;
    if (uid == null) return [];
    final snap = await getCacheFirst(
        _db.collection('users').doc(uid).collection('mealPlan'));
    return snap.docs.map((d) => d.data()).toList();
  }

  /// Records one meal the user chose or logged. Best effort: the caller never
  /// waits on it and ignores failures.
  static Future<void> logMealChoice(MealChoice c) async {
    final uid = currentUid;
    if (uid == null) return;
    await _db.collection('users').doc(uid).collection('mealLog').add({
      ...c.toMap(),
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// The user's most recent meal choices (newest first).
  static Future<List<MealChoice>> fetchMealHistory({int limit = 120}) async {
    final uid = currentUid;
    if (uid == null) return [];
    final snap = await _db
        .collection('users')
        .doc(uid)
        .collection('mealLog')
        .orderBy('createdAt', descending: true)
        .limit(limit)
        .get();
    return snap.docs.map((d) => MealChoice.fromMap(d.data())).toList();
  }

  /// The signed-in diner's own meal records as plain maps (newest first),
  /// with 'createdAt' converted to DateTime. Used by the Meal history screen.
  static Future<List<Map<String, dynamic>>> fetchMealHistoryRaw(
      {int limit = 1000}) async {
    final uid = currentUid;
    if (uid == null) return [];
    final snap = await _db
        .collection('users')
        .doc(uid)
        .collection('mealLog')
        .orderBy('createdAt', descending: true)
        .limit(limit)
        .get();
    return snap.docs.map((d) {
      final m = d.data();
      final ts = m['createdAt'];
      return <String, dynamic>{
        ...m,
        'createdAt': ts is Timestamp ? ts.toDate() : null,
      };
    }).toList();
  }

  /// Writes one slot. Done as a transaction so it only succeeds when the
  /// server actually accepted it: offline or on timeout it throws, and the
  /// app then leaves the on-screen meal unchanged. The doc id is fixed
  /// (day_slot), so a retry overwrites the same slot — never adds a second.
  static Future<void> replaceMeal({
    required String dayLabel,
    String? date,
    required MealSlot slot,
    String? dishName,
    String? restaurantName,
    int? calories,
    String? servingSize, // NEW
  }) async {
    final uid = currentUid;
    if (uid == null) return;
    final id = '${dayLabel}_${slot.name}';
    final ref = _db.collection('users').doc(uid).collection('mealPlan').doc(id);
    await _db.runTransaction((tx) async {
      tx.set(ref, {
        'dayLabel': dayLabel,
        'date': date,
        'slot': slot.name,
        'dishName': dishName,
        'restaurantName': restaurantName,
        'calories': calories,
        'servingSize': servingSize, // NEW
      });
    }, timeout: const Duration(seconds: 10));
  }

  // ---- Meal eaten ticks and meal analytics ----

  static Future<void> markMealEaten({
    required String dayLabel,
    required MealSlot slot,
    required MealChoice choice,
  }) async {
    final uid = currentUid;
    if (uid == null) return;

    final userRef = _db.collection('users').doc(uid);
    final logRef = userRef.collection('mealLog').doc();
    final tickRef =
        userRef.collection('mealEaten').doc('${dayLabel}_${slot.name}');

    final batch = _db.batch();
    batch.set(logRef, {
      ...choice.toMap(),
      'createdAt': FieldValue.serverTimestamp(),
    });
    batch.set(tickRef, {
      'dayLabel': dayLabel,
      'slot': slot.name,
      'dishName': choice.dishName,
      'logId': logRef.id,
      'eatenAt': FieldValue.serverTimestamp(),
    });
    await batch.commit();
  }

  static Future<void> unmarkMealEaten(String dayLabel, MealSlot slot) async {
    final uid = currentUid;
    if (uid == null) return;

    final userRef = _db.collection('users').doc(uid);
    final tickRef =
        userRef.collection('mealEaten').doc('${dayLabel}_${slot.name}');
    final tickSnapshot = await tickRef.get();
    final logId = tickSnapshot.data()?['logId'] as String?;

    final batch = _db.batch();
    if (logId != null) {
      batch.delete(userRef.collection('mealLog').doc(logId));
    }
    batch.delete(tickRef);
    await batch.commit();
  }

  /// Removes only the tick when a meal is replaced or the plan is rebuilt.
  /// The meal history record remains because the diner already ate the meal.
  static Future<void> deleteEatenTick(String dayLabel, MealSlot slot) async {
    final uid = currentUid;
    if (uid == null) return;

    await _db
        .collection('users')
        .doc(uid)
        .collection('mealEaten')
        .doc('${dayLabel}_${slot.name}')
        .delete();
  }

  static Future<void> clearAllEatenTicks() async {
    final uid = currentUid;
    if (uid == null) return;

    final collection = _db
        .collection('users')
        .doc(uid)
        .collection('mealEaten');
    final snapshot = await collection.get();
    if (snapshot.docs.isEmpty) return;

    final batch = _db.batch();
    for (final doc in snapshot.docs) {
      batch.delete(doc.reference);
    }
    await batch.commit();
  }

  static Future<List<Map<String, dynamic>>> fetchEatenTicks() async {
    final uid = currentUid;
    if (uid == null) return [];

    final snapshot = await _db
        .collection('users')
        .doc(uid)
        .collection('mealEaten')
        .get();

    return snapshot.docs.map((doc) => {
      ...doc.data(),
      'id': doc.id,
    }).toList();
  }

  /// Admin analytics: requires an admin-authorized collection-group read rule.
  static Future<List<Map<String, dynamic>>> fetchAllMealLogs() async {
    final snapshot = await _db
        .collectionGroup('mealLog')
        .limit(5000)
        .get();

    return snapshot.docs.map((doc) => doc.data()).toList();
  }

  // ------------------------------------------------------------------
  // Reviews & moderation
  // ------------------------------------------------------------------

  static Review _reviewFromDoc(QueryDocumentSnapshot<Map<String, dynamic>> d) {
    final m = d.data();
    final ts = m['createdAt'];
    final dish = (m['dish'] as String?)?.trim();
    return Review(
      id: d.id,
      restaurantId: m['restaurantId'] ?? '',
      userId: m['userId'] ?? '',
      userName: m['userName'] ?? 'SARAP user',
      rating: _asInt(m['rating']).clamp(1, 5).toInt(),
      text: m['text'] ?? '',
      dish: (dish == null || dish.isEmpty) ? null : dish,
      status: ReviewStatus.values.firstWhere(
        (s) => s.name == m['status'],
        orElse: () => ReviewStatus.pending,
      ),
      rejectReason: m['rejectReason'],
      createdAt: ts is Timestamp ? ts.toDate() : null,
    );
  }

  /// Approved reviews of one restaurant, newest first. Sorted here so no
  /// composite index is needed.
  static Future<List<Review>> fetchApprovedReviews(String restaurantId) async {
    final snap = await _db
        .collection('reviews')
        .where('restaurantId', isEqualTo: restaurantId)
        .where('status', isEqualTo: 'approved')
        .get();
    final list = snap.docs.map(_reviewFromDoc).toList();
    list.sort((a, b) => (b.createdAt ?? DateTime(2000))
        .compareTo(a.createdAt ?? DateTime(2000)));
    return list;
  }

  /// The signed-in user's own reviews of one restaurant (any status).
  static Future<List<Review>> fetchMyReviews(String restaurantId) async {
    final uid = currentUid;
    if (uid == null) return [];
    final snap = await _db
        .collection('reviews')
        .where('userId', isEqualTo: uid)
        .where('restaurantId', isEqualTo: restaurantId)
        .get();
    return snap.docs.map(_reviewFromDoc).toList();
  }

  /// Saves a review. A user may write several reviews of the same
  /// restaurant. A new review gets an auto-generated id; pass [reviewId]
  /// to edit an existing one. An edited review goes back to 'pending' so
  /// the admin checks the new text, and its createdAt is kept.
  static Future<void> submitReview({
    required Restaurant restaurant,
    required String userName,
    required int rating,
    required String text,
    String? dish,
    String? reviewId,
  }) async {
    final uid = currentUid;
    if (uid == null) throw ApiException('You are not signed in');
    if (rating < 1 || rating > 5) {
      throw ApiException('Choose a rating from 1 to 5');
    }

    final cleanDish =
        (dish == null || dish.trim().isEmpty) ? null : dish.trim();

    try {
      if (reviewId != null) {
        // Edit: same record, back to pending. createdAt is kept.
        await _db.collection('reviews').doc(reviewId).update({
          'restaurantName': restaurant.name,
          'userName': userName,
          'rating': rating,
          'text': text.trim(),
          'dish': cleanDish,
          'status': 'pending',
          'rejectReason': FieldValue.delete(),
          'updatedAt': FieldValue.serverTimestamp(),
        });
      } else {
        await _db.collection('reviews').add({
          'restaurantId': restaurant.id,
          'restaurantName': restaurant.name,
          'userId': uid,
          'userName': userName,
          'rating': rating,
          'text': text.trim(),
          'dish': cleanDish,
          'status': 'pending',
          'createdAt': FieldValue.serverTimestamp(),
        });
      }
    } on FirebaseException catch (e) {
      if (e.code == 'permission-denied') {
        throw ApiException(
            'You cannot post or edit reviews right now. Please try again later.');
      }
      rethrow;
    }
  }

  /// strikes / bannedUntil / disabled state of the signed-in user.
  static Future<Map<String, dynamic>> fetchModerationState() async {
    final uid = currentUid;
    if (uid == null) return {};
    final doc = await _db.collection('users').doc(uid).get();
    final d = doc.data() ?? {};
    final ts = d['bannedUntil'];
    return {
      'strikes': _asInt(d['strikes']),
      'bannedUntil': ts is Timestamp ? ts.toDate() : null,
      'disabled': d['status'] == 'disabled',
      'disabledReason': d['disabledReason'],
    };
  }

  /// Adds one strike to the signed-in user and applies the penalty ladder:
  /// 1 = warning, 2 = 3-day ban, 3 = 7-day ban, 4+ = account disabled.
  static Future<ViolationOutcome> recordViolation({required String reason}) async {
    final uid = currentUid;
    if (uid == null) throw ApiException('You are not signed in');
    final ref = _db.collection('users').doc(uid);
    late ViolationOutcome outcome;

    await _db.runTransaction((tx) async {
      final snap = await tx.get(ref);
      final strikes = _asInt(snap.data()?['strikes']) + 1;
      DateTime? until;
      var disabled = false;
      String message;

      if (strikes == 1) {
        message = 'Warning: hateful or abusive language is not allowed in '
            'SARAP. Your review was not submitted. Another violation will '
            'lead to a temporary ban.';
      } else if (strikes == 2) {
        until = DateTime.now().add(const Duration(days: 3));
        message = 'Your review was not submitted. You are banned from '
            'posting reviews for 3 days because of repeated violations.';
      } else if (strikes == 3) {
        until = DateTime.now().add(const Duration(days: 7));
        message = 'Your review was not submitted. You are banned from '
            'posting reviews for 7 days because of repeated violations.';
      } else {
        disabled = true;
        message = 'Your account has been disabled because of repeated '
            'violations.';
      }

      tx.set(ref, {
        'strikes': strikes,
        if (until != null) 'bannedUntil': Timestamp.fromDate(until),
        if (disabled) 'status': 'disabled',
        if (disabled)
          'disabledReason': 'Repeated use of hateful or abusive language.',
        'lastViolationAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      outcome = ViolationOutcome(
        strikes: strikes,
        bannedUntil: until,
        disabled: disabled,
        message: message,
      );
    }, timeout: const Duration(seconds: 10));

    // Audit trail for the admin console. Best effort only.
    try {
      await _db.collection('moderationActions').add({
        'userId': uid,
        'action': outcome.disabled
            ? 'disabled'
            : (outcome.bannedUntil != null ? 'temporary_ban' : 'warning'),
        'strikes': outcome.strikes,
        'reason': reason,
        'source': 'word_filter',
        'createdAt': FieldValue.serverTimestamp(),
      });
    } catch (_) {}

    return outcome;
  }

  // ------------------------------------------------------------------
  // Helpers
  // ------------------------------------------------------------------

  static String _friendlyAuthError(fb_auth.FirebaseAuthException e) {
    switch (e.code) {
      case 'email-already-in-use':
        return 'An account with this email already exists';
      case 'invalid-email':
        return 'Enter a valid email address';
      case 'weak-password':
        return 'Password is too weak — use at least 6 characters';
      case 'user-not-found':
      case 'wrong-password':
      case 'invalid-credential':
        return 'Invalid email or password';
      case 'network-request-failed':
        return 'Could not reach Firebase — check your internet connection';
      case 'too-many-requests':
        return 'Too many attempts from this device. Please wait a while and try again.';
      default:
        return e.message ?? 'Authentication failed';
    }
  }
}