import 'dart:io';

/// Runs the tasks it is given one at a time, in the order they were submitted.
class SerialQueue {
  Future<void> _tail = Future.value();

  Future<T> run<T>(Future<T> Function() task) {
    final result = _tail.then((_) => task());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }
}

/// Replaces [file] in one step, so a crash leaves the old or the new content
/// but never half of either.
Future<void> writeAtomically(File file, String content) async {
  final tmp = File('${file.path}.tmp');
  await tmp.writeAsString(content, flush: true);
  await tmp.rename(file.path);
}

Future<void> deleteIfExists(File file) async {
  try {
    await file.delete();
  } on PathNotFoundException {
    // Already gone, which is all that was asked.
  }
}

/// The names of the finished .json files in [dir], without the extension and
/// sorted. Names start with a counter or a timestamp, so that is oldest first.
Future<List<String>> jsonNames(Directory dir) async {
  final names = <String>[];
  await for (final f in dir.list()) {
    final name = f.uri.pathSegments.last;
    if (f is File && name.endsWith('.json')) {
      names.add(name.substring(0, name.length - 5));
    }
  }
  return names..sort();
}
