/// Loads signed code push patches, guards against patches that crash the app
/// at startup, and rolls patches back.
///
/// ```dart
/// final codepush = CodepushClient(server: Uri.parse('https://...'), app: 'id');
/// final result = await codepush.start(); // before runApp
/// runApp(...);
/// // once the app has shown it works (first frame, a few seconds):
/// await codepush.markHealthy();
/// ```
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:patchlane_diff/patchlane_diff.dart' as diff;
import 'package:dynamic_modules/dynamic_modules.dart' as dm;

import 'src/container.dart';
import 'src/crash_record.dart';
import 'src/install_challenge.dart';
import 'src/release_library.dart';
import 'src/told.dart';

export 'src/container.dart' show PatchContainer;

/// One key: a container is accepted only when both signatures are valid.
class CodepushKeys {
  const CodepushKeys({required this.ed25519, required this.mldsa65});

  /// Decodes keys given as base64 of the raw key bytes (32 and 1952 bytes).
  CodepushKeys.fromBase64({required String ed25519, required String mldsa65})
      : ed25519 = base64Decode(ed25519),
        mldsa65 = base64Decode(mldsa65);

  final Uint8List ed25519;
  final Uint8List mldsa65;
}

/// The public keys an app trusts, by key id.
///
/// [signing] keys sign patches. Ship two: the active one and a standby whose
/// private half stays offline. [root] keys sign nothing but revocations: when
/// a signing key leaks, a revocation signed with a root key withdraws it, and
/// patches move to the standby key without a store release. A leaked signing
/// key cannot revoke anything.
class CodepushKeyring {
  const CodepushKeyring({required this.signing, required this.root});

  /// The keys the engine read from the app's own signed package
  /// (`AndroidManifest.xml` meta-data `dev.patchlane.keys`, or
  /// `PatchlaneKeys` in `Info.plist`): the ones it checks the stored patch
  /// against before main(). Null when the app has none.
  static CodepushKeyring? fromEngine() {
    final keys = dm.codepushEngineKeys();
    if (keys == null) return null;
    CodepushKeys pair((Uint8List, Uint8List) k) =>
        CodepushKeys(ed25519: k.$1, mldsa65: k.$2);
    return CodepushKeyring(
      signing: keys.signing.map((id, k) => MapEntry(id, pair(k))),
      root: keys.root.map((id, k) => MapEntry(id, pair(k))),
    );
  }

  final Map<String, CodepushKeys> signing;
  final Map<String, CodepushKeys> root;
}

enum CodepushOutcome {
  /// No patch is installed.
  none,

  /// The patch was verified and its functions replaced.
  applied,

  /// The patch was refused (signature, key, build, known bad, does not fit
  /// the release): see the message.
  rejected,

  /// The previous launch applied this patch and never became healthy, so the
  /// patch was dropped and the release runs unpatched.
  rolledBack,

  /// Stored; runs from the next launch on (a native patch always does).
  pendingRestart,

  /// A revocation withdrew signing keys. A patch signed with one of them was
  /// dropped too, and the release runs unpatched.
  keysRevoked,
}

/// How a launch of the app ended, as far as the platform knows.
class CodepushExit {
  const CodepushExit(this.reason, {this.trace = '', this.crashed = false});

  /// One line: "native crash: signal 11 (SIGSEGV), code 1 (SEGV_MAPERR)".
  final String reason;

  /// The backtrace of the thread that crashed, in the lines the platform
  /// prints one ("#00 pc 0000000000123456  libapp.so (BuildId: ...)"), or
  /// empty. `patchlane symbolize` reads them.
  final String trace;

  /// Whether the app broke: it crashed, or stopped answering. Not when the
  /// user or the system closed it. Such an end is reported whenever it
  /// came, also after the app was healthy.
  final bool crashed;
}

class CodepushResult {
  const CodepushResult(this.outcome, {this.patchNumber, this.message = ''});

  final CodepushOutcome outcome;
  final int? patchNumber;
  final String message;

  @override
  String toString() => [
        outcome.name,
        if (patchNumber != null) 'patch $patchNumber',
        if (message.isNotEmpty) message,
      ].join(': ');
}

class CodepushClient {
  /// Set by `patchlane release`: tells apart builds whose Dart code is the same,
  /// such as two flavors.
  static const _releaseTag = String.fromEnvironment('PATCHLANE_RELEASE_TAG');

  /// [keys] defaults to [CodepushKeyring.fromEngine], the keys in the app's
  /// manifest or Info.plist.
  CodepushClient({
    Directory? directory,
    CodepushKeyring? keys,
    this.nativePatches = true,
    this.server,
    this.app,
    this.channel,
    this.crashLimit = 1,
    String? buildId,
  })  : keys = keys ??
            CodepushKeyring.fromEngine() ??
            (supported
                ? throw ArgumentError(
                    'no code push keys: pass keys, or put them in the app '
                    '(dev.patchlane.keys / PatchlaneKeys)',
                  )
                : const CodepushKeyring(signing: {}, root: {})),
        directory = directory ??
            (supported ? engineDirectory() : Directory.systemTemp),
        buildId = buildId ?? dm.codepushBuildId();

  /// Whether `patchlane release` built this app. Under flutter run, flutter
  /// test and a plain flutter build it did not: there is no engine that takes
  /// patches, and every method of a client answers without doing anything, so
  /// an app needs no check of its own.
  static bool get supported => dm.codepushCompiled;

  static const _unsupported = CodepushResult(CodepushOutcome.none,
      message: 'this app was not built by patchlane');

  /// The directory the engine applies patches from: `codepush` in the app
  /// support directory, which the engine publishes as `PATCHLANE_DIR`
  /// before any Dart code runs. An app needs no plugin (path_provider) to
  /// find it.
  static Directory engineDirectory() {
    final path = Platform.environment['PATCHLANE_DIR'];
    if (path == null || path.isEmpty) {
      throw StateError(
        'PATCHLANE_DIR is not set: this engine has no code push '
        '(engine patch 0005), pass directory',
      );
    }
    return Directory(path);
  }

  /// Whether the engine brings the assets a patch changed: it says so in
  /// `PATCHLANE_ENGINE`. Where it does not, the server is not asked for
  /// patches that changed assets: their code was built with them.
  static bool engineTakesAssets() =>
      (Platform.environment['PATCHLANE_ENGINE'] ?? '')
          .split(',')
          .contains('assets');

  /// Whether the engine records a signal that ends the process, for the next
  /// launch to report (iOS): it says so in `PATCHLANE_ENGINE`.
  static bool engineRecordsCrashes() =>
      (Platform.environment['PATCHLANE_ENGINE'] ?? '')
          .split(',')
          .contains('crash');

  /// Where the patch and the boot state are kept. Defaults to
  /// [engineDirectory]; another directory is only for tests, since the
  /// engine applies the stored patch from its own before main() runs.
  final Directory directory;

  final CodepushKeyring keys;

  /// Whether native patches (the app's Dart code recompiled AOT, Android
  /// only) are accepted. On by default. The engine loads them with the Dart
  /// VM's own ELF loader from a `.snapshot` file, not as a shared library,
  /// and checks the signed patch again before every launch with it.
  ///
  /// Google Play does not allow downloading executable code such as .so
  /// files, except code that runs in a virtual machine or an interpreter
  /// with only indirect access to Android APIs. A native patch is a Dart
  /// snapshot run by the Dart VM, the same kind of code other code push
  /// products for Flutter deliver to apps on Play. Whether that falls under
  /// the exception is Google's call, not ours; bytecode patches clearly do.
  /// Pass false to receive bytecode patches only.
  final bool nativePatches;

  /// The patch server [checkForUpdate] asks, e.g. `https://patch.example.com`,
  /// and the app's id there.
  final Uri? server;
  final String? app;

  /// The channel [checkForUpdate] asks for, such as `beta`: the newest patch
  /// published to it or to `stable`. Null is `stable`.
  final String? channel;

  /// How many launches in a row may end in a crash with the same patch
  /// before the patch is dropped, as [rollback] does, and the server told.
  /// This is for a patch that crashes after the app was healthy: one whose
  /// launch never reaches [markHealthy] is dropped by the next launch
  /// whatever this says. A launch that ends another way starts the count
  /// again. 1, the default, drops a patch at its first crash, also when the
  /// crash was not the patch's; 0 never drops one.
  ///
  /// The patch is dropped before its code runs again where the crash is
  /// known that early: on iOS in [start], from the engine's record of a
  /// signal, and on Android 11 and later by the guard of
  /// package:patchlane_flutter, which holds the patch back before the engine
  /// starts. Elsewhere [checkForUpdate] drops it, from what [exitInfo] says,
  /// in a process that runs it once more.
  ///
  /// The patch server can name another limit for the app (set in its
  /// console): see [crashLimitInForce].
  final int crashLimit;

