import 'dart:convert';
import 'dart:typed_data';

/// A signed container, format 3. All integers little endian.
///
/// ```
/// magic      8 bytes   "PTLCP1\n\0"
/// headerLen  u32
/// header     UTF-8 JSON, see below
/// ---------- everything above is the signed message ----------
/// codeLen    u32
/// code       codeLen bytes: dart2bytecode output, a whole AOT library for a
///            native patch, empty for a revocation
/// ed25519    64 bytes
/// mldsa65    3309 bytes (context "patchlane-v1")
/// ```
///
/// Every header has the SHA-256 of the code, `"code_sha256":"<hex>"` (left
/// out below), so the signatures cover the code through it. They are checked
/// at every launch, and both algorithms are slow over much data.
///
/// A patch, signed with a signing key:
/// `{"format":3,"key":"<id>","build_id":"<hex>","patch":<n>}`
/// Its bytecode runs on the build `build_id` (the release, or the native
/// patch a device runs), right away, in the interpreter.
///
/// A native patch, signed with a signing key, carries the same patch as a
/// whole AOT library (`libapp.so`, Android only) built from the patched
/// source with the release's engine and flags:
/// `{"format":3,"key":"<id>","build_id":"<release hex>","patch":<n>,
///   "kind":"snapshot","snapshot_build_id":"<hex of the library>",
///   "snapshot_tree":"<hex, see [treeHash]>"}`
/// It runs from the next launch on, at full speed. With `"encoding":"pldiff"`
/// the code is the diff from the release's library (package:patchlane_diff).
/// The engine checks the container again before every launch with the
/// library, and the library against `snapshot_tree`.
///
/// A patch whose source changed or added assets says so in the header of
/// its code, bytecode and native alike: `"assets":true`. Its code was built
/// with them and never runs without them.
///
/// The assets of such a patch, signed with a signing key. The code is their
/// index, and the assets follow the container, back to back:
/// `{"format":3,"key":"<id>","build_id":"<release hex>","patch":<n>,
///   "kind":"assets","data_length":<bytes after the container>}`
/// `{"assets":[{"name":"<asset key>","offset":<in the data>,"size":<bytes>,
///   "sha256":"<hex>"}, ...]}`
/// The engine puts them in front of the app's own assets in a launch that
/// runs the patch's code, after checking the container; each asset is
/// checked against its signed hash when the app first reads it.
///
/// A revocation, signed with a root key, with no bytecode:
/// `{"format":3,"key":"<root id>","revoke":["<signing key id>", ...]}`
class PatchContainer {
  PatchContainer._(this.bytes, this.header, this.bytecode, this.signedLength,
      this._signatures);

  static const magic = [0x50, 0x54, 0x4c, 0x43, 0x50, 0x31, 0x0a, 0x00];
  static const format = 3;
  static const ed25519SignatureLength = 64;
  static const mldsa65SignatureLength = 3309;
  static const signaturesLength =
      ed25519SignatureLength + mldsa65SignatureLength;

  /// The whole container as received.
  final Uint8List bytes;

  /// The decoded header.
  final Map<String, Object?> header;

  /// The dart2bytecode module, the AOT library of a native patch, or empty
  /// for a revocation.
  final Uint8List bytecode;

  /// Length of the signed message at the start of [bytes].
  final int signedLength;

  /// Where the signatures start in [bytes].
  final int _signatures;

  /// The id of the key that signed this container.
  String get keyId => header['key'] as String;

  /// True for a revocation, false for a patch.
  bool get isRevocation => header.containsKey('revoke');

  /// The signing keys a revocation withdraws.
  List<String> get revokedKeys =>
      (header['revoke'] as List<Object?>).cast<String>();

  /// The release a patch was compiled against.
  String get buildId => header['build_id'] as String;

  /// Increases with every patch of one release.
  int get patchNumber => header['patch'] as int;

  /// True for a native patch: [bytecode] is a whole AOT library.
  bool get isSnapshot => header['kind'] == 'snapshot';

  /// True for the assets of a patch: [bytecode] is their index, and
  /// [dataLength] bytes of assets follow the container.
  bool get isAssets => header['kind'] == 'assets';

  /// How many bytes of assets follow an assets container.
  int get dataLength => header['data_length'] as int;

  /// True for the code of a patch that changed or added assets: it runs
  /// with them only.
  bool get hasAssets => header['assets'] == true;

  /// True for a bytecode patch with classes the release's own code calls (a
  /// new widget, a State the patch rebuilds): `classes` holds where the
  /// release's dispatch table reaches them. Only the engine can put that in
  /// place, before any code of the app runs.
  bool get addsClasses => header.containsKey('classes');

