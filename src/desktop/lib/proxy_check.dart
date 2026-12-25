import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'engine.dart';

// Negotiate only with the user-selected server. No CONNECT request, DNS query
// for a sample website, download, or traffic via an alternate route.
enum ProxyResult {
  connected,
  authenticated,
  rejected,
  method,
  timeout,
  unavailable,
}

class ProxyTest {
  Socket? _socket;
  bool _canceled = false;

  void cancel() {
    _canceled = true;
    _socket?.destroy();
  }

  Future<ProxyResult> run(
    Socks5Proxy proxy, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      final socket = _socket = await Socket.connect(
        proxy.host,
        proxy.port,
        timeout: timeout,
      );
      if (_canceled) return ProxyResult.unavailable;
      return await _negotiate(socket, proxy).timeout(timeout);
    } on TimeoutException {
      return ProxyResult.timeout;
    } on IOException {
      return ProxyResult.unavailable;
    } finally {
      cancel();
    }
  }

  Future<ProxyResult> _negotiate(Socket socket, Socks5Proxy proxy) async {
    final input = StreamIterator<int>(socket.expand((part) => part).take(4));
    Future<int> read() async {
      if (!await input.moveNext()) throw const SocketException('Proxy closed');
      return input.current;
    }

    try {
      final auth = proxy.username.isNotEmpty;
      // Offer exactly the requested method, so a successful password test
      // cannot be mistaken for an unauthenticated connection.
      final method = auth ? 2 : 0;
      socket.add([5, 1, method]);
      await socket.flush();
      if (await read() != 5) return ProxyResult.unavailable;
      if (await read() != method) return ProxyResult.method;
      if (!auth) return ProxyResult.connected;
      if (_canceled) return ProxyResult.unavailable;
      final username = utf8.encode(proxy.username);
      final password = utf8.encode(proxy.password);
      socket.add([
        1,
        username.length,
        ...username,
        password.length,
        ...password,
      ]);
      await socket.flush();
      if (await read() != 1) return ProxyResult.unavailable;
      return await read() == 0
          ? ProxyResult.authenticated
          : ProxyResult.rejected;
    } finally {
      await input.cancel();
    }
  }
}
