// One build/launch for the strict policy suite. Individual files stay runnable.
import 'apple_managed_network_test.dart' as network;
import 'apple_hls_forbidden_test.dart' as hls;
import 'apple_bounded_replacement_test.dart' as overlap;
import 'apple_bounded_buffer_test.dart' as buffer;
import 'apple_hardware_required_test.dart' as hardware;
import 'apple_session_replacement_test.dart' as replacement;
import 'apple_audio_policy_test.dart' as audio;
import 'apple_dash_playback_test.dart' show registerDashNetworkTests;

void main() {
  network.main();
  hls.main();
  registerDashNetworkTests();
  buffer.main();
  overlap.main();
  hardware.main();
  replacement.main();
  audio.main();
}
