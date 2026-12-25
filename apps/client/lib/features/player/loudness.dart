/// The loudness that every video is brought to, in LUFS.
const targetLoudness = -16.0;

/// The gain in dB for an audio track with this [loudness]: none if it is not
/// known. Very quiet sound is not raised all the way, because its noise would
/// come up with it.
double gainFor(double? loudness) => loudness == null ? 0 : (targetLoudness - loudness).clamp(-20.0, 15.0);
