// Run the focused suites together to avoid repeated platform builds.
import 'compatibility_test.dart' as compatibility;
import 'plugin_integration_test.dart' as feed;
import 'streaming_test.dart' as streaming;

void main() {
  feed.main();
  streaming.main();
  compatibility.main();
}