  /// The crash limit that decides: the one the patch server named for the
  /// app at the last check that reached it, [crashLimit] when it named
  /// none. The server's is kept on the device, so it holds for the launches
  /// after that check, also without a network.
  ///
  /// It comes with the answer to the update check, which is not signed, as
  /// a rollback on the server is not: it changes when a device drops a
  /// patch, never what code runs.
  int get crashLimitInForce => _serverCrashLimit ?? crashLimit;

  // The largest limit taken from a server.
  static const _maxServerCrashLimit = 10;

  late int? _serverCrashLimit = _storedServerCrashLimit();

  int? _storedServerCrashLimit() {
    try {
      if (!_serverCrashLimitFile.existsSync()) return null;
      return _validServerCrashLimit(
          int.tryParse(_serverCrashLimitFile.readAsStringSync().trim()));
    } on FileSystemException {
      return null;
    }
  }

  static int? _validServerCrashLimit(Object? value) =>
      value is int && value >= 0 && value <= _maxServerCrashLimit
          ? value
          : null;

  /// Keeps the crash limit the server's answer names, or forgets the one
  /// kept when it names none, and leaves it for a guard of the next launch.
  void _takeServerCrashLimit(Object? value) {
    final limit = _validServerCrashLimit(value);
    if (limit == _serverCrashLimit) return;
    try {
      if (limit != null) {
        _writeState(_serverCrashLimitFile, '$limit');
      } else if (_serverCrashLimitFile.existsSync()) {
        _serverCrashLimitFile.deleteSync();
      }
      _serverCrashLimit = limit;
      _noteLaunch();
    } on FileSystemException {
      // Then the next check takes it.
    }
  }

  // The result of start(), reported by the next checkForUpdate().
  CodepushResult? _unreported;

  // The patch start() dropped because its previous launch never reached
  // markHealthy(), until checkForUpdate() reported it.
  int? _endedEarly;

  /// What the platform knows of how the previous launch of the app ended,
  /// asked for by [checkForUpdate]: an end that was a crash is reported as
  /// an error of the patch that launch ran, and any end goes with the report
  /// of a patch dropped because that launch never reached [markHealthy].
  /// [pid] is that launch's process, null when this is the first launch
  /// that kept one. package:patchlane_flutter sets this on Android; on iOS
  /// the engine records a crash itself ([engineRecordsCrashes]). Null, or a
  /// null result, when nothing is known.
  Future<CodepushExit?> Function(int? pid)? exitInfo;

  /// Asks the hardware of the phone to vouch for [challenge]: that this is a
  /// real phone, with the real app on it. The result goes with the report of
  /// an installed patch, so that nobody can make installs up that the app's
  /// owner pays for. package:patchlane_flutter sets this on Android and iOS.
  /// Null, or a null result, when the phone cannot: the patch is installed
  /// and reported all the same.
  Future<Map<String, Object?>?> Function(Uint8List challenge)? proof;

  // The process of the launch before this one and the patch it ran, until
  // checkForUpdate() asked how it ended.
  ({int pid, int? patch})? _previousLaunch;

  // The patch this process ran until rollback() took it out. What it made
  // stays in the process (objects of its classes, state it changed), so an
  // error or a crash later in the same process is still reported as that
  // patch's.
  int? _droppedHere;

  /// The running build: the release, or the native patch the engine loaded.
  /// Null outside an AOT build: no patch is accepted.
  final String? buildId;

  final List<int> _replacedIds = [];
  int? _loadedPatch;
  // Whether the loaded patch has classes the release does not.
  bool _loadedAddsClasses = false;
  // Whether [start] is done: from then on the app may have made objects of
  // the patch's classes.
  bool _started = false;
  // Whether [rollback] dropped a patch whose code runs on in this process.
  bool _droppedRunsOn = false;
  String? _loadedKey;
  int? _nativePatch;
  String? _nativeKey;
  String? _releaseId;

  /// Whether this process runs the code of a native patch, not the
  /// release's: also after [rollback] dropped the patch, until the process
  /// ends. Bytecode is made for the release, so a patch that comes now is
  /// stored for the next launch.
  bool get _runsNativeCopy {
    final running = buildId, release = _releaseId;
    return running != null && release != null && !_same(running, release);
  }

  File get _patchFile => File('${directory.path}/patch.cpatch');
  // The start of a patch the server knows of.
  Told get _told => Told(File('${directory.path}/told'));
  File get _deviceFile => File('${directory.path}/device_id');
  File get _bootingFile => File('${directory.path}/booting');
  File get _badFile => File('${directory.path}/bad.json');
  File get _revokedFile => File('${directory.path}/revoked.json');
  File get _releaseFile => File('${directory.path}/release.json');
  // "<pid> <patch> <crash limit>" of the launch that runs, 0 for no patch:
  // the next launch asks the platform how that process ended.
  File get _launchFile => File('${directory.path}/launch');
  // The engine's record of a signal: of this process, and of the last one a
  // signal ended (runtime/codepush_crash.h).
  File get _crashFile => File('${directory.path}/crash');
  File get _lastCrashFile => File('${directory.path}/crash.last');

  /// "<patch> <count>": the launches in a row that ended in a crash with
  /// that patch (see [crashLimit]).
  File get _crashesFile => File('${directory.path}/crashes');
  // The crash limit the server named for the app (see [crashLimitInForce]).
  File get _serverCrashLimitFile => File('${directory.path}/crash_limit');
  Directory get _snapshotDir => Directory('${directory.path}/snapshot');
  File get _snapshotInfoFile => File('${_snapshotDir.path}/info.json');
  // Written by the Android embedding before a launch with a native patch.
  File get _bootingSnapshotFile => File('${directory.path}/booting_snapshot');
  // Written by the engine when it refused the native patch at launch.
  File get _snapshotRejectedFile =>
      File('${directory.path}/snapshot_rejected');
  // Native patches the engine refused: their bytecode still runs, but they
  // are not downloaded again.
  File get _nativeRefusedFile => File('${directory.path}/native_refused.json');
  // The assets a patch changed, as the engine reads them
  // (codepush_assets.h): patch_<number>.assets.
  Directory get _assetsDir => Directory('${directory.path}/assets');
  File _assetsFile(int patch) => File('${_assetsDir.path}/patch_$patch.assets');
  // Written by the engine when it refused the assets of the stored patch,
  // or one of them when the app read it.
  File get _assetsRejectedFile => File('${directory.path}/assets_rejected');

  // The header of a patch snapshot, as the engine reads it (dart_snapshot.cc):
  // "PTLSNP2\0", the header size and the container size as little-endian
  // uint32s, the signed container, zeros up to a multiple of 16 KiB (the
  // largest page size on Android), so the snapshot after it is aligned.
  static const int _snapshotPage = 16384;
  static Uint8List _snapshotHeader(Uint8List container) {
    final pages = (16 + container.length + _snapshotPage - 1) ~/ _snapshotPage;
    final size = pages * _snapshotPage;
    final header = Uint8List(size);
    header.setAll(0, 'PTLSNP2'.codeUnits);
    ByteData.sublistView(header)
      ..setUint32(8, size, Endian.little)
      ..setUint32(12, container.length, Endian.little);
    header.setAll(16, container);
    return header;
  }

  /// The bytecode patch running in this process, if any.
  int? get loadedPatch => _loadedPatch;

  /// The native patch this process runs, if any (Android).
  int? get nativePatch => _nativePatch;

  /// The patch this process runs, as bytecode or natively, if any.
  int? get runningPatch => _loadedPatch ?? _nativePatch;

  /// The patch [start] dropped because its previous launch ended before
  /// [markHealthy]: the app crashed, hung until it was killed, or was closed
  /// that early. Null when there was none.
  int? get endedEarlyPatch => _endedEarly;

  /// Call once at startup, before the app runs. Reports what the engine
  /// applied before main() (or applies the stored patch itself where no
  /// engine did), and drops a patch whose previous launch never reached
  /// [markHealthy], remembering it as bad.
  Future<CodepushResult> start() async {
    if (!supported) return _unsupported;
    try {
      final parts = _launchFile.readAsStringSync().trim().split(' ');
      final previous = int.parse(parts[0]), ran = int.parse(parts[1]);
      _previousLaunch = (pid: previous, patch: ran > 0 ? ran : null);
    } on Object {
      // The first launch, or one after a client that kept none.
    }
    var result = await _start();
    final crashing = await _dropForRecordedCrash();
    if (crashing != null) result = crashing;
    _unreported = result;
    // A patch dropped before main() ran none of the app with it.
    _droppedHere = null;
    _noteRunning();
    _started = true;
    if (_assetsDir.existsSync()) {
      // Those of patches that are gone.
      _deleteAssets(keep: {
        _loadedPatch,
        _nativePatch,
        _installedPatchNumber(),
        _snapshotInfo()?.patch,
      }.whereType<int>().toSet());
    }
    return result;
  }

