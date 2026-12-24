import 'package:flutter/widgets.dart';

// An idle Flutter engine for RunnerTests. The XCTest controls both native
// slots and measures them without starting the example feed in parallel.
void main() => runApp(const SizedBox.shrink());