  /// True when a native patch carries the diff from the release's library
  /// (`package:patchlane_diff`) instead of the whole library.
  bool get isDiff => header['encoding'] == 'pldiff';

  /// The build ID of a native patch's own library.
  String get snapshotBuildId => header['snapshot_build_id'] as String;

  /// The [treeHash] of a native patch's whole library, after the diff is
  /// applied.
  String get snapshotTree => header['snapshot_tree'] as String;

  /// The SHA-256 (hex) [bytecode] must have.
  String get codeSha256 => header['code_sha256'] as String;

  Uint8List get signedMessage =>
      Uint8List.sublistView(bytes, 0, signedLength);

  Uint8List get ed25519Signature => Uint8List.sublistView(
        bytes,
        _signatures,
        _signatures + ed25519SignatureLength,
      );

  Uint8List get mldsa65Signature =>
      Uint8List.sublistView(bytes, _signatures + ed25519SignatureLength);

  /// The length of the container [bytes] start with, by its own length
  /// fields: the assets of a patch follow their container. Throws a
  /// [FormatException] when [bytes] are too short for it.
  static int lengthOf(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    var offset = magic.length;
    if (bytes.length < offset + 4) {
      throw const FormatException('patch too short');
    }
    offset += 4 + data.getUint32(offset, Endian.little);
    if (bytes.length < offset + 4) {
      throw const FormatException('bad header length');
    }
    offset += 4 + data.getUint32(offset, Endian.little) + signaturesLength;
    if (bytes.length < offset) {
      throw const FormatException('bad bytecode length');
    }
    return offset;
  }

  /// Parses [bytes]. Throws a [FormatException] when they are not a container.
  /// Parsing proves nothing: verify the signatures before trusting any field,
  /// then [bytecode] against [codeSha256] before using it.
  static PatchContainer parse(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    if (bytes.length < magic.length + 8 + signaturesLength) {
      throw const FormatException('patch too short');
    }
    for (var i = 0; i < magic.length; i++) {
      if (bytes[i] != magic[i]) throw const FormatException('not a patch');
    }
    var offset = magic.length;
    final headerLength = data.getUint32(offset, Endian.little);
    offset += 4;
    if (offset + headerLength + 4 > bytes.length - signaturesLength) {
      throw const FormatException('bad header length');
    }
    final headerJson =
        utf8.decode(Uint8List.sublistView(bytes, offset, offset + headerLength));
    offset += headerLength;
    final signedLength = offset;
    final codeLength = data.getUint32(offset, Endian.little);
    offset += 4;
    if (offset + codeLength != bytes.length - signaturesLength) {
      throw const FormatException('bad bytecode length');
    }
    final bytecode = Uint8List.sublistView(bytes, offset, offset + codeLength);
    final header = jsonDecode(headerJson);
    if (header is! Map<String, Object?> ||
        header['format'] != format ||
        header['key'] is! String ||
        header['code_sha256'] is! String) {
      throw const FormatException('bad header');
    }
    final revoke = header['revoke'];
    final kind = header['kind'];
    final isPatch = header['build_id'] is String &&
        header['patch'] is int &&
        (kind == null ||
            (kind == 'snapshot' &&
                header['snapshot_build_id'] is String &&
                header['snapshot_tree'] is String) ||
            (kind == 'assets' && header['data_length'] is int));
    final isRevocation = revoke is List &&
        revoke.isNotEmpty &&
        revoke.every((id) => id is String) &&
        codeLength == 0;
    if (isPatch == isRevocation) throw const FormatException('bad header');
    return PatchContainer._(bytes, header, bytecode, signedLength, offset + codeLength);
  }
}

const _treeChunk = 1 << 20;

/// The hash (hex) a native patch's header has of its whole library: the
/// SHA-256 of "PTLTREE1", the size as a u64 and the SHA-256 of every 1 MiB
/// of it. The engine checks it before every launch, the parts on several
/// cores at once. [sha256] makes the SHA-256 as hex.
String treeHash(Uint8List bytes, String Function(Uint8List) sha256) {
  final root = BytesBuilder()..add(ascii.encode('PTLTREE1'));
  final size = ByteData(8)..setUint64(0, bytes.length, Endian.little);
  root.add(size.buffer.asUint8List());
  for (var start = 0; start < bytes.length; start += _treeChunk) {
    final left = bytes.length - start;
    final hex = sha256(Uint8List.sublistView(
        bytes, start, start + (left < _treeChunk ? left : _treeChunk)));
    for (var i = 0; i < hex.length; i += 2) {
      root.addByte(int.parse(hex.substring(i, i + 2), radix: 16));
    }
  }
  return sha256(root.takeBytes());
}
