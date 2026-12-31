class MediaRoot {
  const MediaRoot({required this.id, required this.name, required this.kind});

  factory MediaRoot.fromJson(Map<String, dynamic> json) =>
      MediaRoot(id: json['id'] as String, name: json['name'] as String, kind: json['kind'] as String);

  final String id;
  final String name;

  /// `anime`, `stream`, `movie` or `tv`.
  final String kind;
}

class Listing {
  const Listing({required this.path, required this.entries});

  factory Listing.fromJson(Map<String, dynamic> json) => Listing(
    path: json['path'] as String,
    entries: [for (final e in json['entries'] as List) Entry.fromJson(e as Map<String, dynamic>)],
  );

  /// Relative to the root, normalised by the server, '' for the root itself.
  final String path;
  final List<Entry> entries;
}

sealed class Entry {
  const Entry(this.name);

  factory Entry.fromJson(Map<String, dynamic> json) => switch (json['type']) {
    'folder' => FolderEntry(json['name'] as String),
    'file' => FileEntry(
      json['name'] as String,
      fileId: json['fileId'] as String,
      sizeBytes: (json['sizeBytes'] as num).toInt(),
      itemId: json['itemId'] as String?,
      duration: json['durationMs'] == null ? null : Duration(milliseconds: (json['durationMs'] as num).round()),
      smallerCopyBytes: (json['smallerCopyBytes'] as num?)?.toInt(),
      displayTitle: json['displayTitle'] as String?,
      canEditTitle: json.containsKey('displayTitle'),
      series: json['series'] == null ? null : SeriesInfo.fromJson(json['series'] as Map<String, dynamic>),
    ),
    final type => throw FormatException('Unknown entry type: $type'),
  };

  final String name;
}

class FolderEntry extends Entry {
  const FolderEntry(super.name);
}

class FileEntry extends Entry {
  const FileEntry(
    super.name, {
    required this.fileId,
    required this.sizeBytes,
    this.duration,
    this.itemId,
    this.smallerCopyBytes,
    this.series,
    this.displayTitle,
    this.canEditTitle = false,
  });

  final String fileId;

  /// What watch state belongs to. It survives a new file, for example when an
  /// archive replaces a recording. Null from an older server.
  final String? itemId;
  final int sizeBytes;
  final Duration? duration;

  /// Estimated size of the smaller copy that the server can make for a
  /// download. Null if it cannot, or if it is an older server. Until the server
  /// has read the file, this is only likely; `Api.smallerCopyBytes` is certain.
  final int? smallerCopyBytes;

  /// What the server read from the file and folder names. Null if it found no
  /// series, or if it is an older server.
  final SeriesInfo? series;

  /// Folder display only. Older servers omit the field, newer ones send
  /// null when there is no correction yet.
  final String? displayTitle;
  final bool canEditTitle;
}

/// The server identifies a series independently of its display title.
class SeriesInfo {
  const SeriesInfo({required this.title, this.key, this.season, this.episode, this.special});

  factory SeriesInfo.fromJson(Map<String, dynamic> json) => SeriesInfo(
    key: json['key'] as String?,
    title: json['title'] as String,
    season: (json['season'] as num?)?.toInt(),
    episode: json['episode'] as num?,
    special: json['special'] as String?,
  );

  final String title;
  final String? key;

  Map<String, Object?> toJson() => {
    'key': ?key,
    'title': title,
    'season': ?season,
    'episode': ?episode,
    'special': ?special,
  };

  /// 0 holds the specials.
  final int? season;

  /// Can be a fraction, such as 12.5 for a recap between two episodes.
  final num? episode;

  /// `ova`, `ona`, `special`, `extra`, `opening` or `ending`; null for a
  /// regular episode or a movie.
  final String? special;

  /// `Season 2 · Episode 3` or `Season 2 · OVA 1`. Null if only the title is
  /// known, as for a movie.
  String? get details {
    final kind = switch (special) {
      'ova' => 'OVA',
      'ona' => 'ONA',
      'extra' => 'Extra',
      'opening' => 'Opening',
      'ending' => 'Ending',
      null when season != 0 => null,
      // Also a kind that only a newer server knows: it is no regular episode.
      _ => 'Special',
    };
    final number = switch (episode) {
      null => null,
      final n when n == n.truncate() => '${n.toInt()}',
      final n => '$n',
    };
    final parts = [
      if (season != null && season != 0) 'Season $season',
      if (kind != null || number != null) [kind ?? 'Episode', ?number].join(' '),
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }
}
