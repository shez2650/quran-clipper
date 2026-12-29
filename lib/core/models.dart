import 'dart:convert';
import 'dart:math';

/// One recited part of the source, in seconds.
class Segment {
  Segment({required this.id, required this.start, required this.end, this.label = ''});

  final String id;
  double start;
  double end;
  String label;

  double get length => end - start;

  Segment copy() => Segment(id: id, start: start, end: end, label: label);

  Map<String, dynamic> toJson() => {'id': id, 'start': start, 'end': end, 'label': label};

  factory Segment.fromJson(Map<String, dynamic> j) => Segment(
        id: j['id'] as String,
        start: (j['start'] as num).toDouble(),
        end: (j['end'] as num).toDouble(),
        label: (j['label'] as String?) ?? '',
      );
}

/// A place in the Quran by its numbers only, such as 2:255. The app never
/// holds the wording or a translation.
class AyahRef {
  const AyahRef(this.surah, this.ayah);

  static const surahs = 114;

  final int surah;
  final int ayah;

  /// How many ayahs a surah has is not checked: counts differ between
  /// numbering traditions, and the app has no reviewed source for them.
  bool get isValid => surah >= 1 && surah <= surahs && ayah >= 1;

  /// The ayah after this one, in the same surah.
  AyahRef get next => AyahRef(surah, ayah + 1);

  @override
  bool operator ==(Object other) => other is AyahRef && other.surah == surah && other.ayah == ayah;

  @override
  int get hashCode => Object.hash(surah, ayah);

  @override
  String toString() => '$surah:$ayah';
}

/// One boundary on the reference track: from [sourceTime] the recording is at
/// [ref], or the caption is blank. It holds until the next cue in the same
/// part, or the end of the part, so moving one boundary never moves another.
///
/// Reciting an ayah again is another cue with an [id] of its own. Cues belong
/// to a part ([segmentId]) and keep the recording's own times, so they go
/// wherever their part goes and never change it. See core/ayah_timing.dart
/// for where they land on the final timeline.
class AyahCue {
  const AyahCue({
    required this.id,
    required this.segmentId,
    required this.sourceTime,
    this.ref,
    this.label = '',
    this.checkedStart,
    this.checkedEnd,
  });

  /// A new cue in [part], checked against the part as it is cut now.
  AyahCue.mark(Segment part, double sourceTime, AyahRef? ref, {String label = ''})
      : this(
          id: newId(),
          segmentId: part.id,
          sourceTime: sourceTime,
          ref: ref,
          label: label,
          checkedStart: part.start,
          checkedEnd: part.end,
        );

  final String id;
  final String segmentId;

  /// Seconds into the source recording, like [Segment.start].
  final double sourceTime;

  /// Null for a blank: the audio carries on with no caption.
  final AyahRef? ref;

  /// The editor's own note, such as "second half".
  final String label;

  /// How the part was cut when the editor last placed or checked this cue. A
  /// part cut differently since may have changed what the cue covers.
  final double? checkedStart, checkedEnd;

  bool get isBlank => ref == null;

  /// The same cue at [sourceTime] in [part], checked against its cut now.
  AyahCue placedIn(Segment part, double sourceTime) => AyahCue(
        id: id,
        segmentId: part.id,
        sourceTime: sourceTime,
        ref: ref,
        label: label,
        checkedStart: part.start,
        checkedEnd: part.end,
      );

  AyahCue withRef(AyahRef? ref, {required String label}) => AyahCue(
        id: id,
        segmentId: segmentId,
        sourceTime: sourceTime,
        ref: ref,
        label: label,
        checkedStart: checkedStart,
        checkedEnd: checkedEnd,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'segmentId': segmentId,
        'sourceTime': sourceTime,
        'surah': ref?.surah,
        'ayah': ref?.ayah,
        'label': label,
        'checkedStart': checkedStart,
        'checkedEnd': checkedEnd,
      };

  /// The cues saved as [json], each read on its own, so a damaged one never
  /// takes the others, or the project, with it.
  ///
  /// Anything that can't be right is left out and returned as it was saved,
  /// for [Project.damagedCues]. Every cue comes back with an id of its own:
  /// one whose id is missing, or already taken, gets a new one, as nothing
  /// else refers to it.
  static ({List<AyahCue> cues, List<Object?> damaged}) decodeAll(Object? json) {
    final cues = <AyahCue>[], damaged = <Object?>[];
    final ids = <String>{};
    for (final entry in json is List ? json : [?json]) {
      final cue = _decode(entry);
      if (cue == null) {
        damaged.add(_savable(entry));
        continue;
      }
      var id = cue.id;
      while (id.trim().isEmpty || !ids.add(id)) {
        id = newId();
      }
      cues.add(id == cue.id ? cue : cue._withId(id));
    }
    return (cues: cues, damaged: damaged);
  }

