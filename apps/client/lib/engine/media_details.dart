import 'dart:ui' show Size;

import 'player_engine.dart';

/// What the server knows about a file, for [BrowserEngine.open]: a browser
/// does not list the tracks and cannot play every format.
class MediaDetails {
  const MediaDetails({
    required this.tracks,
    this.matroska = false,
    this.duration,
    this.conversion,
    this.subtitles,
    this.codedSize,
    this.audio,
  });

  /// From `GET /api/files/{id}`. `conversion=1` and `subtitles=1` add their parts.
  factory MediaDetails.fromJson(Map<String, dynamic> json) {
    MediaTrack track(Object? value, TrackKind kind) {
      final json = value as Map<String, dynamic>;
      return MediaTrack(
        id: '${json['index']}',
        kind: kind,
        title: json['title'] as String?,
        language: json['language'] as String?,
        codec: json['codec'] as String?,
        isDefault: json['default'] as bool,
        isForced: json['forced'] as bool,
      );
    }

    return MediaDetails(
      tracks: [
        for (final t in json['audioTracks'] as List) track(t, TrackKind.audio),
        for (final t in json['subtitleTracks'] as List) track(t, TrackKind.subtitle),
      ],
      matroska: (json['container'] as String).contains('matroska'),
      duration: json['durationMs'] == null ? null : _ms(json['durationMs']),
      conversion: json['conversion'] == null
          ? null
          : ConversionDetails.fromJson(json['conversion'] as Map<String, dynamic>),
      subtitles: switch (json['subtitles']) {
        {'revision': final String revision, 'tracks': final List<dynamic> tracks} => (
          revision: revision,
          tracks: [for (final index in tracks) '$index'],
        ),
        _ => null,
      },
      codedSize: switch (json['video']) {
        {'width': final int width, 'height': final int height} => Size(width.toDouble(), height.toDouble()),
        _ => null,
      },
    );
  }

  /// The audio and subtitle tracks in the file. On the web the id of a track
  /// is its ffprobe stream index.
  final List<MediaTrack> tracks;
  final Duration? duration;

  /// Whether it is an MKV file.
  final bool matroska;

  /// Null if the server cannot help with this file.
  final ConversionDetails? conversion;

  /// The ids of the subtitle tracks that the server can extract, all of them
  /// ASS. Null if there are none.
  final ({String revision, List<String> tracks})? subtitles;

  /// The size of the picture in the file, before its pixels are made square.
  final Size? codedSize;

  /// The id of the audio track to play. A browser that opens the file itself
  /// may choose another one.
  final String? audio;

  MediaDetails withAudio(String? id) => MediaDetails(
    tracks: tracks,
    matroska: matroska,
    duration: duration,
    conversion: conversion,
    subtitles: subtitles,
    codedSize: codedSize,
    audio: id,
  );

  /// The audio tracks, with [playing] as the selected one.
  List<MediaTrack> audioTracks({required String? playing}) => List.unmodifiable([
    for (final t in tracks)
      if (t.kind == TrackKind.audio) t.selected(t.id == playing),
  ]);
}

extension SelectedTrack on MediaTrack {
  MediaTrack selected(bool isSelected) => MediaTrack(
    id: id,
    kind: kind,
    title: title,
    language: language,
    codec: codec,
    isDefault: isDefault,
    isForced: isForced,
    isSelected: isSelected,
  );
}

/// How the server can copy the picture of a file for MediaSource
/// (server/README.md, "Browser playback of MKV and MP4 files").
class ConversionDetails {
  const ConversionDetails({
    required this.revision,
    required this.videoCodec,
    required this.containerStart,
    required this.firstPicture,
    required this.mediaOffset,
    required this.audio,
  });

  factory ConversionDetails.fromJson(Map<String, dynamic> json) => ConversionDetails(
    revision: json['revision'] as String,
    videoCodec: json['videoCodec'] as String,
    containerStart: _ms(json['containerStartMs']),
    firstPicture: _ms(json['firstPictureMs']),
    mediaOffset: _ms(json['mediaOffsetMs']),
    audio: {
      for (final t in json['audioTracks'] as List)
        '${t['index']}': (codec: t['codec'] as String?, copy: t['copy'] as bool),
    },
  );

  final String revision;

  /// For `MediaSource.isTypeSupported`.
  final String videoCodec;

  /// Position 0 in the file's own timestamps. Can be below zero.
  final Duration containerStart;

  /// The position of the first picture. Sound can start earlier.
  final Duration firstPicture;

  /// Added to the file's own timestamps in every copy, so that none is below zero.
  final Duration mediaOffset;

  /// By track id: the codec in MP4, null if it does not fit there, and whether
  /// the server copies this track. It converts every track.
  final Map<String, ({String? codec, bool copy})> audio;
}

Duration _ms(Object? value) => Duration(microseconds: ((value as num) * 1000).round());
