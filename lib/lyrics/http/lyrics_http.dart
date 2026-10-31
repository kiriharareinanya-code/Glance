/// 歌词模块的 HTTP 层：所有 Provider 的请求都从这里走（见 web/base_api.dart），
/// 不直接摸 package:http——换一个 [LyricsHttpClient] 实现就能整体切代理，
/// 各 Provider 不用动（见 web/proxy.dart）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

class LyricsHttpResponse {
  const LyricsHttpResponse({
    required this.statusCode,
    required this.body,
    this.contentType,
    this.contentLength,
  });

  final int statusCode;
  final String body;

  /// `Content-Type` 原始头（可能带 `; charset=...`，由调用方自行取 media type）。
  ///
  /// PORT NOTE: 上游对应 `HttpContentHeaders.ContentType`（例如 Apple Music
  /// `ShouldRefreshAccessToken` 需要比较 `MediaType == application/octet-stream`）。
  final String? contentType;

  /// `Content-Length` 头；服务端没给时为 null（上游 `GetValueOrDefault() == 0`）。
  final int? contentLength;

  bool get ok => statusCode >= 200 && statusCode < 300;

  @override
  String toString() => 'LyricsHttpResponse($statusCode, ${body.length}B)';
}

class LyricsHttpException implements Exception {
  const LyricsHttpException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => statusCode == null
      ? 'LyricsHttpException: $message'
      : 'LyricsHttpException($statusCode): $message';
}

abstract class LyricsHttpClient {
  ///
  Future<LyricsHttpResponse> send({
    required String method,
    required Uri url,
    Map<String, String>? headers,
    String? body,
    Duration timeout = const Duration(seconds: 15),
  });
}

/// package:http 的默认实现：直连，可选配代理与代理凭据（Proxy.setProxy 用）。
class DirectLyricsHttpClient implements LyricsHttpClient {
  DirectLyricsHttpClient({
    http.Client? client,
    String? proxyHost,
    int? proxyPort,
    String? proxyUsername,
    String? proxyPassword,
  }) : _client = client ??
            _buildClient(proxyHost, proxyPort, proxyUsername, proxyPassword);

  final http.Client _client;

  static http.Client _buildClient(
      String? proxyHost, int? proxyPort, String? username, String? password) {
    if (proxyHost == null || proxyHost.isEmpty || proxyPort == null) {
      return http.Client();
    }
    final io = HttpClient();
    io.findProxy = (uri) => 'PROXY $proxyHost:$proxyPort';
    if (username != null && username.isNotEmpty) {
      io.authenticateProxy = (host, port, scheme, realm) {
        io.addProxyCredentials(host, port, realm ?? '',
            HttpClientBasicCredentials(username, password ?? ''));
        return Future.value(true);
      };
    }
    return IOClient(io);
  }

  static DirectLyricsHttpClient withProxy(String host, int port,
          {String? username, String? password}) =>
      DirectLyricsHttpClient(
          proxyHost: host,
          proxyPort: port,
          proxyUsername: username,
          proxyPassword: password);

  @override
  Future<LyricsHttpResponse> send({
    required String method,
    required Uri url,
    Map<String, String>? headers,
    String? body,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final request = http.Request(method.toUpperCase(), url);
    if (headers != null) {
      headers.forEach((k, v) => request.headers[k] = v);
    }
    if (body != null) {
      request.bodyBytes = utf8.encode(body);
    }

    final streamed = await _client.send(request).timeout(timeout);
    // 上面的 timeout 罩到 send 返回（响应头到齐）为止；body 是流式读的，
    // 对端把 body 吊住时那里已经交卷。这里再兜一层，最坏两段各 timeout。
    final res = await http.Response.fromStream(streamed).timeout(timeout);
    return LyricsHttpResponse(
      statusCode: res.statusCode,
      body: utf8.decode(res.bodyBytes, allowMalformed: true),
      contentType: res.headers['content-type'],
      contentLength: int.tryParse(res.headers['content-length'] ?? ''),
    );
  }
}
