import 'dart:io';

/// The last thing the server was told that needs telling once only, in a
/// file: that a release runs a patch. Every launch with the patch finds the
/// same, and a phone that says so each time says nothing new.
class Told {
  Told(this.file);

  final File file;

  bool has(String what) {
    try {
      return file.readAsStringSync() == what;
    } on FileSystemException {
      return false;
    }
  }

  /// Best effort: at worst the server is told again.
  void keep(String what) {
    try {
      File('${file.path}.tmp')
        ..writeAsStringSync(what)
        ..renameSync(file.path);
    } on FileSystemException {
      // Told again by the next launch.
    }
  }

  void forget() {
    try {
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // The next keep() replaces it.
    }
  }
}