  Future<CodepushResult> _start() async {
    directory.createSync(recursive: true);
    final running = buildId;
    final info = _snapshotInfo();
    final native =
        info != null && running != null && _same(info.buildId, running);
    if (native) {
      _nativePatch = info.patch;
      _nativeKey = info.key;
    }
    final stored = _storedRelease();
    _releaseId = native ? stored : running;
    var newRelease = false;
    if (!native && running != null && stored != running) {
      // Installed from the store: patches of the previous release are void.
      newRelease = stored != null;
      if (newRelease) _forgetRelease();
      // The tag is there to be in the compiled code: the build ID is a hash of
      // it, and must differ between two apps made of the same Dart code.
      _writeState(
          _releaseFile, jsonEncode({'build_id': running, 'tag': _releaseTag}));
    }

    CodepushResult? dropped;
    if (_assetsRejectedFile.existsSync()) {
      // The engine refused the assets of a patch ("patch <number>: <why>"),
      // and with them its code, which was built with them: the release
      // runs. A file that is not what was signed says nothing about the real
      // patch: it is not remembered as bad, and the next check downloads it
      // again.
      final said = _assetsRejectedFile.readAsStringSync().trim();
      _assetsRejectedFile.deleteSync();
      final named = RegExp(r'^patch (\d+): ').firstMatch(said);
      final number = named == null ? null : int.parse(named.group(1)!);
      final reason = named == null ? said : said.substring(named.end);
      final installed = _installedPatchNumber();
      // A patch stored since then is not the one that was refused.
      final bytecode = installed != null && (number ?? installed) == installed;
      final snapshot =
          !native && info != null && (number ?? info.patch) == info.patch;
      if (snapshot) {
        if (_snapshotRejectedFile.existsSync()) {
          _snapshotRejectedFile.deleteSync();
        }
        if (_bootingSnapshotFile.existsSync()) {
          _bootingSnapshotFile.deleteSync();
        }
        _deleteSnapshot();
      }
      if (bytecode) _patchFile.deleteSync();
      if (number != null) {
        final file = _assetsFile(number);
        if (file.existsSync()) file.deleteSync();
      } else {
        _deleteAssets();
      }
      if (bytecode || snapshot) {
        dropped = CodepushResult(
          CodepushOutcome.rejected,
          patchNumber: number ?? installed ?? info!.patch,
          message: 'assets refused at launch: $reason',
        );
      }
    }
    if (!native && _snapshotRejectedFile.existsSync()) {
      // The engine refused the stored native patch and ran the release. A
      // file that is not what was signed says nothing about the real patch:
      // it is not remembered as bad, and its bytecode still runs.
      final reason = _snapshotRejectedFile.readAsStringSync().trim();
      _snapshotRejectedFile.deleteSync();
      if (_bootingSnapshotFile.existsSync()) _bootingSnapshotFile.deleteSync();
      if (info != null) {
        _deleteSnapshot();
        _nativeRefused(info.patch);
        dropped = CodepushResult(
          CodepushOutcome.rejected,
          patchNumber: info.patch,
          message: 'native patch refused at launch: $reason',
        );
      }
    }
    if (!native && _bootingSnapshotFile.existsSync()) {
      // The embedding found the last launch with the native patch unhealthy
      // (or could not load it) and ran the release. Or the app's guard held
      // the native patch back before the embedding looked
      // (package:patchlane_flutter on Android): the launch before this one
      // was the last of [crashLimit] in a row to crash with it.
      final held = _heldForCrashes(_bootingSnapshotFile, info?.patch);
      _bootingSnapshotFile.deleteSync();
      if (info != null) {
        _markBad(info.patch);
        _deleteSnapshot();
        if (held == null) {
          _endedEarly = info.patch;
        } else if (_crashesFile.existsSync()) {
          _crashesFile.deleteSync();
        }
        dropped = CodepushResult(
          CodepushOutcome.rolledBack,
          patchNumber: info.patch,
          message: held == null
              ? 'the previous launch did not become healthy'
              : _crashedMessage(held),
        );
      }
    }

    final boot = dm.codepushBootResult();
    final CodepushResult bytecode;
    if (boot != null && !newRelease) {
      bytecode = await _fromBoot(boot);
    } else if (boot == null) {
      bytecode = await _startHere();
    } else {
      bytecode = const CodepushResult(CodepushOutcome.none);
    }
    if (dropped != null && dropped.outcome == CodepushOutcome.rejected) {
      if (bytecode.outcome != CodepushOutcome.none) return bytecode;
      return dropped;
    }
    if (dropped != null) {
      // The bytecode of the same patch must not run either.
      if (_loadedPatch == dropped.patchNumber) {
        await rollback(reason: 'native copy did not become healthy');
      } else if (_installedPatchNumber() == dropped.patchNumber) {
        _patchFile.deleteSync();
      }
      return dropped;
    }
    if (bytecode.outcome != CodepushOutcome.none || !native) return bytecode;
    return CodepushResult(
      CodepushOutcome.applied,
      patchNumber: _nativePatch,
      message: 'runs natively',
    );
  }

  /// What the engine did before main().
  Future<CodepushResult> _fromBoot(
    ({int patch, List<int> ids, String? error}) boot,
  ) async {
    final installed = _installedPatch();
    // The engine checks the signature but knows nothing of revocations or of
    // patches rolled back before: such a patch goes back to the release
    // right away.
    final String? refused = boot.error != null
        ? null
        : installed != null && _revokedKeys().contains(installed.keyId)
            ? 'key ${installed.keyId} was revoked'
            : _badPatches().contains(boot.patch)
                ? 'patch ${boot.patch} was rolled back before'
                : null;
    if (refused != null) {
      _loadedPatch = boot.patch;
      _loadedKey = installed?.keyId;
      _replacedIds.addAll(boot.ids);
      // The functions go back first; rollback() would mark the patch bad.
      for (final id in _replacedIds) {
        dm.restoreFunctionById(id);
      }
      _replacedIds.clear();
      _loadedPatch = null;
      _loadedKey = null;
      if (_patchFile.existsSync()) _patchFile.deleteSync();
      if (_snapshotInfo()?.patch != boot.patch) {
        final kept = _snapshotInfo()?.patch;
        _deleteAssets(keep: {if (kept != null) kept});
      }
      return CodepushResult(
        CodepushOutcome.rejected,
        patchNumber: boot.patch,
        message: refused,
      );
    }
    if (boot.error == null) {
      _loadedPatch = boot.patch;
      _loadedKey = installed?.keyId;
      _loadedAddsClasses = installed?.addsClasses ?? true;
      _replacedIds.addAll(boot.ids);
      return CodepushResult(
        CodepushOutcome.applied,
        patchNumber: boot.patch,
        message: '${boot.ids.length} functions replaced before main',
      );
    }
    // The engine removed `booting`: nothing of the patch ran.
    if (_patchFile.existsSync()) _patchFile.deleteSync();
    final number = installed?.patchNumber ?? boot.patch;
    // Made for the release, superseded by the native patch now running.
    if (_nativePatch != null && number <= _nativePatch!) {
      return const CodepushResult(CodepushOutcome.none);
    }
    // A file that is not what was signed says nothing about the real patch
    // of that number: it is dropped, not remembered as bad.
    final forged = boot.error!.contains('bad signature') ||
        boot.error!.contains('unknown signing key') ||
        boot.error!.contains('not a patch') ||
        boot.error!.contains('not a bytecode patch');
    if (!forged) _markBad(number);
    return CodepushResult(
      CodepushOutcome.rejected,
      patchNumber: number,
      message: 'not applied before main: ${boot.error}',
    );
  }

  /// The count the app's guard left in [mark] ([_bootingFile] or
  /// [_bootingSnapshotFile]) when it held [patch] back for its crashes
  /// ("crashed <patch> <count>"), null when the file is the engine's own
  /// mark of a launch that did not become healthy.
  int? _heldForCrashes(File mark, int? patch) {
    try {
      final parts = mark.readAsStringSync().trim().split(' ');
      if (parts.length != 3 || parts[0] != 'crashed') return null;
      if (int.parse(parts[1]) != patch) return null;
      return int.parse(parts[2]);
    } on Object {
      return null;
    }
  }

  static String _crashedMessage(int streak) => streak == 1
      ? 'the previous launch crashed'
      : 'crashed in $streak launches in a row';

