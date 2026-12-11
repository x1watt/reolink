import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app_controller.dart';
import '../config/settings.dart';
import '../reolink/event_poller.dart';

/// A small local HTTP control/inspection API for the running app.
///
/// It exists so the app can be driven and inspected without a GUI or
/// screenshots: query connection state, read the activity log, fire a test
/// ring or XPRS broadcast, open or close the live view, force a reconnect.
///
/// Bound to loopback by default. Enable with `--debug-api` (port 8787) or
/// `--debug-api=<port>`; bind on all interfaces with `--debug-api-public`
/// (use only on a trusted LAN — every endpoint is unauthenticated).
class DebugServer {
  DebugServer({
    required this.controller,
    required this.settings,
    this.onOpenLive,
    this.onCloseLive,
    this.onHide,
    this.liveStatus,
    this.onReopenLive,
    this.port = 8787,
    this.public = false,
  });

  final AppController controller;
  final Settings settings;

  /// Opens the live view; the optional headline mirrors a ring banner.
  final void Function({String? headline})? onOpenLive;

  /// Pops the live view if it is open.
  final void Function()? onCloseLive;

  /// Hides the window the way the close button does (for testing raises).
  final void Function()? onHide;

  /// Health of the live stream, so a soak test can assert on it without
  /// looking at the screen.
  final Map<String, dynamic> Function()? liveStatus;

  /// Forces the open live view to re-negotiate its stream.
  final void Function()? onReopenLive;

  final int port;
  final bool public;

  HttpServer? _server;