  /// Null unless [json] says everything a cue needs. Nothing is guessed or
  /// rounded: a half-written reference is not a blank, nor 2.5 an ayah.
  static AyahCue? _decode(Object? json) {
    if (json is! Map || !json.containsKey('surah') || !json.containsKey('ayah')) return null;
    final AyahRef? ref;
    switch ((json['surah'], json['ayah'])) {
      case (null, null):
        ref = null;
      case (final int surah, final int ayah) when AyahRef(surah, ayah).isValid:
        ref = AyahRef(surah, ayah);
      default:
        return null;
    }
    bool time(Object? v) => v is num && v.isFinite && v >= 0;
    final (id, part, label) = (json['id'], json['segmentId'], json['label']);
    final (at, start, end) = (json['sourceTime'], json['checkedStart'], json['checkedEnd']);
    if (part is! String || part.isEmpty || !time(at) || label is! String?) return null;
    final unchecked = start == null && end == null;
    if (!unchecked && !(time(start) && time(end) && (start as num) < (end as num))) return null;
    return AyahCue(
      id: id is String ? id : '',
      segmentId: part,
      sourceTime: (at as num).toDouble(),
      ref: ref,
      label: label ?? '',
      checkedStart: (start as num?)?.toDouble(),
      checkedEnd: (end as num?)?.toDouble(),
    );
  }

  /// [entry], or its text if it couldn't be saved again: 1e999 is read as
  /// infinity, which JSON can't hold.
  static Object? _savable(Object? entry) {
    try {
      jsonEncode(entry);
      return entry;
    } catch (_) {
      return '$entry';
    }
  }

  AyahCue _withId(String id) => AyahCue(
        id: id,
        segmentId: segmentId,
        sourceTime: sourceTime,
        ref: ref,
        label: label,
        checkedStart: checkedStart,
        checkedEnd: checkedEnd,
      );
}

class Project {
  Project({
    required this.id,
    required this.title,
    required this.audioPath,
    this.videoPath,
    this.videoHeight,
    this.videoRequestedHeight,
    this.sourceUrl,
    this.duration = 0,
    this.reverbOnly = false,
    this.keepOriginal = false,
    List<Segment>? segments,
    List<AyahCue>? cues,
    List<Object?>? damagedCues,
    DateTime? created,
    DateTime? updated,
  })  : segments = segments ?? [],
        cues = cues ?? [],
        damagedCues = damagedCues ?? [],
        created = created ?? DateTime.now(),
        updated = updated ?? DateTime.now();

  final String id;
  String title;

  /// File used for playback, waveform and audio rendering.
  String audioPath;

  /// File with picture, if any. Same as [audioPath] for a local video file.
  String? videoPath;

  /// Height of the picture in [videoPath], once known.
  int? videoHeight;

  /// The highest quality (height) asked of YouTube for [videoPath], so an
  /// export at a higher one knows whether a sharper copy is worth trying.
  int? videoRequestedHeight;

  /// YouTube link the project was imported from.
  String? sourceUrl;

  /// Source length in seconds.
  double duration;

  /// Put straight through the reverb with no cutting: one part covering the
  /// whole source. See [useWholeFile].
  bool reverbOnly;

  /// Copy the source bytes without rendering, effects or trimming.
  bool keepOriginal;
  List<Segment> segments;

  /// The ayah reference track, in no particular order. Cues of a part that
  /// was deleted are kept, to be reviewed or to return with it on undo.
  List<AyahCue> cues;

  /// Saved cues that could not be read, exactly as they were saved. They are
  /// saved again with the rest until the editor has seen and removed them.
  List<Object?> damagedCues;
  final DateTime created;
  DateTime updated;

  double get stitchedLength => segments.fold(0.0, (a, s) => a + s.length);

  /// Whether the source's length is known, which using the whole file needs.
  bool get canUseWholeFile => duration > 0;

  /// Whether an export can use the picture: it's here, or can be fetched.
  bool get canUseFootage => videoPath != null || sourceUrl != null;

