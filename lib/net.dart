import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
// Read only, so that tests can fake a server with http.runWithClient.
// ignore: implementation_imports
import 'package:http/src/client.dart' show zoneClient;
import 'package:http2/http2.dart' hide Settings;

const userAgent =
    'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Mobile Safari/537.36';

/// How long a request waits for an answer, and for the next part of a body that has stopped arriving. A large
/// download that keeps arriving takes as long as it needs. Shortened in tests.
Duration patience = const Duration(seconds: 30);

/// A site wants its Cloudflare check passed by hand (the verification page can).
class CloudflareChallenge implements Exception {
  CloudflareChallenge(this.url);
  final String url;
  @override
  String toString() =>
      'Cloudflare verification required for ${Uri.parse(url).host}';
}

/// How the site adapters reach the network: plain GETs ([HttpNet]), or through a Cloudflare clearance
/// (`CloudflareNet`, cloudflare.dart). A fake in tests. Failures are an [HttpException] (or a [CloudflareChallenge]).
abstract class Net {
  Future<String> text(String url, {Map<String, String>? headers});
  Future<Uint8List> bytes(String url, {Map<String, String>? headers});
}

/// Every plain HTTP request the sites make; a MockClient in tests.
@visibleForTesting
http.Client httpClient = http.Client();

/// [httpClient], its connections kept open between requests, for the accounts' APIs and the user's own servers; in
/// tests the client `http.runWithClient` gives instead.
// ignore: invalid_use_of_internal_member
http.Client get apiClient => zoneClient ?? httpClient;

/// [work] on each of [items], at most [size] at a time, answered in order.
Future<List<R>> inBatches<T, R>(
  List<T> items,
  int size,
  Future<R> Function(T) work,
) async => [
  for (var i = 0; i < items.length; i += size)
    ...await Future.wait(items.skip(i).take(size).map(work)),
];

/// Hosts whose Cloudflare turns away HTTP/1.1 (all package:http speaks), e.g. animepahe's kwik player and its CDN.
final _h2Hosts = <String>{};

/// HTTP/1.1, then HTTP/2 for the hosts that refuse it (and from then on).
class HttpNet implements Net {
  const HttpNet();

  Future<http.Response> _get(String url, Map<String, String>? headers) async {
    final uri = Uri.parse(url);
    final all = {'User-Agent': userAgent, ...?headers};
    if (!_h2Hosts.contains(uri.host)) {
      final res = await _send(uri, all);
      if (res.statusCode == 200) {
        return http.Response.bytes(
          await _body(res.stream, uri),
          200,
          headers: res.headers,
          request: res.request,
        );
      }
      await res.stream.drain<void>();
      if (res.statusCode != 403) {
        throw HttpException('HTTP ${res.statusCode}', uri: uri);
      }
    }
    final (int, Map<String, String>, Uint8List) h2;
    try {
      h2 = await h2Get(uri, all);
    } on TimeoutException {
      throw HttpException('Timed out', uri: uri);
    }
    final (status, response, body) = h2;
    if (status != 200) throw HttpException('HTTP $status', uri: uri);
    _h2Hosts.add(uri.host);
    return http.Response.bytes(
      body,
      status,
      headers: {'content-type': ?response['content-type']},
    );
  }

  @override
  Future<String> text(String url, {Map<String, String>? headers}) async =>
      utf8.decode((await _get(url, headers)).bodyBytes, allowMalformed: true);

  @override
  Future<Uint8List> bytes(String url, {Map<String, String>? headers}) async =>
      (await _get(url, headers)).bodyBytes;
}

/// [text] decoded; a big one (a whole AniList/MAL list, a Jellyfin library is hundreds of KB) off the UI isolate,
/// where it would drop frames. A small one stays here: spawning an isolate costs more than it saves.
Future<dynamic> decodeJson(String text) async => text.length > 32 * 1024
    ? await Isolate.run(() => jsonDecode(text))
    : jsonDecode(text);

Future<String> postJson(
  String url,
  Object body, {
  Map<String, String>? headers,
}) async {
  final uri = Uri.parse(url);
  final response = await httpClient
      .post(
        uri,
        headers: {
          'User-Agent': userAgent,
          ...?headers,
          'Content-Type': 'application/json',
        },
        body: jsonEncode(body),
      )
      .timeout(patience);
  if (response.statusCode != 200) {
    throw HttpException('HTTP ${response.statusCode}', uri: uri);
  }
  return response.body;
}

/// [request] (a form, a multipart upload) sent and answered in full.
Future<http.Response> send(http.BaseRequest request) async =>
    http.Response.fromStream(await httpClient.send(request).timeout(patience));

Future<String> fetch(String url, {Map<String, String>? headers}) =>
    const HttpNet().text(url, headers: headers);