  Future<void> start() async {
    if (_server != null) return;
    final address = public
        ? InternetAddress.anyIPv4
        : InternetAddress.loopbackIPv4;
    final server = await HttpServer.bind(address, port, shared: true);
    _server = server;
    // ignore: avoid_print
    print('debug API on http://${address.address}:$port');
    unawaited(_serve(server));
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _serve(HttpServer server) async {
    await for (final req in server) {
      try {
        await _handle(req);
      } catch (e) {
        _json(req, {'ok': false, 'error': '$e'}, status: 500);
      }
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;

    // Simple router. GET is inspection, POST is action.
    switch ('$method $path') {
      case 'GET /health':
        return _json(req, {'ok': true});

      case 'GET /status':
        return _json(req, _status());

      case 'GET /log':
        final n = int.tryParse(req.uri.queryParameters['n'] ?? '') ?? 50;
        return _json(req, {
          'ok': true,
          'log': controller.log
              .take(n)
              .map((l) => {'at': l.at.toIso8601String(), 'text': l.text})
              .toList(),
        });

      case 'GET /events':
        return _json(req, {'ok': true, 'events': _events()});

      case 'GET /captures':
        return _json(req, {
          'ok': true,
          'captures': controller.captures
              .map(
                (c) => {
                  'at': c.at.toIso8601String(),
                  'trigger': c.trigger,
                  'snapshot': c.snapshotPath,
                  'clip': c.clipPath,
                },
              )
              .toList(),
        });

      case 'POST /mute':
        final hours = int.tryParse(req.uri.queryParameters['hours'] ?? '') ?? 6;
        await controller.muteFor(Duration(hours: hours));
        return _json(req, {'ok': true, 'did': 'mute ${hours}h'});

      case 'POST /unmute':
        await controller.unmute();
        return _json(req, {'ok': true, 'did': 'unmute'});

      case 'POST /seen':
        controller.markSeen();
        return _json(req, {'ok': true, 'did': 'markSeen'});

      case 'POST /ring':
        await controller.simulateRing();
        return _json(req, {'ok': true, 'did': 'simulateRing'});

      case 'POST /trigger':
        final name = req.uri.queryParameters['type'] ?? 'motion';
        final t = DoorbellTrigger.values.firstWhere(
          (e) => e.name == name,
          orElse: () => DoorbellTrigger.motion,
        );
        await controller.simulateTrigger(t);
        return _json(req, {'ok': true, 'did': 'trigger ${t.name}'});

      case 'GET /faces':
        return _json(req, {
          'ok': true,
          'summary': await controller.faceStore.summary(),
          'people': await controller.faceStore.peopleDetail(),
        });

      case 'POST /faces/tag':
        final person = req.uri.queryParameters['person'];
        if (person == null || person.isEmpty) {
          return _json(req, {
            'ok': false,
            'error': 'person query param required',
          }, status: 400);
        }
        final add = req.uri.queryParameters['add'];
        final remove = req.uri.queryParameters['remove'];
        if (add != null && add.isNotEmpty) {
          await controller.faceStore.addTag(person, add);
        }
        if (remove != null && remove.isNotEmpty) {
          await controller.faceStore.removeTag(person, remove);
        }
        return _json(req, {
          'ok': true,
          'tags': controller.faceStore.tagsFor(person),
        });

      case 'POST /faces/discard':
        final p = req.uri.queryParameters['path'];
        if (p == null || p.isEmpty) {
          return _json(req, {
            'ok': false,
            'error': 'path query param required',
          }, status: 400);
        }
        final trashed = await controller.faceStore.discardCrop(p);
        return _json(req, {'ok': true, 'trashed': trashed});

      case 'POST /faces/reindex':
        final n = await controller.faceStore.reindex();
        return _json(req, {'ok': true, 'did': 'reindex', 'count': n});

      case 'POST /faces/analyze':
        final p = req.uri.queryParameters['path'];
        if (p == null || p.isEmpty) {
          return _json(req, {
            'ok': false,
            'error': 'path query param required',
          }, status: 400);
        }
        return _json(req, await controller.analyzeImageFile(p));

      case 'POST /xprs/test':
        final ok = await controller.sendXprsTest();
        return _json(req, {'ok': ok, 'did': 'xprs broadcast'});

      case 'POST /reconnect':
        final config = controller.config;
        if (config == null) {
          return _json(req, {'ok': false, 'error': 'no config'}, status: 400);
        }
        unawaited(controller.connect(config));
        return _json(req, {'ok': true, 'did': 'reconnect'});

      case 'POST /live/open':
        onOpenLive?.call(headline: 'Debug: live view');
        return _json(req, {'ok': onOpenLive != null, 'did': 'open live'});

      case 'POST /live/close':
        onCloseLive?.call();
        return _json(req, {'ok': onCloseLive != null, 'did': 'close live'});

      case 'POST /window/hide':
        onHide?.call();
        return _json(req, {'ok': onHide != null, 'did': 'hide window'});

      case 'GET /live':
        final status = liveStatus?.call();
        return _json(req, {'ok': status != null, 'live': status ?? {}});

      case 'POST /live/reopen':
        onReopenLive?.call();
        return _json(req, {'ok': onReopenLive != null, 'did': 'reopen live'});

      default:
        return _json(req, {
          'ok': false,
          'error': 'no route for $method $path',
          'routes': const [
            'GET /health',
            'GET /status',
            'GET /log?n=',
            'GET /events',
            'GET /captures',
            'GET /faces',
            'POST /faces/reindex',
            'POST /faces/analyze?path=<jpg>',
            'POST /faces/tag?person=<name>&add=<tag>&remove=<tag>',
            'POST /faces/discard?path=<jpg>',
            'POST /ring',
            'POST /trigger?type=motion|person|visitor',
            'POST /seen',
            'POST /mute?hours=6',
            'POST /unmute',
            'POST /xprs/test',
            'POST /reconnect',
            'POST /live/open',
            'POST /live/close',
            'GET /live',
            'POST /live/reopen',
            'POST /window/hide',
          ],
        }, status: 404);
    }
  }

  Map<String, dynamic> _status() {
    final c = controller.config;
    final info = controller.deviceInfo;
    return {
      'ok': true,
      'status': controller.status.name,
      'statusMessage': controller.statusMessage,
      'searchProgress': controller.searchProgress,
      'lastPoll': controller.lastPoll?.toIso8601String(),
      'configured': controller.isConfigured,
      'device': c == null
          ? null
          : {
              'host': c.host,
              'rtspPort': c.rtspPort,
              'name': info?.name,
              'model': info?.model,
              'firmware': info?.firmware,
              'serial': info?.serial,
              'isDoorbell': info?.isDoorbell,
            },
      'events': _events(),
      'xprs': {
        'enabled': settings.xprsEnabled,
        'callsign': settings.xprsCallsign,
        'scopeLocal': settings.xprsScopeLocal,
      },
      'captures': controller.captures.length,
      'unread': controller.unread,
      'popupRequests': controller.popupRequests,
      'muted': controller.isMuted,
      'muteRemainingSec': controller.muteRemaining?.inSeconds,
    };
  }

  Map<String, dynamic>? _events() {
    final snap = controller.lastSnapshot;
    if (snap == null) return null;
    final out = <String, dynamic>{
      'visitor': snap.visitor.active,
      'motion': snap.motion.active,
    };
    for (final t in DoorbellTrigger.values) {
      final key = t.aiKey;
      if (key == null) continue;
      final s = snap.aiFor(key);
      if (s.supported) out['ai.$key'] = s.active;
    }
    return out;
  }

  void _json(HttpRequest req, Object body, {int status = 200}) {
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..headers.add('Access-Control-Allow-Origin', '*')
      ..write(const JsonEncoder.withIndent('  ').convert(body));
    req.response.close();
  }
}
