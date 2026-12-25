import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:iroh_ssh_app/src/rust/api/simple.dart';

Future<SSHClient> connectAuthenticatedSsh({
  required String host,
  required int port,
  required String username,
  required List<SSHIdentity> identities,
  required SSHPasswordRequestHandler onPasswordRequest,
  required SSHUserInfoRequestHandler onUserInfoRequest,
  SSHHostkeyVerifyHandler? onVerifyHostKey,
  SSHUserauthBannerHandler? onUserauthBanner,
  void Function(SSHClient)? onClientCreated,
  void Function(String)? onLog,
  bool viaIroh = false,
}) async {
  for (var usePassword = false; ; usePassword = true) {
    onLog?.call(
      viaIroh
          ? 'Iroh: looking up peer and opening tunnel...'
          : 'Connecting to $host:$port...',
    );
    final socket = await SSHSocket.connect(host, port);
    SSHClient? client;
    var interactivePrompted = false;
    var handshakeComplete = false;
    final log = onLog == null ? null : _AuthLog(onLog, identities);
    try {
      client = SSHClient(
        log == null ? socket : _TraceSocket(socket, '$host:$port'),
        username: username,
        identities: identities,
        printTrace: log?.trace,
        onVerifyHostKey: (type, fingerprint) async {
          if (viaIroh && onLog != null) await _logIrohPath(port, onLog);
          onLog?.call('Server ${client?.remoteVersion}, host key $type');
          if (onVerifyHostKey != null &&
              !await onVerifyHostKey(type, fingerprint)) {
            onLog?.call('SSH host key rejected');
            return false;
          }
          handshakeComplete = true;
          final keys = identities.length == 1
              ? '1 key'
              : '${identities.length} keys';
          onLog?.call('Signing in as $username with $keys selected');
          return true;
        },
        onPasswordRequest: usePassword ? onPasswordRequest : null,
        onUserInfoRequest: (request) {
          interactivePrompted = true;
          return onUserInfoRequest(request);
        },
        onUserauthBanner: onUserauthBanner,
      );
      onClientCreated?.call(client);
      await client.authenticated;
      onLog?.call('SSH authentication succeeded');
      return client;
    } catch (error) {
      if (client == null) {
        socket.destroy();
      } else {
        await client.close();
      }
      if (viaIroh && !handshakeComplete && onLog != null) {
        await _logIrohPath(port, onLog);
      }
      if (error is SSHAuthAbortError && error.reason != null) {
        onLog?.call('SSH: ${error.reason}');
      }
      if (error is! SSHAuthFailError || usePassword || interactivePrompted) {
        rethrow;
      }
      // dartssh2 asks for a password before learning the server's methods.
      onLog?.call('Reconnecting to try password authentication...');
    } finally {
      log?.finished = true;
    }
  }
}

Future<void> _logIrohPath(int port, void Function(String) log) async {
  try {
    final info = await connectionInfo(port: port);
    if (info == null) {
      log('Iroh: no active path');
    } else if (info.isDirect) {
      log('Iroh: direct connection');
    } else if (info.isRelay) {
      log('Iroh: connected through relay ${info.relayUrl ?? ''}');
    }
  } catch (error) {
    log('Iroh: $error');
  }
}

// dartssh2 exposes the server's remaining methods only through its trace.
// This observer never drives authentication decisions.
class _AuthLog {
  final void Function(String) write;
  final List<SSHIdentity> identities;
  bool finished = false;
  int _nextKey = 0;
  bool _signing = false;
  String? _method;

  _AuthLog(this.write, this.identities);

  static final _request = RegExp(
    r'SSH_Message_Userauth_Request\(.*methodName: (.+)\)$',
  );
  static final _failure = RegExp(
    r'SSH_Message_Userauth_Failure\(methodsLeft: \[(.*)\], partialSuccess: (true|false)\)$',
  );

  void trace(String? message) {
    if (finished || message == null) return;
    if (message.startsWith('-> ')) {
      final method = _request.firstMatch(message)?.group(1);
      if (method == null) return;
      _method = method;
      if (method == 'publickey' && _signing) {
        _signing = false;
      } else if (method == 'publickey' && _nextKey < identities.length) {
        final key = identities[_nextKey++];
        write('Offering key $_nextKey: ${key.comment ?? key.type}');
      } else {
        write('Trying $method');
      }
    } else if (message.contains('SSH_Message_Userauth_PK_Ok(')) {
      _signing = true;
      write('Server accepts key, requesting signature');
    } else {
      final failure = _failure.firstMatch(message);
      if (failure == null) return;
      final methods = failure.group(1)!;
      final outcome = failure.group(2) == 'true'
          ? 'partially accepted'
          : 'rejected';
      write(
        '${_method ?? 'Authentication'} $outcome. Server offers: ${methods.isEmpty ? 'none' : methods}',
      );
    }
  }
}

// dartssh2 formats its socket for each trace message. Its native toString()
// reads remoteAddress, which throws if the peer closes during key exchange.
class _TraceSocket implements SSHSocket {
  final SSHSocket socket;
  final String address;

  _TraceSocket(this.socket, this.address);

  @override
  String toString() => address;
  @override
  Stream<Uint8List> get stream => socket.stream;
  @override
  StreamSink<List<int>> get sink => socket.sink;
  @override
  Future<void> get done => socket.done;
  @override
  Future<void> flush() => socket.flush();
  @override
  Future<void> close() => socket.close();
  @override
  void destroy() => socket.destroy();
}