  /// Where the engine records the signal that ends a process (iOS), the
  /// record of the launch before this one is there before main(): it is
  /// counted here, and a patch at its [crashLimit] is dropped before the
  /// app runs with it again. [_reportPreviousLaunch] sends the record.
  Future<CodepushResult?> _dropForRecordedCrash() async {
    if (!engineRecordsCrashes()) return null;
    var crashed = false;
    int? patch;
    try {
      if (_lastCrashFile.existsSync()) {
        final text = _lastCrashFile.readAsStringSync();
        final record = readCrashRecord(text);
        if (record != null &&
            !const LineSplitter().convert(text).contains(_countedLine)) {
          crashed = true;
          patch = record.patch;
          _lastCrashFile.writeAsStringSync('$_countedLine\n',
              mode: FileMode.append);
        }
      }
    } on FileSystemException {
      // Unreadable: [checkForUpdate] decides.
      return null;
    }
    _countedAtStart = true;
    final streak = _countCrash(crashed, patch);
    final limit = crashLimitInForce;
    if (streak < limit || limit <= 0 || runningPatch != patch) {
      return null;
    }
    return rollback(reason: _crashedMessage(streak));
  }

  // Whether [_dropForRecordedCrash] counted how the previous launch ended.
  bool _countedAtStart = false;

  /// Leaves which patch this process runs for the launch after it, should
  /// this one crash: in [_launchFile], and in the engine's record of a
  /// signal where it keeps one. [crashLimitInForce] goes with it, for a
  /// guard that decides before any Dart code runs.
  void _noteRunning() {
    final patch = runningPatch ?? _droppedHere ?? 0;
    try {
      _noteLaunch();
      if (engineRecordsCrashes() && _crashFile.existsSync()) {
        _crashFile.writeAsStringSync('patch $patch\n', mode: FileMode.append);
      }
    } on FileSystemException {
      // Then a crash of this launch is reported without its patch.
    }
  }

  void _noteLaunch() {
    final patch = runningPatch ?? _droppedHere ?? 0;
    _writeState(_launchFile, '$pid $patch $crashLimitInForce');
  }

  /// No engine applied anything: the loader applies the stored patch.
  Future<CodepushResult> _startHere() async {
    if (_bootingFile.existsSync()) {
      // The engine's mark of a launch with the patch that did not become
      // healthy, or the app's guard held the patch back for its crashes
      // (see [crashLimit]): the engine applied nothing either way.
      final content = _bootingFile.readAsStringSync().trim();
      final held = _heldForCrashes(_bootingFile, _installedPatchNumber());
      _bootingFile.deleteSync();
      final number = int.tryParse(content) ?? _installedPatchNumber();
      if (number != null) {
        _markBad(number);
        if (_patchFile.existsSync()) _patchFile.deleteSync();
        if (held == null) {
          _endedEarly = number;
        } else if (_crashesFile.existsSync()) {
          _crashesFile.deleteSync();
        }
        return CodepushResult(
          CodepushOutcome.rolledBack,
          patchNumber: number,
          message: held == null
              ? 'the previous launch did not become healthy'
              : _crashedMessage(held),
        );
      }
    }
    if (!_patchFile.existsSync()) {
      return const CodepushResult(CodepushOutcome.none);
    }
    final result = await _apply(_patchFile.readAsBytesSync(), guard: true);
    if (result.outcome == CodepushOutcome.rejected &&
        _patchFile.existsSync()) {
      _patchFile.deleteSync();
    }
    return result;
  }

  /// The app works with the loaded patch: it stays installed across crashes
  /// from now on.
  Future<void> markHealthy() async {
    if (!supported) return;
    if (_bootingFile.existsSync()) _bootingFile.deleteSync();
    if (_bootingSnapshotFile.existsSync()) _bootingSnapshotFile.deleteSync();
  }

  /// Asks [server] for the newest patch of this release and installs it: the
  /// bytecode right away, and on Android with [nativePatches] the native
  /// patch for the next launch. Rolls back the running patch when the server
  /// rolled it back. Reports the result (and that of [start]) to the server.
  /// Never throws for network errors: the result is [CodepushOutcome.none]
  /// with the reason as its message.
  ///
  /// A call made while a check is under way gets that check's result: a
  /// patch is downloaded and installed once.
  Future<CodepushResult> checkForUpdate() async {
    if (!supported) return _unsupported;
    if (server == null || app == null) {
      throw StateError('checkForUpdate needs server and app');
    }
    return await (_checking ??=
        _checkForUpdate().whenComplete(() => _checking = null));
  }

  Future<CodepushResult>? _checking;

  Future<CodepushResult> _checkForUpdate() async {
    final server = this.server!, app = this.app!;
    final release = _releaseId ?? buildId;
    if (release == null) return const CodepushResult(CodepushOutcome.none);
    final releaseId = _normalize(release);
    final started = _unreported;
    if (started != null) {
      _unreported = null;
      await _reportStart(server, app, releaseId, started);
    }
    final ended = _endedEarly;
    _endedEarly = null;
    final crashing = await _reportPreviousLaunch(server, app, releaseId, ended);
    if (crashing != null) {
      await _report(server, app, releaseId, crashing);
      return crashing;
    }
    final Map<String, Object?> updates;
    try {
      updates = (jsonDecode(utf8.decode(await _fetch(server
              .resolve('/v1/apps/$app/updates')
              .replace(queryParameters: {
        'build_id': releaseId,
        'native': nativePatches && Platform.isAndroid ? '1' : '0',
        if (engineTakesAssets()) 'assets': '1',
        if (channel != null) 'channel': channel!,
        'device': deviceId,
      })))) as Map).cast<String, Object?>();
    } catch (e) {
      return CodepushResult(CodepushOutcome.none, message: 'no update: $e');
    }
    _takeServerCrashLimit(updates['crash_limit']);
    final rolledBack = ((updates['rolled_back'] as List?) ?? const [])
        .whereType<int>()
        .toSet();
    final running = {_loadedPatch, _nativePatch, _installedPatchNumber()}
        .whereType<int>();
    if (running.any(rolledBack.contains)) {
      final result = await rollback(reason: 'rolled back on the server');
      await _report(server, app, releaseId, result);
      return result;
    }
    final patch = updates['patch'];
    if (patch is! int || _badPatches().contains(patch)) {
      return const CodepushResult(CodepushOutcome.none);
    }
    CodepushResult? result;
    final newest = [_loadedPatch, _nativePatch, _installedPatchNumber()]
        .whereType<int>()
        .fold<int>(0, (a, b) => a > b ? a : b);
    final bytecodeUrl = updates['bytecode'];
    final wantsBytecode = patch > newest && bytecodeUrl is String;
    final nativeUrl = updates['native'];
    final wantsNative = nativeUrl is String &&
        patch != _nativePatch &&
        patch > (_snapshotInfo()?.patch ?? 0) &&
        !_nativeRefusedPatches().contains(patch);
    if (wantsBytecode || wantsNative) {
      // First the assets the patch changed: its code is not installed
      // without them.
      final missing = await _downloadAssets(server, updates, patch);
      if (missing != null) {
        await _report(server, app, releaseId, missing);
        return missing;
      }
    }
    if (wantsBytecode) {
      result = await _download(
          server, bytecodeUrl, updates['bytecode_packed'], patch);
      await _report(server, app, releaseId, result);
    }
    if (wantsNative && !_badPatches().contains(patch)) {
      final native =
          await _download(server, nativeUrl, updates['native_packed'], patch);
      await _report(server, app, releaseId, native);
      result ??= native;
    }
    return result ?? const CodepushResult(CodepushOutcome.none);
  }

  /// Drops the running patch because the app does not work with it
  /// ([reason]), and tells [server]: [rollback], and its report. The
  /// release's code is back at once where the patch ran as bytecode and
  /// adds no classes, and from the next launch otherwise.
  Future<CodepushResult> fail(String reason) async {
    if (!supported) return _unsupported;
    final result = await rollback(reason: _cut(reason, _maxMessage));
    final server = this.server, app = this.app;
    final release = _releaseId ?? buildId;
    if (server != null && app != null && release != null) {
      await _report(server, app, _normalize(release), result);
    }
    return result;
  }

  /// How many errors one launch reports, and how much of each: the server
  /// keeps this much of a message and of a stack trace.
  static const _maxErrors = 5;
  static const _maxMessage = 500;
  static const _maxStack = 8000;

  int _errorsReported = 0;
  final Set<String> _errorsSeen = {};