/// [url]'s body as it arrives, once the host has answered 200, for the relay to pass on before a large segment has
/// finished downloading; over HTTP/2 for the hosts that refuse HTTP/1.1.
Future<Stream<List<int>>> streamBytes(
  String url, {
  Map<String, String>? headers,
}) async {
  final uri = Uri.parse(url);
  final all = {'User-Agent': userAgent, ...?headers};
  if (!_h2Hosts.contains(uri.host)) {
    final res = await _send(uri, all);
    if (res.statusCode == 200) return _unquiet(res.stream, uri);
    await res.stream.drain<void>();
    if (res.statusCode != 403) {
      throw HttpException('HTTP ${res.statusCode}', uri: uri);
    }
  }
  final (int, Map<String, String>, Stream<List<int>>) h2;
  try {
    h2 = await h2Stream(uri, all);
  } on TimeoutException {
    throw HttpException('Timed out', uri: uri);
  }
  final (status, _, body) = h2;
  if (status != 200) {
    body.listen(null).cancel().ignore();
    throw HttpException('HTTP $status', uri: uri);
  }
  _h2Hosts.add(uri.host);
  return _unquiet(body, uri);
}

/// [url] answered as it arrives, whatever the status, for a caller saving a large file in parts (a Range header
/// answered 206). HTTP/1.1 only.
Future<http.StreamedResponse> openGet(
  String url, {
  Map<String, String>? headers,
}) async {
  final uri = Uri.parse(url);
  final res = await _send(uri, {'User-Agent': userAgent, ...?headers});
  return http.StreamedResponse(
    _unquiet(res.stream, uri),
    res.statusCode,
    contentLength: res.contentLength,
    request: res.request,
    headers: res.headers,
    isRedirect: res.isRedirect,
    persistentConnection: res.persistentConnection,
    reasonPhrase: res.reasonPhrase,
  );
}

/// A GET answered within [patience], or an [HttpException].
Future<http.StreamedResponse> _send(Uri uri, Map<String, String> headers) =>
    httpClient
        .send(http.Request('GET', uri)..headers.addAll(headers))
        .timeout(
          patience,
          onTimeout: () => throw HttpException('Timed out', uri: uri),
        );

/// [body] as it arrives, failing with an [HttpException] once it goes quiet for [patience].
Stream<List<int>> _unquiet(Stream<List<int>> body, Uri uri) => body.timeout(
  patience,
  onTimeout: (sink) => sink
    ..addError(HttpException('Timed out', uri: uri))
    ..close(),
);

/// All of [body], or an [HttpException] once it goes quiet for [patience].
// Not through [_unquiet]: under a widget test's clock a Stream.timeout only ends once the test does.
Future<Uint8List> _body(Stream<List<int>> body, Uri uri) async {
  final bytes = BytesBuilder(copy: false);
  final parts = StreamIterator(body);
  try {
    while (await parts.moveNext().timeout(patience)) {
      bytes.add(parts.current);
    }
  } on TimeoutException {
    parts.cancel().ignore();
    throw HttpException('Timed out', uri: uri);
  }
  return bytes.takeBytes();
}

Future<Uint8List> fetchBytes(String url, {Map<String, String>? headers}) =>
    const HttpNet().bytes(url, headers: headers);

/// One HTTP/2 GET, answered in full. package:http speaks only HTTP/1.1, which Cloudflare turns away on some sites
/// (animepahe). [extra] overrides the default user agent; names are lowercased as HTTP/2 requires.
Future<(int, Map<String, String>, Uint8List)> h2Get(
  Uri uri, [
  Map<String, String> extra = const {},
]) async {
  final (status, response, body) = await h2Stream(uri, extra);
  final bytes = BytesBuilder(copy: false);
  await for (final part in body.timeout(patience)) {
    bytes.add(part);
  }
  return (status, response, bytes.takeBytes());
}

/// Closes all idle pooled HTTP/2 connections (e.g. after a Wi-Fi AP roam leaves old sockets half-open).
void dropIdleConnections() => _H2Connection.dropAll();

/// [h2Get] with the body as it arrives. The body has to be listened to (cancelling is enough), or its connection
/// stays open.
Future<(int, Map<String, String>, Stream<List<int>>)> h2Stream(
  Uri uri, [
  Map<String, String> extra = const {},
]) async {
  final headers = [
    Header.ascii(':method', 'GET'),
    Header.ascii(':path', uri.hasQuery ? '${uri.path}?${uri.query}' : uri.path),
    Header.ascii(':scheme', 'https'),
    Header.ascii(':authority', uri.host),
    for (final MapEntry(:key, :value) in {
      'user-agent': userAgent,
      for (final MapEntry(:key, :value) in extra.entries)
        key.toLowerCase(): value,
    }.entries)
      Header.ascii(key, value),
  ];
  while (true) {
    final kept = _H2Connection.kept(uri.host);
    final connection = kept ?? await _H2Connection.open(uri.host);
    try {
      return await connection.get(headers);
    } on TimeoutException {
      // The network may have changed under the kept ones (Wi-Fi to mobile): the next request starts afresh.
      _H2Connection.drop(uri.host);
      rethrow;
    } catch (_) {
      // The server closed a kept connection just as it was used: on to the next, and in the end a new one.
      if (kept == null) rethrow;
    }
  }
}