  /// Skips marking: the whole source becomes one part.
  void useWholeFile() {
    keepOriginal = false;
    reverbOnly = true;
    segments = [Segment(id: newId(), start: 0, end: duration)];
  }

  /// Keep the source untouched, including when its duration is unknown.
  void useOriginal() {
    keepOriginal = true;
    reverbOnly = false;
    segments = [];
  }

  /// Back to marking parts by hand, starting from none.
  void useForClipping() {
    keepOriginal = false;
    reverbOnly = false;
    segments = [];
  }

  /// A separate copy, parts included, that later changes to this one don't
  /// reach.
  Project copy() => Project.fromJson(toJson());

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'audioPath': audioPath,
        'videoPath': videoPath,
        'videoHeight': videoHeight,
        'videoRequestedHeight': videoRequestedHeight,
        'sourceUrl': sourceUrl,
        'duration': duration,
        'reverbOnly': reverbOnly,
        'keepOriginal': keepOriginal,
        'segments': segments.map((s) => s.toJson()).toList(),
        // Left out when there are none, so projects without them stay as they were.
        if (cues.isNotEmpty || damagedCues.isNotEmpty) 'cues': [...cues.map((c) => c.toJson()), ...damagedCues],
        'created': created.toIso8601String(),
        'updated': updated.toIso8601String(),
      };

  factory Project.fromJson(Map<String, dynamic> j) {
    final (:cues, :damaged) = AyahCue.decodeAll(j['cues']);
    return Project(
      id: j['id'] as String,
      title: j['title'] as String,
      audioPath: j['audioPath'] as String,
      videoPath: j['videoPath'] as String?,
      videoHeight: (j['videoHeight'] as num?)?.toInt(),
      videoRequestedHeight: (j['videoRequestedHeight'] as num?)?.toInt(),
      sourceUrl: j['sourceUrl'] as String?,
      duration: (j['duration'] as num?)?.toDouble() ?? 0,
      reverbOnly: j['reverbOnly'] as bool? ?? false,
      keepOriginal: j['keepOriginal'] as bool? ?? false,
      segments: ((j['segments'] as List?) ?? [])
          .map((e) => Segment.fromJson(Map<String, dynamic>.from(e as Map)))
          .toList(),
      cues: cues,
      damagedCues: damaged,
      created: DateTime.tryParse(j['created'] as String? ?? ''),
      updated: DateTime.tryParse(j['updated'] as String? ?? ''),
    );
  }
}

enum AudioFormat {
  mp3('MP3', 'mp3', lossy: true),
  m4a('M4A (AAC)', 'm4a', lossy: true),
  opus('Opus', 'opus', lossy: true),
  wav('WAV', 'wav', lossy: false),
  flac('FLAC', 'flac', lossy: false);

  const AudioFormat(this.label, this.extension, {required this.lossy});
  final String label;
  final String extension;
  final bool lossy;
}

enum JoinMode {
  hardCut('Hard cut', 'Straight back to back (with an inaudible de-click)'),
  fade('Fade out / in', 'Each part fades out, the next fades in'),
  crossfade('Crossfade', 'Parts overlap and blend into each other'),
  gap('Silent gap', 'A short pause between parts');

  const JoinMode(this.label, this.description);
  final String label;
  final String description;
}

enum VideoMode {
  none('Audio only', 'Just the audio file'),
  stillImage('Still image', 'Audio over a picture (or a plain title card)'),
  original('Original footage', 'Keep the video for the recited parts');

  const VideoMode(this.label, this.description);
  final String label;
  final String description;
}

/// The shape of a [VideoMode.stillImage] video. Original footage always keeps
/// the shape it was filmed in. Exact pixels: `stillFrameSize` in render.dart.
enum VideoOrientation {
  landscape('Landscape', '16:9'),
  portrait('Portrait', '9:16');

  const VideoOrientation(this.label, this.ratio);
  final String label;
  final String ratio;
}

/// How loud the masjid reverb is, as a change to its tuned level.
enum ReverbAmount {
  light('Light', -4),
  normal('Normal', 0),
  strong('Strong', 4);

  const ReverbAmount(this.label, this.offsetDb);
  final String label;
  final double offsetDb;
}

class ExportSettings {
  ExportSettings({
    this.format = AudioFormat.mp3,
    this.bitrateKbps = 192,
    this.join = JoinMode.hardCut,
    this.joinSeconds = 0.5,
    this.normalize = false,
    this.fadeEdges = false,
    this.video = VideoMode.none,
    this.imagePath,
    this.orientation = VideoOrientation.landscape,
    this.videoHeight = 720,
    this.masjidReverb = false,
    this.reverbAmount = ReverbAmount.normal,
    this.reverbSparkle = true,
  });

