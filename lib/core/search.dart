import 'models.dart';

/// Tashkeel, Quranic marks, tatweel and direction marks, which are often in
/// one spelling and not the other, and apostrophes ("Qur'an").
final _ignored = RegExp(
    r"['`\u2018\u2019\u02BE\u02BF\u0610-\u061A\u061C\u0640\u064B-\u065F\u0670\u06D6-\u06DC\u06DF-\u06E8\u06EA-\u06ED"
    r'\u200B-\u200F\u202A-\u202E\u2066-\u2069]');

/// Runs of spaces, underscores and every kind of dash.
final _gaps = RegExp(r'[\s_\-\u2010-\u2015]+');

/// Arabic letters that are typed in more than one way, including on Persian
/// and Urdu keyboards.
const _letters = {
  'أ': 'ا', 'إ': 'ا', 'آ': 'ا', 'ٱ': 'ا', //
  'ى': 'ي', 'ئ': 'ي', 'ی': 'ي', //
  'ؤ': 'و', 'ك': 'ک', //
  'ة': 'ه', 'ہ': 'ه', 'ۃ': 'ه',
};
final _variants = RegExp('[${_letters.keys.join()}]');

/// [text] without the differences that don't matter when looking for it, so
/// "al mulk 1-10" finds "Al-Mulk 1–10" and "الرحمن" finds "ٱلرَّحْمَٰن".
String searchKey(String text) => text
    .toLowerCase()
    .replaceAll(_ignored, '')
    .replaceAllMapped(_variants, (m) => _letters[m[0]]!)
    .replaceAll(_gaps, ' ')
    .trim();

/// A project that was found, and the label of the part it was found by when
/// its title doesn't say.
typedef SearchResult = ({Project project, String? part});

/// The [projects] with [query] in the title or in the label of a part, in the
/// same order. A blank one finds them all.
List<SearchResult> searchProjects(List<Project> projects, String query) {
  final key = searchKey(query);
  if (key.isEmpty) return [for (final p in projects) (project: p, part: null)];
  bool found(String text) => searchKey(text).contains(key);
  return [
    for (final p in projects)
      if (found(p.title))
        (project: p, part: null)
      else if (p.segments.map((s) => s.label).where(found).firstOrNull case final part?)
        (project: p, part: part),
  ];
}