/// Connects to a host for HTTP/2; a local server in tests.
@visibleForTesting
Future<Socket> Function(String host) h2Connect = (host) => SecureSocket.connect(
  host,
  443,
  supportedProtocols: const ['h2'],
  timeout: const Duration(seconds: 15),
);

/// An HTTP/2 connection, kept open between requests since a new one costs several round trips.
///
/// It carries one request at a time, and a host asked for several at once gets several connections. The http2
/// package gives a connection's streams one small flow-control window between them, so a segment the player has
/// paused would hold up every other request beside it.
class _H2Connection {
  _H2Connection(this.host, this._transport);

  static Future<_H2Connection> open(String host) async {
    final socket = await h2Connect(host);
    // Held back until the last one is acknowledged, the tiny frames that ask for more of a body leave the server
    // waiting every 64 KB.
    socket.setOption(SocketOption.tcpNoDelay, true);
    return _H2Connection(host, ClientTransportConnection.viaSocket(socket));
  }

  /// How long one waits for its next request, as dart:io's HTTP/1.1 ones do.
  static const _keep = Duration(seconds: 15);
  static final _idle = <String, List<_H2Connection>>{};

  final String host;
  final ClientTransportConnection _transport;
  Timer? _expiry;
  late DateTime _idleSince;

  /// The one last used for [host] that can take a request; null when there's none.
  static _H2Connection? kept(String host) {
    final idle = _idle[host];
    while (idle != null && idle.isNotEmpty) {
      final connection = idle.removeLast();
      connection._expiry?.cancel();
      // By the clock too: timers stand still while the device sleeps.
      if (connection._transport.isOpen &&
          DateTime.now().difference(connection._idleSince) < _keep) {
        return connection;
      }
      connection._close();
    }
    _idle.remove(host);
    return null;
  }

  /// Closes all idle connections across all hosts (e.g. after a network handoff).
  static void dropAll() {
    for (final list in _idle.values) {
      for (final connection in list) {
        connection._close();
      }
    }
    _idle.clear();
  }

  /// Closes the ones waiting for a request to [host].
  static void drop(String host) {
    for (final connection in _idle.remove(host) ?? const <_H2Connection>[]) {
      connection._close();
    }
  }

  void _close() {
    _expiry?.cancel();
    // terminate, not finish: finish waits forever on a stream abandoned by a timeout.
    _transport.terminate().ignore();
  }

  void _release() {
    _idleSince = DateTime.now();
    (_idle[host] ??= []).add(this);
    _expiry = Timer(_keep, () {
      final idle = _idle[host];
      idle?.remove(this);
      if (idle != null && idle.isEmpty) _idle.remove(host);
      _close();
    });
  }

  /// Sends a GET, answered once its headers are in. The connection waits for its next request once the body has been
  /// read to the end, and is closed when it fails, is cancelled, or no headers come within [patience].
  Future<(int, Map<String, String>, Stream<List<int>>)> get(
    List<Header> headers,
  ) async {
    final answered = Completer<(int, Map<String, String>)>();
    final response = <String, String>{};
    late final StreamSubscription<StreamMessage> messages;
    late final StreamController<List<int>> body;
    void fail(Object error, StackTrace stack) {
      messages.cancel().ignore();
      _close();
      if (!answered.isCompleted) {
        answered.completeError(error, stack);
      } else {
        body
          ..addError(error, stack)
          ..close();
      }
    }

    void answer() {
      if (answered.isCompleted) return;
      answered.complete((
        int.tryParse(response[':status'] ?? '') ?? 0,
        response,
      ));
      messages.pause(); // until the body is listened to
    }

    body = StreamController(
      onListen: () => messages.resume(),
      onPause: () => messages.pause(),
      onResume: () => messages.resume(),
      onCancel: () {
        // Also called once the body has ended, when the connection is already waiting or in use again.
        if (body.isClosed) return;
        messages.cancel().ignore();
        _close();
      },
    );
    try {
      messages = _transport
          .makeRequest(headers, endStream: true)
          .incomingMessages
          .listen(
            (message) {
              switch (message) {
                case HeadersStreamMessage(:final headers):
                  for (final h in headers) {
                    response[utf8.decode(h.name)] = utf8.decode(h.value);
                  }
                  // An early hint (1xx) comes before the answer.
                  if (response[':status']?.startsWith('1') != true) answer();
                case DataStreamMessage(:final bytes):
                  body.add(bytes);
              }
            },
            onError: fail,
            onDone: () {
              answer();
              body.close();
              _release();
            },
          );
    } catch (_) {
      _close();
      rethrow;
    }
    final (status, fields) = await answered.future.timeout(
      patience,
      onTimeout: () {
        messages.cancel().ignore();
        _close();
        throw TimeoutException(null, patience);
      },
    );
    return (status, fields, body.stream);
  }
}
