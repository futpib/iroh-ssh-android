import 'dart:convert';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iroh_ssh_app/models/connection_type.dart';
import 'package:iroh_ssh_app/services/background_session.dart';
import 'package:iroh_ssh_app/services/session_messages.dart';
import 'package:iroh_ssh_app/services/ssh_authentication.dart';

void main() {
  test('uses server prompts and falls back for password-only SSH', () async {
    final python = Platform.environment['SSH_AUTH_PYTHON'] ?? 'python3';
    final server = await Process.start(python, [
      'test/fixtures/ssh_auth_server.py',
    ]);
    addTearDown(() async {
      server.kill();
      await server.exitCode;
    });
    final portLine = await server.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 10));
    final port = (jsonDecode(portLine) as Map<String, dynamic>)['port'] as int;

    var passwordRequests = 0;
    var createdClients = 0;
    final promptNames = <String>[];
    final log = <String>[];
    final interactive = await connectAuthenticatedSsh(
      host: '127.0.0.1',
      port: port,
      username: 'interactive',
      identities: const [],
      onVerifyHostKey: (_, _) => true,
      onClientCreated: (_) => createdClients++,
      onLog: log.add,
      onPasswordRequest: () {
        passwordRequests++;
        return 'test password';
      },
      onUserInfoRequest: (request) {
        promptNames.add(request.name);
        return switch (request.name) {
          'Server sign-in' => ['test account', 'test password'],
          'Verification' => ['123456'],
          _ => null,
        };
      },
    ).timeout(const Duration(seconds: 10));
    expect(promptNames, ['Server sign-in', 'Verification']);
    expect(passwordRequests, 0);
    expect(createdClients, 1);
    interactive.close();
    expect(log, contains('Trying keyboard-interactive'));
    expect(log.last, 'SSH authentication succeeded');
    expect(log.join(), isNot(contains('test password')));
    expect(log.join(), isNot(contains('123456')));
    log.clear();

    final password = await connectAuthenticatedSsh(
      host: '127.0.0.1',
      port: port,
      username: 'password',
      identities: const [],
      onVerifyHostKey: (_, _) => true,
      onClientCreated: (_) => createdClients++,
      onLog: log.add,
      onPasswordRequest: () {
        passwordRequests++;
        return 'test password';
      },
      onUserInfoRequest: (_) => null,
    ).timeout(const Duration(seconds: 10));
    expect(passwordRequests, 1);
    expect(createdClients, 3);
    password.close();
    expect(
      log,
      contains('keyboard-interactive rejected. Server offers: password'),
    );
    expect(log, contains('Trying password'));
    expect(log.last, 'SSH authentication succeeded');
    expect(log.join(), isNot(contains('test password')));

    log.clear();
    await expectLater(
      connectAuthenticatedSsh(
        host: '127.0.0.1',
        port: port,
        username: 'password',
        identities: const [],
        onVerifyHostKey: (_, _) => true,
        onLog: log.add,
        onPasswordRequest: () => 'incorrect test password',
        onUserInfoRequest: (_) => null,
      ).timeout(const Duration(seconds: 10)),
      throwsA(isA<SSHAuthFailError>()),
    );
    expect(log, contains('password rejected. Server offers: password'));
    expect(log.join(), isNot(contains('incorrect test password')));
    expect(log, isNot(contains('SSH authentication succeeded')));
  });

  test('a failure before tab creation is available on attach', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) => socket.destroy());
    final events = <ServiceEvent>[];
    final session = BackgroundSession(
      sessionId: 'early',
      displayName: 'test',
      username: 'test',
      port: server.port,
      identities: [],
      connectionType: ConnectionType.ssh,
      sshHost: '127.0.0.1',
      sshPort: server.port,
    )..onSendToUi = (raw) => events.add(ServiceEvent.decode(raw));
    await session.connect().timeout(const Duration(seconds: 5));
    expect(events, isEmpty);
    session.onAttach();
    expect(events.single, isA<ErrorEvent>());
    final output = utf8.decode(session.replayBuffer.read());
    expect(output, contains('Connecting to 127.0.0.1:${server.port}'));
    expect(
      output.split('\r\n').where((line) => line.startsWith('Error: ')),
      hasLength(1),
    );
    expect(output, isNot(contains('Trying password')));
  });
}
