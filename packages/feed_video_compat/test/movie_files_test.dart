import 'dart:io';

import 'package:feed_video_compat/src/movie_files.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temporary;
  late MovieFiles store;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('movie-files-test-');
    store = MovieFiles(temporary);
  });

  tearDown(() async {
    await temporary.delete(recursive: true);
  });

  Future<Directory> abandoned({String? marker = 'feed_video_compat/1'}) async {
    await store.root.create();
    final folder = await store.root.createTemp('feed-movie-${pid + 1}-');
    if (marker != null) {
      await File('${folder.path}/.owner').writeAsString(marker);
    }
    return folder;
  }

  test(
    'a live copy survives startup in another instance until release',
    () async {
      final active = await store.create();
      addTearDown(() => store.release(active));
      final copy = await File(
        '${active.path}/remuxed.mkv',
      ).writeAsBytes([1, 2]);
      final second = MovieFiles(temporary);
      await second.reclaim();
      await second.release(active);
      expect(await copy.readAsBytes(), [1, 2]);
      await store.release(active);
      expect(await active.exists(), isFalse);
      await store.release(active);
    },
  );

  test(
    'a new process reclaims complete and interrupted outputs only',
    () async {
      await store.reclaim();
      final complete = await abandoned();
      final partial = await abandoned();
      final empty = await abandoned();
      await File('${complete.path}/remuxed.mp4').writeAsBytes([42]);
      await File('${partial.path}/playable.mkv').create();
      final original = await File(
        '${temporary.path}/source.mkv',
      ).writeAsBytes([10]);
      final unmarked = await abandoned(marker: null);
      final wrong = await abandoned(marker: 'another app');
      final mixed = await abandoned();
      final foreign = await store.root.createTemp('unrelated-');
      await File('${foreign.path}/.owner').writeAsString('feed_video_compat/1');
      await File('${mixed.path}/user.mov').writeAsBytes([1]);
      final preserved = [unmarked, wrong, mixed, foreign];
      for (final folder in preserved) {
        await File('${folder.path}/playable.mp4').writeAsBytes([7]);
      }
      await store.reclaim();
      await store.reclaim();
      for (final folder in [complete, partial, empty]) {
        expect(await folder.exists(), isFalse);
      }
      for (final folder in preserved) {
        expect(await File('${folder.path}/playable.mp4').readAsBytes(), [7]);
      }
      expect(await File('${mixed.path}/user.mov').readAsBytes(), [1]);
      expect(await original.readAsBytes(), [10]);
    },
  );

  test(
    'cleanup never follows a link in the cache or its root',
    () async {
      final original = await File(
        '${temporary.path}/film.mkv',
      ).writeAsBytes([5]);
      final linked = await abandoned();
      final reference = await Link(
        '${linked.path}/remuxed.mkv',
      ).create(original.path);
      final ownerLink = await abandoned(marker: null);
      await Link('${ownerLink.path}/.owner').create('${linked.path}/.owner');
      final parentLink = Link(
        '${store.root.path}/feed-movie-${pid + 1}-abc123',
      );
      await parentLink.create(temporary.path);
      await store.reclaim();
      expect(await reference.exists(), isTrue);
      expect(await parentLink.exists(), isTrue);
      expect(await ownerLink.exists(), isTrue);
      final old = await abandoned();
      final prior = await store.root.rename('${temporary.path}/saved');
      await Link(store.root.path).create(prior.path);
      await store.reclaim();
      await expectLater(store.create(), throwsA(isA<FileSystemException>()));
      expect(await old.exists(), isTrue);
      expect(await original.readAsBytes(), [5]);
    },
    skip: Platform.isWindows,
  );
}
