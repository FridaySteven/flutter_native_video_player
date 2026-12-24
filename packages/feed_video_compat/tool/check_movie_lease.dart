// Run with "fvm dart tool/check_movie_lease.dart" on a POSIX host.
// File locks belong to a process. Two test instances alone cannot exercise
// the lock held by a live player in another process.
import 'dart:convert';
import 'dart:io';

import 'package:feed_video_compat/src/movie_files.dart';

Future<void> main(List<String> args) async {
  if (args.isNotEmpty) {
    final store = MovieFiles(Directory(args.single));
    final folder = await store.create();
    await File('${folder.path}/remuxed.mp4').writeAsBytes([1, 2, 3]);
    stdout.writeln(folder.path);
    await stdout.flush();
    await stdin.drain<void>();
    // Simulate a process exiting without disposing its controller.
    exit(await store.root.exists() ? 0 : 2);
  }

  final temporary = await Directory.systemTemp.createTemp('movie-lock-test-');
  try {
    await check(temporary);
  } finally {
    await temporary.delete(recursive: true);
  }
}

Future<void> check(Directory temporary) async {
  const deadline = Duration(seconds: 15);
  final store = MovieFiles(temporary);
  final child = await Process.start(Platform.resolvedExecutable, [
    Platform.script.toFilePath(),
    temporary.path,
  ]);
  final errors = child.stderr.transform(utf8.decoder).join();
  try {
    final path = await child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(deadline);
    final folder = Directory(path);
    if (folder.parent.path != store.root.path) {
      throw StateError('Unexpected movie directory');
    }
    await store.reclaim().timeout(deadline);
    if (!await File('$path/remuxed.mp4').exists()) {
      throw StateError('Removed an active movie');
    }
    await child.stdin.close();
    if (await child.exitCode.timeout(deadline) != 0) {
      throw StateError('Playback subprocess failed. ${await errors}');
    }
    await store.reclaim().timeout(deadline);
    if (await folder.exists()) {
      throw StateError('Did not reclaim the abandoned movie');
    }
    stdout.writeln('Protected the live movie and reclaimed it after exit.');
  } finally {
    await child.stdin.close();
    await child.exitCode.timeout(
      deadline,
      onTimeout: () {
        child.kill();
        return child.exitCode;
      },
    );
  }
}
