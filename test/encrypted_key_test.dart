import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iroh_ssh_app/models/connection_type.dart';
import 'package:iroh_ssh_app/services/background_session.dart';
import 'package:iroh_ssh_app/services/identity_selection.dart';
import 'package:iroh_ssh_app/services/key_storage.dart';
import 'package:iroh_ssh_app/services/session_messages.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const paths = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final storage = KeyStorage.instance;
  const secret = ' phrase with spaces ';
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('encrypted-key-');
    messenger.setMockMethodCallHandler(paths, (_) async => temp.path);
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(paths, null);
    await temp.delete(recursive: true);
  });

  test(
    'encrypted import, listing and export keep the private key locked',
    () async {
      final original = await storage.generateKey('original');
      final pair = original.keyPair! as OpenSSHKeyPair;
      final pem = pair.toPem(passphrase: secret, rounds: 1);
      await storage.deleteKey('original');

      await expectLater(
        storage.importKey(
          'cancelled',
          pem,
          requestPassphrase: (_) async => null,
        ),
        throwsA(isA<KeyUnlockCancelled>()),
      );
      expect(await storage.listKeys(), isEmpty);

      final prompts = <String>[];
      final saved = await storage.importKey(
        'locked',
        pem,
        requestPassphrase: (prompt) async {
          prompts.add(prompt);
          return prompts.length == 1 ? 'wrong' : secret;
        },
      );
      expect(prompts.last, contains('try again'));
      expect(saved.keyPair, isNull);
      final disk = await File('${temp.path}/ssh_keys/locked').readAsString();
      expect(disk, isNot(contains(secret)));
      expect(disk, isNot(contains(pair.toPem().split('\n')[1])));
      expect(await storage.readPrivateKeyPem('locked'), pem);

      final keys = await storage.listKeys();
      expect(keys.single.isEncrypted, isTrue);
      expect(keys.single.keyPair, isNull);
      expect(keys.single.publicKeyString, saved.publicKeyString);
      expect(availableIdentities(keys, []).single.label, contains('encrypted'));
      var requests = 0;
      final identity = resolveIdentities(
        [localIdentityId('locked')],
        keys,
        [],
        requestPassphrase: (_) async {
          requests++;
          return secret;
        },
      ).single;
      expect(identity.shouldProbe, isTrue);
      expect(identity.toPublicKey().encode(), pair.toPublicKey().encode());
      expect(requests, 0);
      final challenge = Uint8List.fromList([1, 2, 3]);
      for (var i = 1; i <= 2; i++) {
        final signature = await identity.sign(challenge);
        expect(signature.encode(), pair.sign(challenge).encode());
        expect(requests, i);
      }
    },
  );

  test(
    'key prompt survives late attachment and ignores stale answers',
    () async {
      final session = BackgroundSession(
        sessionId: 'test',
        username: 'test',
        displayName: 'test',
        port: 22,
        connectionType: ConnectionType.ssh,
        identities: [],
      );
      final prompts = <AuthPromptEvent>[];
      session.onSendToUi = (data) {
        final event = ServiceEvent.decode(data);
        if (event is AuthPromptEvent) prompts.add(event);
      };
      final first = session.requestKeyPassphrase('unlock');
      expect(prompts, isEmpty);
      session.onAttach();
      expect(prompts.single.echo, isFalse);
      expect(prompts.single.keyPassphrase, isTrue);
      final id = prompts.single.requestId;
      session.onDetach();
      session.onAttach();
      expect(prompts.last.requestId, id);

      void respond(int request, String response) {
        final encoded = AuthResponseCommand(
          sessionId: 'test',
          requestId: request,
          response: response,
        ).encode();
        session.handleAuthResponse(
          ServiceCommand.decode(encoded) as AuthResponseCommand,
        );
      }

      respond(id, secret);
      expect(await first, secret);
      final second = session.requestKeyPassphrase('again');
      respond(id, 'stale');
      respond(prompts.last.requestId, 'correct');
      expect(await second, 'correct');
      expect(session.replayBuffer.length, 0);
      final pending = session.requestKeyPassphrase('cancel');
      await session.disconnect();
      expect(await pending, '');
    },
  );
}