  /// Tells [server] of an error in the running app, with the patch it ran
  /// and its stack trace: `patchlane errors` shows them in the names of the
  /// source. [where] says what the app was doing ("widgets library").
  ///
  /// A launch reports its first few errors, each once: an error in a build
  /// method comes back with every frame. An error after [rollback] took a
  /// patch out of this process is still that patch's: what it made stays. The names in the report are the
  /// release's (obfuscated when it is); no device id goes with it. Never
  /// throws.
  Future<void> reportError(Object error, StackTrace? stack,
      {String? where}) async {
    if (!supported) return;
    try {
      final server = this.server, app = this.app;
      final release = _releaseId ?? buildId;
      if (server == null || app == null || release == null) return;
      var message = error.toString();
      if (where != null && where.isNotEmpty) message = '$message ($where)';
      final trace =
          stack == null ? '' : _cutLines(stack.toString(), _maxStack);
      // The same error: the same first line, from the same place.
      final seen = '${message.split('\n').first}\n'
          '${trace.split('\n').where((l) => l.trimLeft().startsWith('#')).take(3).join('\n')}';
      if (_errorsReported >= _maxErrors || !_errorsSeen.add(seen)) return;
      _errorsReported++;
      await _post(server, app, {
        'build_id': _normalize(release),
        'patch': runningPatch ?? _droppedHere,
        'outcome': 'error',
        'message': _cut(message, _maxMessage),
        'stack': trace,
      });
    } catch (_) {
      // Reporting an error must not make another.
    }
  }

  /// Tells [server] how the launch before this one ended, when that is an
  /// error: it ended with patch [endedEarly] before the app was healthy
  /// (which dropped the patch), or it crashed, whenever that was. No Dart
  /// error was caught of either, so the app's own reports have nothing of
  /// it. With the engine's record of the signal (iOS) or what [exitInfo]
  /// knows (Android), `patchlane errors` shows where a native crash happened.
  Future<CodepushResult?> _reportPreviousLaunch(
      Uri server, String app, String releaseId, int? endedEarly) async {
    final previous = _previousLaunch;
    _previousLaunch = null;
    CodepushExit? exit;
    var patch = previous?.patch;
    CrashRecord? record;
    // Whether the record was counted already (see [_countCrash]): it stays
    // until the server has it.
    var counted = false;
    try {
      if (_lastCrashFile.existsSync()) {
        final text = _lastCrashFile.readAsStringSync();
        record = readCrashRecord(text);
        if (record == null) _lastCrashFile.deleteSync();
        counted = const LineSplitter().convert(text).contains(_countedLine);
      }
    } on FileSystemException {
      // Unreadable: as if there were none.
    }
    if (record != null) {
      exit = CodepushExit(record.reason, trace: record.trace, crashed: true);
      // The record may be of an earlier launch than the last, when that one
      // could not report it: it says itself which patch ran.
      patch = record.patch;
    } else if (endedEarly != null || previous != null) {
      try {
        exit = await exitInfo
            ?.call(previous?.pid)
            .timeout(const Duration(seconds: 5));
      } catch (_) {
        // Then the report says no more than that it happened.
      }
    }
    // Whether the launch before this one ended in a crash, where that is
    // known, for the count of crashes in a row.
    bool? crashed;
    if (endedEarly != null) {
      // Its patch is gone already.
      crashed = false;
    } else if (record != null) {
      if (!counted) {
        crashed = true;
        try {
          _lastCrashFile.writeAsStringSync('$_countedLine\n',
              mode: FileMode.append);
        } on FileSystemException {
          // Counted once more, should the report not get out either.
        }
      } else if (previous != null) {
        // The engine put no newer record in its place.
        crashed = false;
      }
    } else if (previous != null) {
      if (engineRecordsCrashes()) {
        crashed = false;
      } else if (exit != null) {
        crashed = exit.crashed;
      }
    }
    // Counted before main() already, or the patch was dropped for it
    // before main(): the count stays as it is.
    if (_countedAtStart || (patch != null && _badPatches().contains(patch))) {
      crashed = null;
    }
    final String message;
    if (endedEarly != null) {
      patch = endedEarly;
      message = exit == null || exit.reason.isEmpty
          ? 'the previous launch ended before the app was healthy'
          : 'the previous launch ended before the app was healthy: '
              '${exit.reason}';
    } else if (exit != null && exit.crashed) {
      message = 'the previous launch crashed: ${exit.reason}';
    } else {
      _countCrash(crashed, null);
      return null;
    }
    // Counted before the report: what the device does about a patch that
    // keeps crashing does not wait for the network.
    final streak = _countCrash(crashed, patch);
    final sent = await _post(server, app, {
      'build_id': releaseId,
      'patch': patch,
      'outcome': 'error',
      'message': _cut(message, _maxMessage),
      'stack': _cutLines(exit?.trace ?? '', _maxStack),
    });
    if (sent && record != null) {
      try {
        _lastCrashFile.deleteSync();
      } on FileSystemException {
        // Reported once more by the next launch.
      }
    }
    final limit = crashLimitInForce;
    if (streak < limit || limit <= 0 || runningPatch != patch) {
      return null;
    }
    // The patch runs again, and its launches keep ending in a crash.
    return rollback(reason: _crashedMessage(streak));
  }

  // A line this client adds to the engine's record of a crash once the
  // crash is counted. A reader of the record skips it.
  static const _countedLine = 'counted';

  /// Keeps the count of launches in a row that ended in a crash with the
  /// same patch, and returns it: [crashed] says how the launch before this
  /// one ended (null: not known, the count stays), [patch] which patch it
  /// ran. 0 when that launch did not crash or ran no patch.
  int _countCrash(bool? crashed, int? patch) {
    if (crashed == null) return 0;
    try {
      if (!crashed || patch == null) {
        if (_crashesFile.existsSync()) _crashesFile.deleteSync();
        return 0;
      }
      var count = 1;
      try {
        final parts = _crashesFile.readAsStringSync().trim().split(' ');
        if (int.parse(parts[0]) == patch) count = int.parse(parts[1]) + 1;
      } on Object {
        // None yet, or of another patch.
      }
      _writeState(_crashesFile, '$patch $count');
      return count;
    } on FileSystemException {
      return 0;
    }
  }

  /// [s] in at most [bytes] bytes of UTF-8, cut between characters.
  static String _cut(String s, int bytes) {
    if (s.length * 3 <= bytes) return s;
    final encoded = utf8.encode(s);
    if (encoded.length <= bytes) return s;
    var end = bytes;
    while (end > 0 && (encoded[end] & 0xc0) == 0x80) {
      end--;
    }
    return utf8.decode(encoded.sublist(0, end), allowMalformed: true);
  }

  /// [s] in at most [bytes] bytes, cut after a whole line when it has more
  /// than one: half a frame of a stack trace reads as another frame.
  static String _cutLines(String s, int bytes) {
    final cut = _cut(s, bytes);
    if (cut.length == s.length) return s;
    final end = cut.lastIndexOf('\n');
    return end <= 0 ? cut : cut.substring(0, end);
  }

