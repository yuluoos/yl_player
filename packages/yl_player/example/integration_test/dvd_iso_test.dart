import 'support/disc_playback.dart';

void main() => checkDiscPlayback(
  disc: 'DVD',
  asset: 'dvd_titles.iso.gz.bin',
  seekSeconds: 11,
  captureScreenMarkers: const bool.fromEnvironment('YL_DVD_SCREEN_RECEIPT'),
);
