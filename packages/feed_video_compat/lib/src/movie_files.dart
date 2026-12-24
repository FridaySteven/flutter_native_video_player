import 'dart:io';

/// Private scratch space. A live playback or replay handoff holds one lock
/// per movie. The OS releases that lock even if the app is killed mid-write.
final class MovieFiles {
  MovieFiles(Directory temporary)
    : root = Directory('${temporary.path}/feed-video-movies-v1');

  static final shared = MovieFiles(Directory.systemTemp);
  static final _name = RegExp(r'^feed-movie-([1-9][0-9]*)-[A-Za-z0-9]{6}$');
  static const _lease = '.owner';
  static const _marker = 'feed_video_compat/1';
  static const _outputs = {
    'remuxed.mkv',
    'remuxed.mp4',
    'playable.mkv',
    'playable.mp4',
  };
  final Directory root;
  final _active = <String, RandomAccessFile>{};

  Future<FileSystemEntityType> _type(FileSystemEntity file) =>
      FileSystemEntity.type(file.path, followLinks: false);

  Future<Directory> create() async {
    await root.create();
    if (await _type(root) != FileSystemEntityType.directory) {
      throw FileSystemException('Invalid movie cache directory', root.path);
    }
    final folder = await root.createTemp('feed-movie-$pid-');
    final owner = File('${folder.path}/$_lease');
    RandomAccessFile? handle;
    try {
      handle = await owner.open(mode: FileMode.append);
      await handle.lock(FileLock.exclusive);
      await handle.writeString(_marker);
      _active[folder.path] = handle;
      return folder;
    } catch (_) {
      await handle?.close();
      if (await owner.exists()) await owner.delete();
      await folder.delete();
      rethrow;
    }
  }

  Future<void> release(Directory folder) async {
    final handle = _active.remove(folder.path);
    if (handle != null) await _discard(folder, handle);
  }

  Future<void> reclaim() async {
    try {
      if (await _type(root) != FileSystemEntityType.directory) return;
      await for (final entry in root.list(followLinks: false)) {
        if (entry is! Directory) continue;
        final match = _name.firstMatch(entry.path.split('/').last);
        // POSIX locks are process-wide. Never open another isolate's lease.
        if (match == null || match[1] == '$pid') continue;
        final owner = File('${entry.path}/$_lease');
        RandomAccessFile? handle;
        try {
          if (await _type(owner) != FileSystemEntityType.file) continue;
          handle = await owner.open(mode: FileMode.append);
          // Nonblocking. A different process may own the movie.
          await handle.lock(FileLock.exclusive);
        } on FileSystemException {
          await handle?.close();
          continue;
        }
        await _discard(entry, handle);
      }
    } on FileSystemException {
      // Temporary storage can disappear while the OS or another engine trims it.
    }
  }

  Future<void> _discard(Directory folder, RandomAccessFile handle) async {
    try {
      if (await _type(root) != FileSystemEntityType.directory ||
          await _type(folder) != FileSystemEntityType.directory) {
        return;
      }
      if (await handle.length() != _marker.length) return;
      await handle.setPosition(0);
      if (String.fromCharCodes(await handle.read(_marker.length)) != _marker) {
        return;
      }
      File? owner;
      final outputs = <File>[];
      await for (final file in folder.list(followLinks: false)) {
        if (file is! File) return;
        final name = file.path.split('/').last;
        if (name == _lease) {
          owner = file;
          continue;
        }
        if (!_outputs.contains(name)) return;
        outputs.add(file);
      }
      if (owner == null) return;
      for (final file in outputs) {
        await file.delete();
      }
      await owner.delete();
      await folder.delete();
    } on FileSystemException {
      // Never recursively remove a directory we could not verify.
    } finally {
      await handle.close();
    }
  }
}
