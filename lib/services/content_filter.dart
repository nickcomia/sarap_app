/// Checks review text for hateful, abusive or profane language.
///
/// Handles repeated letters ("tangaaa"), symbol and number swaps ("g4g0",
/// "b0b0", "8080"), dots/dashes between letters ("t.a.n.g.a") and whole
/// words only, so "putahe" or "class" are not flagged. It cannot catch
/// everything, which is why an admin still reads every review before it
/// goes public.
///
/// Every hit gives the writer a strike (warning, then bans, then a disabled
/// account), so the list holds clearly abusive words only. Words that are
/// also normal food or everyday words are left out on purpose: "boba",
/// "leche" (leche flan), "hayop", "animal" (animal fries), "bulok",
/// "pucha", "paki" (means "please") and mild words like "stupid" or "damn".
class FilterResult {
  final bool blocked;
  final String? term;
  const FilterResult.clean()
      : blocked = false,
        term = null;
  const FilterResult.blocked(this.term) : blocked = true;
}

class ContentFilter {
  ContentFilter._();

  /// Starter list. Extend it with more slurs and local insults over time.
  /// Write each word in plain letters: number and symbol spellings
  /// ("b0b0", "8080") are converted before the check.
  static const List<String> _terms = [
    // English profanity / abuse
    'fuck', 'fucks', 'fucked', 'fucking', 'fuckin', 'fucker', 'fuckers',
    'motherfucker', 'motherfuckers', 'motherfucking', 'dumbfuck',
    'fuk', 'fuq', 'fck', 'fcuk',
    'shit', 'shits', 'shitty', 'shithead', 'dipshit', 'horseshit',
    'bullshit', 'piece of shit',
    'bitch', 'bitches', 'bitchy', 'son of a bitch',
    'asshole', 'assholes', 'dumbass', 'jackass',
    'bastard', 'bastards', 'dickhead', 'cunt', 'cunts', 'twat', 'wanker',
    'prick', 'bollocks', 'pussy', 'cocksucker', 'douchebag', 'scumbag',
    'slut', 'sluts', 'whore', 'whores',
    'kill yourself', 'kys',
    // Hate terms
    'nigger', 'niggers', 'nigga', 'niggas', 'faggot', 'faggots', 'fag',
    'retard', 'retards', 'retarded', 'tranny', 'trannies', 'shemale',
    'chink', 'chinks', 'kike', 'spic', 'gook', 'wetback', 'towelhead',
    'beaner',
    // Filipino / Taglish: "putang ina" and its spellings
    'putangina', 'putang ina', 'putanginamo', 'putangina mo', 'putanginang',
    'tangina', 'tang ina', 'tanginamo', 'tangina mo', 'tanginang',
    'kinangina', 'kingina', 'kinginamo', 'ampota', 'amputa', 'putragis',
    'putres', 'puta', 'punyeta', 'punyemas', 'pakshet', 'pakshit',
    'pakingshet', 'pakyu', 'pak yu',
    // Filipino / Taglish: insults
    'gago', 'gagu', 'gagong', 'gaga', 'ulol', 'olol', 'bobo', 'bobong',
    'tanga', 'tangang', 'tarantado', 'tarantada', 'siraulo', 'sira ulo',
    'sirang ulo', 'pokpok', 'hinayupak', 'hayupak', 'kupal', 'gunggong',
    'engot', 'shunga', 'inutil', 'bwisit', 'buwisit', 'bwiset', 'lintik',
    'walanghiya', 'walang hiya',
    // Filipino / Taglish: vulgar and sexual
    'puki', 'pukinangina', 'pekpek', 'kantot', 'kantutan', 'jakol', 'burat',
    'tamod', 'salsal', 'hindot', 'iyot',
    // Bisaya
    'yawa', 'pisti',
  ];

  /// Number and symbol swaps. "1" is handled separately because it can
  /// stand for either "i" or "l" ("t4ng1n4" or "kupa1").
  static const Map<String, String> _leet = {
    '@': 'a',
    '0': 'o',
    '3': 'e',
    '\$': 's',
    '5': 's',
    '4': 'a',
    '7': 't',
    '8': 'b',
    '6': 'g',
    '9': 'g',
  };

  static final List<MapEntry<String, RegExp>> _patterns = [
    for (final t in _terms) MapEntry(t, _buildPattern(t)),
  ];

  static RegExp _buildPattern(String term) {
    const sep = r'[.\-_]?';
    final pieces = <String>[];
    for (final ch in term.split('')) {
      pieces.add(ch == ' ' ? r'[\s.\-_]*' : '$ch+');
    }
    return RegExp('(?<![a-z0-9])${pieces.join(sep)}(?![a-z0-9])');
  }

  /// Lower-cases the text and turns number/symbol swaps back into letters.
  /// [one] is the letter used for "1".
  static String _normalize(String input, {required String one}) {
    final b = StringBuffer();
    for (final ch in input.toLowerCase().split('')) {
      b.write(ch == '1' ? one : (_leet[ch] ?? ch));
    }
    return b.toString();
  }

  static FilterResult check(String text) {
    // "1" can mean "i" or "l", so the text is checked both ways.
    final versions = [
      _normalize(text, one: 'i'),
      _normalize(text, one: 'l'),
    ];
    for (final v in versions) {
      for (final p in _patterns) {
        if (p.value.hasMatch(v)) return FilterResult.blocked(p.key);
      }
    }
    return const FilterResult.clean();
  }
}