  AudioFormat format;
  int bitrateKbps;
  JoinMode join;

  /// Length of the fade, crossfade or gap. Ignored for [JoinMode.hardCut].
  double joinSeconds;

  /// EBU R128 loudness normalisation of the whole result.
  bool normalize;

  /// Fade in at the very start and out at the very end of the result.
  bool fadeEdges;
  VideoMode video;

  /// Picture for [VideoMode.stillImage]. A title card is generated when null.
  String? imagePath;

  /// Shape of the picture for [VideoMode.stillImage]. Ignored for footage.
  VideoOrientation orientation;

  /// The "p" of the resolution: the picture's height, or its width when a
  /// still image is [VideoOrientation.portrait] (720 is then 720 x 1280).
  int videoHeight;

  /// Long, dark, wide reverb with a light clean-up of the voice before it.
  bool masjidReverb;
  ReverbAmount reverbAmount;

  /// Faint octave-up shimmer in the reverb.
  bool reverbSparkle;

  ExportSettings copy() => ExportSettings.fromJson(toJson());

  /// These settings for a whole file going straight through the reverb.
  ExportSettings forWholeFile() => copy()
    ..masjidReverb = true
    ..join = JoinMode.hardCut;

  /// These settings for one part in an audio file of its own: nothing is
  /// joined to it, and there is no picture.
  ExportSettings forSeparateFiles() => copy()
    ..join = JoinMode.hardCut
    ..video = VideoMode.none;

  /// What "make these my defaults" saves from the reverb-only screen. That
  /// screen forces the reverb on and has no join options, so those stay as
  /// they were in [saved] and ordinary exports aren't changed by accident.
  ExportSettings defaultsKeeping(ExportSettings saved) => copy()
    ..masjidReverb = saved.masjidReverb
    ..join = saved.join
    ..joinSeconds = saved.joinSeconds;

  /// What "make these my defaults" saves for separate files. How parts are
  /// joined and the picture aren't shown then, so they stay as they were in
  /// [saved], whatever has happened to them out of sight.
  ExportSettings separateDefaultsKeeping(ExportSettings saved) => copy()
    ..join = saved.join
    ..joinSeconds = saved.joinSeconds
    ..video = saved.video
    ..imagePath = saved.imagePath
    ..orientation = saved.orientation
    ..videoHeight = saved.videoHeight;

  Map<String, dynamic> toJson() => {
        'format': format.name,
        'bitrateKbps': bitrateKbps,
        'join': join.name,
        'joinSeconds': joinSeconds,
        'normalize': normalize,
        'fadeEdges': fadeEdges,
        'video': video.name,
        'imagePath': imagePath,
        'orientation': orientation.name,
        'videoHeight': videoHeight,
        'masjidReverb': masjidReverb,
        'reverbAmount': reverbAmount.name,
        'reverbSparkle': reverbSparkle,
      };

  factory ExportSettings.fromJson(Map<String, dynamic> j) {
    T pick<T extends Enum>(List<T> values, Object? name, T fallback) =>
        values.firstWhere((v) => v.name == name, orElse: () => fallback);
    return ExportSettings(
      format: pick(AudioFormat.values, j['format'], AudioFormat.mp3),
      bitrateKbps: (j['bitrateKbps'] as num?)?.toInt() ?? 192,
      join: pick(JoinMode.values, j['join'], JoinMode.hardCut),
      joinSeconds: (j['joinSeconds'] as num?)?.toDouble() ?? 0.5,
      normalize: j['normalize'] as bool? ?? false,
      fadeEdges: j['fadeEdges'] as bool? ?? false,
      video: pick(VideoMode.values, j['video'], VideoMode.none),
      imagePath: j['imagePath'] as String?,
      orientation: pick(VideoOrientation.values, j['orientation'], VideoOrientation.landscape),
      videoHeight: (j['videoHeight'] as num?)?.toInt() ?? 720,
      masjidReverb: j['masjidReverb'] as bool? ?? false,
      reverbAmount: pick(ReverbAmount.values, j['reverbAmount'], ReverbAmount.normal),
      reverbSparkle: j['reverbSparkle'] as bool? ?? true,
    );
  }
}

final _rand = Random();

String newId() =>
    '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}${_rand.nextInt(1 << 30).toRadixString(36)}';
