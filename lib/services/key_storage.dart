import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pinenacl/ed25519.dart' as ed25519;

typedef PassphrasePrompt = Future<String?> Function(String prompt);

class KeyUnlockCancelled implements Exception {
  @override
  String toString() => 'SSH key unlock cancelled';
}

SSHKeyPair _decodeKey((String, String) input) =>
    SSHKeyPair.fromPem(input.$1, input.$2).first;

Future<SSHKeyPair> _unlock(
  String name,
  String pem,
  PassphrasePrompt? request,
) async {
  if (request == null) throw StateError('A key passphrase is required');
  var retry = false;
  while (true) {
    final prompt = retry
        ? 'Could not unlock "$name". Check the passphrase and try again.'
        : 'Enter the passphrase for "$name".';
    final passphrase = await request(prompt);
    if (passphrase == null || passphrase.isEmpty) throw KeyUnlockCancelled();
    try {
      // OpenSSH bcrypt can take long enough to stall the UI or other sessions.
      return await compute(_decodeKey, (pem, passphrase));
    } on SSHKeyDecodeError {
      retry = true;
    }
  }
}

class StoredKey {
  final String name;
  final String publicKeyString;
  final SSHKeyPair? keyPair;
  final _EncryptedKey? _encrypted;

  StoredKey({
    required this.name,
    required this.publicKeyString,
    required SSHKeyPair this.keyPair,
  }) : _encrypted = null;

  StoredKey._locked(this.name, _EncryptedKey key)
    : _encrypted = key,
      keyPair = null,
      publicKeyString =
          '${SSHHostKey.getType(key.publicKey)} '
          '${base64Encode(key.publicKey)} $name';

  bool get isEncrypted => _encrypted != null;

  SSHIdentity createIdentity(PassphrasePrompt? request) {
    final encrypted = _encrypted;
    if (encrypted == null) return keyPair!;
    return SSHIdentity.custom(
      type: encrypted.type,
      publicKey: SSHRawHostKey(encrypted.publicKey),
      comment: name,
      shouldProbe: true,
      signer: (challenge) async {
        final pair = await _unlock(name, encrypted.pem, request);
        if (!listEquals(pair.toPublicKey().encode(), encrypted.publicKey)) {
          throw StateError('SSH key does not match the saved public key');
        }
        return pair.sign(challenge);
      },
    );
  }
}

// Store the original encrypted PEM and just enough public information to
// offer the key without unlocking it (including legacy RSA and EC PEM files).
class _EncryptedKey {
  final String pem;
  final String type;
  final Uint8List publicKey;

  _EncryptedKey(this.pem, this.type, this.publicKey);

  factory _EncryptedKey.decode(String data) {
    final json = jsonDecode(data) as Map<String, dynamic>;
    return _EncryptedKey(
      json['pem'] as String,
      json['type'] as String,
      base64Decode(json['publicKey'] as String),
    );
  }

  String encode() => jsonEncode({
    'pem': pem,
    'type': type,
    'publicKey': base64Encode(publicKey),
  });
}

class KeyStorage {
  static KeyStorage? _instance;
  static KeyStorage get instance => _instance ??= KeyStorage._();

  KeyStorage._();

  Future<Directory> get _keyDir async {
    final appDir = await getApplicationDocumentsDirectory();
    final dir = Directory('${appDir.path}/ssh_keys');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<StoredKey> generateKey(String name) async {
    final signer = ed25519.SigningKey.generate();
    final publicKey = Uint8List.fromList(signer.verifyKey.asTypedList);
    final privateKey = Uint8List.fromList(signer.asTypedList);

    final keyPair = OpenSSHEd25519KeyPair(publicKey, privateKey, name);
    final pem = keyPair.toPem();

    final dir = await _keyDir;
    final file = File('${dir.path}/$name');
    await file.writeAsString(pem);
    await _chmodPrivateKey(file.path);

    return StoredKey(
      name: name,
      publicKeyString: _formatPublicKey(publicKey, name),
      keyPair: keyPair,
    );
  }

  Future<StoredKey> importKey(
    String name,
    String pemContent, {
    PassphrasePrompt? requestPassphrase,
  }) async {
    final encrypted = SSHKeyPair.isEncryptedPem(pemContent);
    final key = encrypted
        ? await _unlock(name, pemContent, requestPassphrase)
        : SSHKeyPair.fromPem(pemContent).first;
    final locked = encrypted
        ? _EncryptedKey(pemContent, key.type, key.toPublicKey().encode())
        : null;
    final dir = await _keyDir;
    final file = File('${dir.path}/$name');
    await file.writeAsString(locked?.encode() ?? pemContent);
    await _chmodPrivateKey(file.path);
    return locked != null
        ? StoredKey._locked(name, locked)
        : StoredKey(
            name: name,
            publicKeyString: _publicKeyFromPair(key, name),
            keyPair: key,
          );
  }

  Future<List<StoredKey>> listKeys() async {
    final dir = await _keyDir;
    if (!await dir.exists()) return [];

    final keys = <StoredKey>[];
    await for (final entity in dir.list()) {
      if (entity is File) {
        try {
          final name = entity.uri.pathSegments.last;
          final pem = await entity.readAsString();
          if (pem.startsWith('{')) {
            keys.add(StoredKey._locked(name, _EncryptedKey.decode(pem)));
            continue;
          }
          final keyPairs = SSHKeyPair.fromPem(pem);
          if (keyPairs.isNotEmpty) {
            final keyPair = keyPairs.first;
            keys.add(
              StoredKey(
                name: name,
                publicKeyString: _publicKeyFromPair(keyPair, name),
                keyPair: keyPair,
              ),
            );
          }
        } catch (_) {
          // Skip invalid key files
        }
      }
    }
    return keys;
  }

  Future<String> readPrivateKeyPem(String name) async {
    final dir = await _keyDir;
    final file = File('${dir.path}/$name');
    final data = await file.readAsString();
    return data.startsWith('{') ? _EncryptedKey.decode(data).pem : data;
  }

  Future<void> deleteKey(String name) async {
    final dir = await _keyDir;
    final file = File('${dir.path}/$name');
    if (await file.exists()) {
      await file.delete();
    }
  }

  Future<void> _chmodPrivateKey(String path) async {
    if (Platform.isLinux || Platform.isMacOS) {
      await Process.run('chmod', ['600', path]);
    }
  }

  String _formatPublicKey(Uint8List publicKey, String comment) {
    final writer = SSHMessageWriter();
    writer.writeUtf8('ssh-ed25519');
    writer.writeString(publicKey);
    final blob = base64Encode(writer.takeBytes());
    return 'ssh-ed25519 $blob $comment';
  }

  String _publicKeyFromPair(SSHKeyPair keyPair, String comment) {
    final hostKey = keyPair.toPublicKey();
    final blob = base64Encode(hostKey.encode());
    return '${keyPair.name} $blob $comment';
  }
}

class SSHMessageWriter {
  final _data = BytesBuilder();

  void writeUint32(int value) {
    _data.add([
      (value >> 24) & 0xFF,
      (value >> 16) & 0xFF,
      (value >> 8) & 0xFF,
      value & 0xFF,
    ]);
  }

  void writeString(Uint8List data) {
    writeUint32(data.length);
    _data.add(data);
  }

  void writeUtf8(String text) {
    writeString(Uint8List.fromList(utf8.encode(text)));
  }

  Uint8List takeBytes() => _data.takeBytes();
}