  /// A random id this install made for itself, kept in [directory]: the
  /// server uses it to place the device in a patch's rollout and to count
  /// active devices. It is no hardware id, and a reinstall makes a new one.
  String get deviceId {
    try {
      final stored = _deviceFile.readAsStringSync().trim();
      if (RegExp(r'^[0-9a-f]{32}$').hasMatch(stored)) return stored;
    } on FileSystemException {
      // None yet.
    }
    final random = Random.secure();
    final id = [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    try {
      directory.createSync(recursive: true);
      _deviceFile.writeAsStringSync(id, flush: true);
    } on FileSystemException {
      // Still usable for this run.
    }
    return id;
  }

  /// Downloads a container from [url] and installs it. When the server
  /// names a [packed] file of it (the container packed with LZMA, a quarter
  /// smaller than gzip sends it), that is downloaded in its place.
  Future<CodepushResult> _download(
      Uri server, String url, Object? packed, int patch) async {
    try {
      Uint8List? bytes;
      if (packed is String) bytes = await _fetchPacked(server.resolve(packed));
      return await install(bytes ?? await _fetch(server.resolve(url)));
    } catch (e) {
      return CodepushResult(CodepushOutcome.none,
          patchNumber: patch, message: 'download failed: $e');
    }
  }

  /// Downloads the assets the server names for [patch], unless they are
  /// stored already, and stores them for the engine. Null when the patch
  /// has none or they are stored; otherwise why they are not.
  Future<CodepushResult?> _downloadAssets(
      Uri server, Map<String, Object?> updates, int patch) async {
    final url = updates['assets'];
    if (url is! String || _assetsFile(patch).existsSync()) return null;
    try {
      final packed = updates['assets_packed'];
      if (packed is String) {
        try {
          Uint8List? bytes = await _fetch(server.resolve(packed));
          // A server that has no packed file answers with the file itself.
          if (diff.isPackedFile(bytes)) bytes = await _unpackAway(bytes);
          if (bytes != null && await _storeAssets(bytes, patch) == null) {
            return null;
          }
        } catch (_) {
          // Nothing is taken from a packed file on trust: the file itself
          // is downloaded.
        }
      }
      final refused =
          await _storeAssets(await _fetch(server.resolve(url)), patch);
      if (refused == null) return null;
      return CodepushResult(CodepushOutcome.rejected,
          patchNumber: patch, message: 'assets: $refused');
    } catch (e) {
      return CodepushResult(CodepushOutcome.none,
          patchNumber: patch, message: 'download of the assets failed: $e');
    }
  }

  /// Checks the assets file [bytes] of [patch] (a signed container with the
  /// index of the assets, then the assets) and stores it where the engine
  /// reads it. Null when stored, otherwise why not. The engine checks the
  /// container again before every launch with the patch, and each asset
  /// when the app first reads it.
  Future<String?> _storeAssets(Uint8List bytes, int patch) async {
    final PatchContainer container;
    final int length;
    try {
      length = PatchContainer.lengthOf(bytes);
      container = _verify(Uint8List.sublistView(bytes, 0, length));
    } on FormatException catch (e) {
      return 'not the assets of a patch (${e.message})';
    } on _Rejected catch (e) {
      return e.message;
    }
    if (!container.isAssets || container.patchNumber != patch) {
      return 'not the assets of patch $patch';
    }
    if (bytes.length - length != container.dataLength) {
      return 'the assets are not all there';
    }
    _assetsDir.createSync(recursive: true);
    final file = _assetsFile(patch);
    final tmp = File('${file.path}.tmp');
    final refused = await _checkAssetsAway(
        bytes, length, Uint8List.fromList(container.bytecode), tmp.path);
    if (refused != null) {
      if (tmp.existsSync()) tmp.deleteSync();
      return refused;
    }
    tmp.renameSync(file.path);
    return null;
  }

  /// Deletes the stored assets, but those of the patches in [keep].
  void _deleteAssets({Set<int> keep = const {}}) {
    if (!_assetsDir.existsSync()) return;
    if (keep.isEmpty) {
      _assetsDir.deleteSync(recursive: true);
      return;
    }
    final kept = {for (final patch in keep) _assetsFile(patch).path};
    for (final entry in _assetsDir.listSync()) {
      if (!kept.contains(entry.path)) entry.deleteSync(recursive: true);
    }
  }

  /// The container a packed file unpacks to. Null when it is not there,
  /// does not unpack, or unpacks to something that is not what was signed:
  /// nothing is taken from a packed file on trust, and the container itself
  /// is downloaded then.
  Future<Uint8List?> _fetchPacked(Uri url) async {
    try {
      var bytes = await _fetch(url);
      // A server that has no packed file answers with the container.
      if (diff.isPackedFile(bytes)) {
        final unpacked = await _unpackAway(bytes);
        if (unpacked == null) return null;
        bytes = unpacked;
      }
      // As install() will: unpacked for nothing otherwise, and downloaded
      // once more as the container.
      _verify(bytes, forNextLaunch: _runsNativeCopy);
      return bytes;
    } catch (_) {
      return null;
    }
  }

  /// Reports the result of [start]. That the patch runs is told once, when
  /// the server took it; anything else each time it happens.
  Future<void> _reportStart(
      Uri server, String app, String releaseId, CodepushResult started) async {
    if (started.outcome != CodepushOutcome.applied) {
      if (started.outcome != CodepushOutcome.none) _told.forget();
      await _report(server, app, releaseId, started);
      return;
    }
    final what = '$releaseId ${started.patchNumber} ${started.message}';
    if (_told.has(what)) return;
    if (await _report(server, app, releaseId, started)) _told.keep(what);
  }

  /// Whether the server took the report, or there was nothing to report.
  Future<bool> _report(
      Uri server, String app, String releaseId, CodepushResult result) async {
    if (result.outcome == CodepushOutcome.none && result.patchNumber == null) {
      return true;
    }
    final device = deviceId, patch = result.patchNumber;
    final installed = patch != null &&
        (result.outcome == CodepushOutcome.applied ||
            result.outcome == CodepushOutcome.pendingRestart);
    final proved =
        installed ? await _prove(app, device, releaseId, patch) : null;
    return _post(server, app, {
      'build_id': releaseId,
      'patch': patch,
      'outcome': result.outcome.name,
      'message': result.message,
      'device': device,
      if (proved != null) 'proof': proved,
    });
  }

  // The last proof: a patch may be reported twice, installed and applied.
  ({String of, Map<String, Object?> proof})? _proved;

  /// A proof of this one install, or null. A phone that does not answer does
  /// not hold up the report for long.
  Future<Map<String, Object?>?> _prove(
      String app, String device, String releaseId, int patch) async {
    final ask = proof;
    if (ask == null) return null;
    final of = '$app $device $releaseId $patch';
    if (_proved?.of == of) return _proved!.proof;
    try {
      final got = await ask(installChallenge(app, device, releaseId, patch))
          .timeout(const Duration(seconds: 10));
      if (got != null) _proved = (of: of, proof: got);
      return got;
    } catch (_) {
      return null;
    }
  }

  /// Whether the server took the report.
  Future<bool> _post(Uri server, String app, Map<String, Object?> body) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final request =
          await client.postUrl(server.resolve('/v1/apps/$app/events'));
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
      // A server that takes the report and never answers must not hold up
      // the check that sent it.
      final response =
          await request.close().timeout(const Duration(seconds: 10));
      await response.drain<void>().timeout(const Duration(seconds: 10));
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      // Reports are best effort.
      return false;
    } finally {
      client.close(force: true);
    }
  }

  static const _maxDownload = 64 * 1024 * 1024;

  /// Runs [work] on another isolate. Unpacking, rebuilding and hashing a
  /// large patch takes seconds on a phone, and the isolate that checks for
  /// updates is the one that draws the app. Where no isolate can be started
  /// the work is done here.
  ///
  /// Callers are static and hand [work] all it needs as arguments of their
  /// own: a closure made in a method would take the client along, which
  /// another isolate cannot be sent.
  static Future<T> _away<T>(T Function() work) async {
    try {
      return await Isolate.run(work);
    } on IsolateSpawnException {
      return work();
    }
  }

  /// What the [packed] file unpacks to, null when it does not unpack.
  static Future<Uint8List?> _unpackAway(Uint8List packed) => _away(() {
        try {
          return diff.unpackFile(packed, _maxDownload);
        } on Object {
          return null;
        }
      });

  /// Checks every asset of the assets file [bytes], whose signed container
  /// is its first [length] bytes, against the hash the container's [index]
  /// gives, and writes the file to [path]. Null when written, otherwise what
  /// is wrong with it.
  static Future<String?> _checkAssetsAway(
          Uint8List bytes, int length, Uint8List index, String path) =>
      _away(() {
        final data = Uint8List.sublistView(bytes, length);
        try {
          final parsed = jsonDecode(utf8.decode(index)) as Map<String, Object?>;
          for (final asset in parsed['assets'] as List<Object?>) {
            final entry = asset as Map<String, Object?>;
            final name = entry['name'] as String;
            final offset = entry['offset'] as int;
            final size = entry['size'] as int;
            if (offset < 0 || size < 0 || offset + size > data.length) {
              return 'bad asset index';
            }
            final content = Uint8List.sublistView(data, offset, offset + size);
            if (dm.codepushSha256(content) !=
                _normalize(entry['sha256'] as String)) {
              return 'asset $name is not the one the patch signed';
            }
          }
        } on Object {
          return 'bad asset index';
        }
        File(path).writeAsBytesSync(bytes, flush: true);
        return null;
      });

  /// Makes the file the engine loads a native patch from at [path]: the
  /// [header], then the patch's library, which [library] is or, with
  /// [isDiff], is the diff of from the release's library on this device.
  /// Null when written, otherwise why the patch is refused: the library is
  /// written only when its [treeHash] is [tree], the one the patch signed.
  static Future<String?> _buildSnapshotAway(Uint8List library, bool isDiff,
          String tree, Uint8List header, String path) =>
      _away(() {
        var built = library;
        if (isDiff) {
          try {
            final info = diff.readDiffInfo(library);
            final base = findReleaseLibrary(info.oldLength, info.oldCrc);
            if (base == null) {
              return "the release's library is not on this device";
            }
            built = diff.applyDiff(base, library);
          } on FormatException catch (e) {
            return 'bad diff: ${e.message}';
          }
        }
        if (treeHash(built, dm.codepushSha256) != tree) {
          return 'the library is not the one the patch signed';
        }
        final out = File(path).openSync(mode: FileMode.write);
        try {
          out
            ..writeFromSync(header)
            ..writeFromSync(built)
            ..flushSync();
        } finally {
          out.closeSync();
        }
        return null;
      });

  static Future<Uint8List> _fetch(Uri url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final response = await (await client.getUrl(url))
          .close()
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException('HTTP ${response.statusCode}', uri: url);
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(const Duration(seconds: 60))) {
        builder.add(chunk);
        if (builder.length > _maxDownload) {
          throw HttpException('too large', uri: url);
        }
      }
      return builder.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  /// Verifies a downloaded container. A patch is installed: applied right
  /// away when this process runs no patch yet, otherwise from the next
  /// launch. A native patch runs from the next launch. A revocation
  /// withdraws signing keys.
  ///
  /// One container is installed at a time: a second call waits for the
  /// first.
  Future<CodepushResult> install(Uint8List bytes) {
    if (!supported) return Future.value(_unsupported);
    final result = _installing.then((_) => _install(bytes));
    _installing = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<void> _installing = Future<void>.value();

  Future<CodepushResult> _install(Uint8List bytes) async {
    directory.createSync(recursive: true);
    final copy = _runsNativeCopy;
    final PatchContainer container;
    try {
      container = _verify(bytes, forNextLaunch: copy);
    } on _Rejected catch (e) {
      return CodepushResult(CodepushOutcome.rejected, message: e.message);
    }
    if (container.isRevocation) return _revoke(container);
    if (container.isAssets) {
      return CodepushResult(CodepushOutcome.rejected,
          patchNumber: container.patchNumber,
          message: 'the assets of a patch, not its code');
    }
    if (container.hasAssets &&
        !_assetsFile(container.patchNumber).existsSync()) {
      // Its code was built with assets the release does not have.
      return CodepushResult(CodepushOutcome.rejected,
          patchNumber: container.patchNumber,
          message: 'its assets are not on this device');
    }
    if (container.isSnapshot) return _installSnapshot(container);
    if (container.patchNumber == _loadedPatch ||
        container.patchNumber == _nativePatch) {
      return CodepushResult(
        CodepushOutcome.applied,
        patchNumber: container.patchNumber,
        message: 'already running',
      );
    }
    final native = _nativePatch;
    if (native != null && container.patchNumber < native) {
      return CodepushResult(
        CodepushOutcome.rejected,
        patchNumber: container.patchNumber,
        message: 'older than patch $native, which runs natively',
      );
    }
    final tmp = File('${_patchFile.path}.tmp')..writeAsBytesSync(bytes);
    tmp.renameSync(_patchFile.path);
    if (copy) {
      // Bytecode is made for the release, and this process runs the native
      // copy of an older patch: the next launch runs the release with this
      // patch, applied before main. A native copy of this patch or a newer
      // one, stored already or coming after it, runs in its place.
      final stored = _snapshotInfo();
      if (stored != null && stored.patch < container.patchNumber) {
        if (_bootingSnapshotFile.existsSync()) {
          _bootingSnapshotFile.deleteSync();
        }
        _deleteSnapshot();
      }
      return CodepushResult(
        CodepushOutcome.pendingRestart,
        patchNumber: container.patchNumber,
        message: native == null
            ? 'starts with the next launch'
            : 'replaces native patch $native: starts with the next launch',
      );
    }
    if (_loadedPatch != null || _droppedRunsOn) {
      return CodepushResult(
        CodepushOutcome.pendingRestart,
        patchNumber: container.patchNumber,
      );
    }
    if (container.addsClasses) {
      // The release's code calls such classes through its dispatch table,
      // which the engine extends before main: loaded here, a call would land
      // on another class's entry.
      return CodepushResult(
        CodepushOutcome.pendingRestart,
        patchNumber: container.patchNumber,
        message: 'adds classes: starts with the next launch',
      );
    }
    if (container.hasAssets) {
      // The engine puts a patch's assets in place before main, and what the
      // app has loaded already (fonts, images) is the release's.
      return CodepushResult(
        CodepushOutcome.pendingRestart,
        patchNumber: container.patchNumber,
        message: 'changes assets: starts with the next launch',
      );
    }
    // Applied live, after startup: if it breaks the app, the next launch
    // applies it again under the startup guard.
    final result = await _apply(bytes, guard: false);
    if (result.outcome == CodepushOutcome.rejected &&
        _patchFile.existsSync()) {
      _patchFile.deleteSync();
    }
    return result;
  }

  /// Stores a native patch's library for the Android embedding, which loads
  /// it instead of the release's from the next launch on.
  Future<CodepushResult> _installSnapshot(PatchContainer patch) async {
    // Built beside the folder of the snapshot in use, which stays until the
    // new one is whole and is what the patch signed.
    final tmp = File('${directory.path}/snapshot.tmp');
    final refused = await _buildSnapshotAway(
      Uint8List.fromList(patch.bytecode),
      patch.isDiff,
      // The engine checks the same hash before every launch.
      _normalize(patch.snapshotTree),
      // Not a shared library: a header with the signed container, then the
      // AOT snapshot on a page boundary. The engine checks the container,
      // then maps the snapshot with the Dart VM's ELF loader.
      _snapshotHeader(patch.bytes),
      tmp.path,
    );
    if (refused != null) {
      if (tmp.existsSync()) tmp.deleteSync();
      return CodepushResult(
        CodepushOutcome.rejected,
        patchNumber: patch.patchNumber,
        message: refused,
      );
    }
    _deleteSnapshot();
    _snapshotDir.createSync(recursive: true);
    tmp.renameSync('${_snapshotDir.path}/patch_${patch.patchNumber}.snapshot');
    _writeState(
      _snapshotInfoFile,
      jsonEncode({
        'patch': patch.patchNumber,
        'key': patch.keyId,
        'build_id': patch.snapshotBuildId,
      }),
    );
    return CodepushResult(
      CodepushOutcome.pendingRestart,
      patchNumber: patch.patchNumber,
      message: 'runs natively from the next launch',
    );
  }

  /// Puts the release's own code back for every function the loaded patch
  /// replaced, deletes the patch and never accepts its number again. A native
  /// patch keeps running until the process ends; the next launch runs the
  /// release. So does a patch that adds classes, once [start] is done: the
  /// app has objects of them by then, on the screen too, and the release's
  /// code does not know them.
  Future<CodepushResult> rollback({String reason = 'rolled back'}) async {
    if (!supported) return _unsupported;
    final runsOn = _started && _loadedPatch != null && _loadedAddsClasses;
    if (!runsOn) {
      for (final id in _replacedIds) {
        dm.restoreFunctionById(id);
      }
    }
    _replacedIds.clear();
    final numbers = {
      _loadedPatch,
      _nativePatch,
      _installedPatchNumber(),
      _snapshotInfo()?.patch,
    }.whereType<int>();
    for (final number in numbers) {
      _markBad(number);
    }
    final number = _loadedPatch ?? _nativePatch ?? numbers.firstOrNull;
    final native = _nativePatch != null;
    if (_patchFile.existsSync()) _patchFile.deleteSync();
    if (_bootingFile.existsSync()) _bootingFile.deleteSync();
    if (_crashesFile.existsSync()) _crashesFile.deleteSync();
    _deleteSnapshot();
    // The engine reads the app's own assets once the file of the patch's is
    // gone. Code that runs on needs its own: the next [start] deletes them.
    if (runsOn) _droppedRunsOn = true;
    final kept = _droppedRunsOn ? _loadedPatch ?? _droppedHere : null;
    _deleteAssets(keep: {if (kept != null) kept});
    _loadedPatch = null;
    _loadedKey = null;
    _nativePatch = null;
    _nativeKey = null;
    // The launch file keeps the patch: a native copy runs on until the
    // process ends, and what a bytecode patch made stays in it.
    _droppedHere = number ?? _droppedHere;
    return CodepushResult(
      CodepushOutcome.rolledBack,
      patchNumber: number,
      message: native
          ? '$reason; native code until the next launch'
          : runsOn
              ? '$reason; its code until the next launch'
              : reason,
    );
  }

  Future<CodepushResult> _revoke(PatchContainer revocation) async {
    final revoked = _revokedKeys()..addAll(revocation.revokedKeys);
    _writeState(_revokedFile, jsonEncode(revoked.toList()..sort()));
    final ids = revocation.revokedKeys.join(', ');
    if ((_loadedKey != null && revoked.contains(_loadedKey)) ||
        (_nativeKey != null && revoked.contains(_nativeKey))) {
      final result = await rollback(reason: 'key revoked');
      return CodepushResult(
        CodepushOutcome.keysRevoked,
        patchNumber: result.patchNumber,
        message: 'revoked $ids, running patch dropped',
      );
    }
    int? dropped;
    final installed = _installedPatch();
    if (installed != null && revoked.contains(installed.keyId)) {
      _patchFile.deleteSync();
      dropped = installed.patchNumber;
    }
    final info = _snapshotInfo();
    if (info != null && revoked.contains(info.key)) {
      _deleteSnapshot();
      dropped ??= info.patch;
    }
    if (dropped != null) {
      return CodepushResult(
        CodepushOutcome.keysRevoked,
        patchNumber: dropped,
        message: 'revoked $ids, installed patch dropped',
      );
    }
    return CodepushResult(CodepushOutcome.keysRevoked, message: 'revoked $ids');
  }

  Future<CodepushResult> _apply(Uint8List bytes, {required bool guard}) async {
    final PatchContainer patch;
    try {
      patch = _verify(bytes);
      if (patch.isRevocation || patch.isSnapshot || patch.isAssets) {
        throw const _Rejected('not a bytecode patch');
      }
    } on _Rejected catch (e) {
      return CodepushResult(CodepushOutcome.rejected, message: e.message);
    }
    if (patch.addsClasses) {
      // See [install]. Reached only when no engine applied the stored patch
      // before main.
      return CodepushResult(
        CodepushOutcome.rejected,
        patchNumber: patch.patchNumber,
        message: 'adds classes, which only the engine can put in place',
      );
    }
    if (patch.hasAssets) {
      return CodepushResult(
        CodepushOutcome.rejected,
        patchNumber: patch.patchNumber,
        message: 'changes assets, which only the engine can put in place',
      );
    }
    // Written before any patched code runs: a crash from here until
    // markHealthy rolls this patch back on the next launch.
    if (guard) _bootingFile.writeAsStringSync('${patch.patchNumber}');
    final Object? entries;
    try {
      entries = await dm.loadModuleFromBytes(Uint8List.fromList(patch.bytecode));
    } on StateError catch (e) {
      if (guard && _bootingFile.existsSync()) _bootingFile.deleteSync();
      // A library of this patch is loaded in this process already (patches
      // that share a library): the patch is fine, it loads on the next start.
      if (e.message.contains('is already loaded')) {
        return CodepushResult(
          CodepushOutcome.pendingRestart,
          patchNumber: patch.patchNumber,
          message: 'a library of this patch is loaded already',
        );
      }
      // The patch refers to something this release does not have. Nothing of
      // it runs.
      _markBad(patch.patchNumber);
      return CodepushResult(
        CodepushOutcome.rejected,
        patchNumber: patch.patchNumber,
        message: 'does not fit this release: ${e.message}',
      );
    }
    _loadedPatch = patch.patchNumber;
    _loadedKey = patch.keyId;
    var replaced = 0;
    for (final entry in entries as List<Object?>) {
      final pair = entry as List<Object?>;
      final id = pair[0] as int;
      if (dm.replaceFunctionById(id, pair[1] as Function)) {
        _replacedIds.add(id);
        replaced++;
      }
    }
    _noteRunning();
    return CodepushResult(
      CodepushOutcome.applied,
      patchNumber: patch.patchNumber,
      message: '$replaced functions replaced',
    );
  }

  /// [forNextLaunch]: the patch is stored for the engine to apply before
  /// main, not loaded into this process. A bytecode patch is then also taken
  /// when it was made for the release while a native patch runs.
  PatchContainer _verify(Uint8List bytes, {bool forNextLaunch = false}) {
    final PatchContainer container;
    try {
      container = PatchContainer.parse(bytes);
    } on FormatException catch (e) {
      throw _Rejected('not a patch (${e.message})');
    }
    // The key id is read before the signature is checked, but only to pick
    // the key: a wrong id simply fails verification.
    final id = container.keyId;
    final key =
        container.isRevocation ? keys.root[id] : keys.signing[id];
    if (key == null) {
      throw _Rejected(container.isRevocation
          ? 'revocation not signed with a root key'
          : 'unknown signing key $id');
    }
    final valid = dm.codepushVerifySignature(
      container.signedMessage,
      ed25519Signature: container.ed25519Signature,
      ed25519PublicKey: key.ed25519,
      mldsa65Signature: container.mldsa65Signature,
      mldsa65PublicKey: key.mldsa65,
    );
    // The signatures are of the header, which has the hash of the code.
    if (!valid ||
        dm.codepushSha256(container.bytecode) != container.codeSha256) {
      throw const _Rejected('bad signature');
    }
    // Only a signed header is trusted from here on.
    if (container.isRevocation) return container;
    if (_revokedKeys().contains(id)) throw _Rejected('key $id was revoked');
    // Before the build check: an app on Play says why, whatever the build.
    if (container.isSnapshot && !nativePatches) {
      throw const _Rejected('native patches are off for this app');
    }
    // A bytecode patch runs on the build it was compiled against; a native
    // patch replaces the library of the release it was built for, and a
    // patch's assets are that release's.
    final release = _releaseId ?? buildId;
    final target =
        container.isSnapshot || container.isAssets || forNextLaunch
            ? release
            : buildId;
    if (target == null || !_same(container.buildId, target)) {
      throw _Rejected('made for build ${container.buildId}, this is $target');
    }
    if (container.isSnapshot && !Platform.isAndroid) {
      throw const _Rejected('native patches run on Android only');
    }
    if (_badPatches().contains(container.patchNumber)) {
      throw _Rejected('patch ${container.patchNumber} was rolled back before');
    }
    return container;
  }

  PatchContainer? _installedPatch() {
    if (!_patchFile.existsSync()) return null;
    try {
      return PatchContainer.parse(_patchFile.readAsBytesSync());
    } on FormatException {
      return null;
    }
  }

  int? _installedPatchNumber() => _installedPatch()?.patchNumber;

  ({int patch, String key, String buildId})? _snapshotInfo() {
    if (!_snapshotInfoFile.existsSync()) return null;
    try {
      final info = jsonDecode(_snapshotInfoFile.readAsStringSync()) as Map;
      return (
        patch: info['patch'] as int,
        key: info['key'] as String,
        buildId: info['build_id'] as String,
      );
    } on Object {
      return null;
    }
  }

  void _deleteSnapshot() {
    if (_snapshotDir.existsSync()) _snapshotDir.deleteSync(recursive: true);
  }

  String? _storedRelease() {
    if (!_releaseFile.existsSync()) return null;
    try {
      return (jsonDecode(_releaseFile.readAsStringSync()) as Map)['build_id']
          as String?;
    } on Object {
      return null;
    }
  }

  /// A new release from the store: its patches start from scratch. Revoked
  /// keys stay revoked. How the last launch of the previous release ended
  /// is forgotten with it: its patch numbers are not this release's, and a
  /// report of it would name this release.
  void _forgetRelease() {
    for (final file in [
      _patchFile,
      _bootingFile,
      _badFile,
      _bootingSnapshotFile,
      _snapshotRejectedFile,
      _nativeRefusedFile,
      _assetsRejectedFile,
      _lastCrashFile,
      _crashesFile,
    ]) {
      if (file.existsSync()) file.deleteSync();
    }
    _previousLaunch = null;
    _deleteSnapshot();
    _deleteAssets();
  }

  /// Replaces [file] with [text] whole: written under another name, then
  /// renamed. A process or a device that stops halfway leaves the file as it
  /// was, not cut short.
  static void _writeState(File file, String text) {
    File('${file.path}.tmp')
      ..writeAsStringSync(text)
      ..renameSync(file.path);
  }

  /// The patch numbers kept in [file], none when there is no such file or it
  /// cannot be read: what these lists remember can be learned again.
  static Set<int> _numbers(File file) {
    if (!file.existsSync()) return <int>{};
    try {
      return (jsonDecode(file.readAsStringSync()) as List).cast<int>().toSet();
    } on Object {
      return <int>{};
    }
  }

  Set<int> _badPatches() => _numbers(_badFile);

  Set<String> _revokedKeys() => _revokedFile.existsSync()
      ? (jsonDecode(_revokedFile.readAsStringSync()) as List)
          .cast<String>()
          .toSet()
      : <String>{};

  Set<int> _nativeRefusedPatches() => _numbers(_nativeRefusedFile);

  void _nativeRefused(int number) {
    final refused = _nativeRefusedPatches()..add(number);
    _writeState(_nativeRefusedFile, jsonEncode(refused.toList()..sort()));
  }

  void _markBad(int number) {
    final bad = _badPatches()..add(number);
    _writeState(_badFile, jsonEncode(bad.toList()..sort()));
  }

  static bool _same(String a, String b) => _normalize(a) == _normalize(b);

  static String _normalize(String id) =>
      id.trim().toLowerCase().replaceAll('-', '');
}

class _Rejected implements Exception {
  const _Rejected(this.message);
  final String message;
}
