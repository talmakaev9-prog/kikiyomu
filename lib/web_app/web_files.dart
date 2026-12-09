import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

/// Bytes of a file served next to the app (relative to /app/), or null.
Future<Uint8List?> fetchBytes(String url) async {
  try {
    final r = await web.window.fetch(url.toJS).toDart;
    if (!r.ok) return null;
    return (await r.arrayBuffer().toDart).toDart.asUint8List();
  } catch (_) {
    return null;
  }
}

/// A blob: URL for bytes, so a same-origin iframe can fetch them.
String objectUrl(Uint8List bytes) =>
    web.URL.createObjectURL(web.Blob(<JSAny>[bytes.toJS].toJS, web.BlobPropertyBag(type: 'application/octet-stream')));

void revokeObjectUrl(String url) => web.URL.revokeObjectURL(url);
