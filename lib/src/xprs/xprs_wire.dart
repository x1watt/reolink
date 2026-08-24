/// Builds XPRS wire packets for the doorbell → LAN bridge.
///
/// The wire format (XPRS.md §4, enforced by the station in
/// `xprs-esp32/common/xprs_api/xapi_send.c:109-120`) is space-separated
/// `key:value` tokens with three hard rules:
///
/// - `t:` must be the first token.
/// - `m:` must be the last token; its value runs to end-of-packet, so it is the
///   only value allowed to contain spaces or colons.
/// - the whole wire is at most 250 bytes.
///
/// `f:` (sender callsign) is required. `ts:` is UTC `YYYY-MM-DD_hh:mm:ss`.
/// `scope:local` keeps the packet on the LAN (off LoRa/Reticulum) and lands it
/// in the chat page's default Local room.
///
/// Signing is deliberately not implemented: the station accepts unsigned
/// packets (they render with an "unsigned" badge). Adding a Schnorr signature
/// would mean an `sig:` token spliced immediately before ` m:` plus a one-off
/// `t:identity` announce; left as a later enhancement.
class XprsWire {
  /// Hard ceiling from `xprs.h` (`XPRS_MAX_WIRE`).
  static const int maxBytes = 250;

  /// UTC timestamp in the exact shape the station and chat page use.
  static String timestamp(DateTime when) {
    final u = when.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${u.year.toString().padLeft(4, '0')}-${two(u.month)}-${two(u.day)}'
        '_${two(u.hour)}:${two(u.minute)}:${two(u.second)}';
  }

  /// Builds a wire packet, guaranteeing every rule the station checks.
  ///
  /// The message body is sanitised (control characters and stray spaces are the
  /// caller's to keep, but control chars are replaced) and, if the assembled
  /// wire would exceed [maxBytes], the body — and only the body — is truncated
  /// so nothing structural is lost.
  static String build({
    required String from,
    required String message,
    String type = 'message',
    bool scopeLocal = true,
    String? to,
    DateTime? at,
  }) {
    final when = at ?? DateTime.now();
    // Fixed-position fields, in order. `m:` is appended last, separately.
    final head = <String>[
      't:$type',
      'f:${_token(from)}',
      if (to != null && to.isNotEmpty) 'd:${_token(to)}',
      'ts:${timestamp(when)}',
      if (scopeLocal) 'scope:local',
    ].join(' ');

    final body = _sanitiseBody(message);
    final prefix = '$head m:';
    // Budget for the body is whatever is left under the 250-byte cap, measured
    // in bytes because the limit is bytes, not characters.
    final budget = maxBytes - _byteLen(prefix);
    final trimmed = budget <= 0 ? '' : _truncateToBytes(body, budget);
    return '$prefix$trimmed';
  }

  /// A value for any field except `m:`: no spaces (they would start a new
  /// token), no control characters. Spaces collapse to nothing so a callsign or
  /// recipient stays a single token.
  static String _token(String value) =>
      value.replaceAll(RegExp(r'[\x00-\x20]'), '');

  /// The `m:` body may contain spaces and colons, but control characters would
  /// corrupt the single-line wire, so they become spaces.
  static String _sanitiseBody(String value) =>
      value.replaceAll(RegExp(r'[\x00-\x1f]'), ' ');

  static int _byteLen(String s) {
    var n = 0;
    for (final r in s.runes) {
      n += r <= 0x7f
          ? 1
          : r <= 0x7ff
          ? 2
          : r <= 0xffff
          ? 3
          : 4;
    }
    return n;
  }

  /// Truncates [s] so its UTF-8 encoding fits in [maxBytes], never splitting a
  /// multi-byte rune.
  static String _truncateToBytes(String s, int maxBytes) {
    if (_byteLen(s) <= maxBytes) return s;
    final buf = StringBuffer();
    var used = 0;
    for (final r in s.runes) {
      final w = r <= 0x7f
          ? 1
          : r <= 0x7ff
          ? 2
          : r <= 0xffff
          ? 3
          : 4;
      if (used + w > maxBytes) break;
      buf.writeCharCode(r);
      used += w;
    }
    return buf.toString();
  }
}
