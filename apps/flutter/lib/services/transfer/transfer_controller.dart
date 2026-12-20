import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../platform_x.dart';
import 'transfer_intake.dart';
import 'transfer_models.dart';
import 'transfer_service.dart';
import 'transfer_storage.dart';

/// Application-scoped owner. No sockets until an explicit receive/send/inbox action.
class TransferController extends ChangeNotifier with WidgetsBindingObserver {
  TransferController({
    TransferService Function()? serviceFactory,
    Future<Directory> Function()? supportDirectory,
    Future<void> Function(bool acquire)? multicastLock,
    bool observeLifecycle = true,
  }) : _factory = serviceFactory ?? TransferService.new,
       _support = supportDirectory ?? getApplicationSupportDirectory,
       _multicastLock =
           multicastLock ??
           (Platform.isAndroid ? _platformMulticastLock : null) {
    if (observeLifecycle) WidgetsBinding.instance.addObserver(this);
    _observing = observeLifecycle;
  }
  static final instance = TransferController();
  final TransferService Function() _factory;
  final Future<Directory> Function() _support;
  final Future<void> Function(bool acquire)? _multicastLock;
  Future<void> _multicastTail = Future<void>.value();
  bool _observing = false;
  TransferService? _service;
  Future<void>? _startup, _stopTask;
  int _stopGeneration = 0;
  Future<void>? _refreshTask, _inboxTask, _discoveryTask;
  int _discoveryRevision = 0;
  final Set<Future<dynamic>> _reads = {};
  Timer? _timer;
  Object? _polling;
  bool receiving = false, starting = false, stopping = false;
  bool discovering = false;
  String? discoveryError;
  final List<Map<String, dynamic>> peers = [];

  /// Peers found by [scanSubnet]; kept across multicast updates.
  final Map<String, Map<String, dynamic>> _scanned = {};
  bool scanning = false;
  Future<void>? _scanTask;
  DateTime _receivingSince = DateTime.fromMillisecondsSinceEpoch(0);
  bool _autoScanned = false;
  final Map<String, String> interfaces = {};
  String? discoveryInterface;
  DateTime _lastDiscoveryPoll = DateTime.fromMillisecondsSinceEpoch(0);
  static const _multicast = MethodChannel('xdremux/transfer-discovery');
  static const _traits = MethodChannel('xdremux/platform-traits');
  static const _keepAwakeChannel = MethodChannel('xdremux/keep-awake');
  bool _awake = false;

  /// Phones stop reception when they sleep or leave the foreground, so keep
  /// the screen on while any transfer is still moving.
  void _syncKeepAwake() {
    if (!Platform.isAndroid && !Platform.isIOS) return;
    final active =
        receiving &&
        transfers.values.any(
          (t) => const [
            'preparing',
            'accepted',
            'transferring',
          ].contains(t['phase']),
        );
    if (active == _awake) return;
    _awake = active;
    unawaited(
      (Platform.isIOS
              ? _traits.invokeMethod<void>('setKeepAwake', active)
              : _keepAwakeChannel.invokeMethod<void>('set', active))
          .catchError((_) {}),
    );
  }

  @override
  void notifyListeners() {
    _syncKeepAwake();
    super.notifyListeners();
  }

  static Future<String>? _modelName;
  static const _aliasKey = 'transfer.alias.v1';

  /// Name other devices see: the user's own name if set, otherwise the
  /// model ([modelName]).
  static Future<String> deviceName() async {
    final custom = (await SharedPreferences.getInstance()).getString(_aliasKey);
    return custom == null || custom.isEmpty ? modelName() : custom;
  }

  /// Saves a custom name (trimmed, at most 64 characters, no control
  /// characters); null or blank restores the model name. Takes effect the
  /// next time reception starts.
  static Future<void> setDeviceName(String? name) async {
    final prefs = await SharedPreferences.getInstance();
    final clean = _cleanName(name);
    if (clean == null) {
      await prefs.remove(_aliasKey);
    } else {
      await prefs.setString(_aliasKey, clean);
    }
  }

  static String? _cleanName(String? name) {
    final clean = name?.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();
    if (clean == null || clean.isEmpty) return null;
    return clean.length > 64 ? clean.substring(0, 64) : clean;
  }

  /// The model on phones ("OPPO Find X8 Ultra", "iPhone 16e"), the computer
  /// name on desktops.
  static Future<String> modelName() => _modelName ??= () async {
    String? name;
    try {
      if (Platform.isAndroid) {
        name = await _multicast.invokeMethod<String>('modelName');
      } else if (Platform.isIOS) {
        name = await _traits.invokeMethod<String>('getModelName');
      } else if (PlatformX.isOhos) {
        name = await const MethodChannel(
          'xdremux/device',
        ).invokeMethod<String>('modelName');
      } else if (Platform.isWindows) {
        name = Platform.environment['COMPUTERNAME'];
      } else {
        name = Platform.localHostname
            .replaceFirst(RegExp(r'\.local$'), '')
            .replaceAll('-', ' ');
      }
    } catch (_) {}
    return _cleanName(name) ?? 'XDRemux';
  }();
  String? error;
  Map<String, dynamic>? ready;
  final Map<String, Map<String, dynamic>> transfers = {};
  final Map<String, List<Map<String, dynamic>>> files = {};
  final Map<String, Map<String, dynamic>> inbox = {};
  final Set<String> trusted = {}, _confirmed = {};
  List<String> addresses = [];
  bool moreInbox = false;
  String? _receiptCursor;
  int _receiptPages = 1;
  final Map<String, Map<String, dynamic>> _newReceipts = {};
  // Native receipt IDs are never reused. Remember confirmed removals for this
  // runtime so older pages/queued commits cannot put deleted files back in UI.
  final Set<String> _removedReceipts = {};
  bool get running => _service != null && ready != null;
  bool get busy => starting || stopping;
  TransferService get service {
    if (_service == null || stopping) throw const TransferException('closed');
    return _service!;
  }

  static String code(Object e) => e is TransferException ? e.code : 'io';

  bool _ownsRuntime(TransferService native, int generation) =>
      !stopping && generation == _stopGeneration && identical(_service, native);

  bool _ownsDiscovery(TransferService native, int generation, int revision) =>
      _ownsRuntime(native, generation) && revision == _discoveryRevision;

  static Future<void> _platformMulticastLock(bool acquire) async {
    if (Platform.isAndroid) {
      await _multicast.invokeMethod<void>(acquire ? 'acquire' : 'release');
    }
  }

  Future<void> _setMulticast(bool acquire, {bool Function()? isCurrent}) {
    final lock = _multicastLock;
    if (lock == null) return Future<void>.value();
    // Stop's release must follow every earlier acquire, including a delayed
    // platform reply. A failed operation must not poison subsequent cleanup.
    final task = _multicastTail.then((_) async {
      if (isCurrent != null && !isCurrent()) return;
      await lock(acquire);
    });
    _multicastTail = task.then<void>(
      (_) {},
      onError: (Object e, StackTrace s) {},
    );
    return task;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (PlatformX.isMobile &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached)) {
      unawaited(stop());
    }
  }

  Future<void> enableReceiving({int port = 53319}) async {
    if (port < 1 || port > 65535) {
      throw const TransferException('invalid_input');
    }
    if (busy) throw const TransferException('busy');
    final cleanup = stop();
    final generation = _stopGeneration;
    await cleanup;
    _checkStartup(generation);
    await _start('${discoveryInterface ?? '0.0.0.0'}:$port', true);
    _checkStartup(generation);
    await discover();
  }

  Future<void> enumerateInterfaces() async {
    final next = <String, String>{};
    for (final network in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    )) {
      for (final ip in network.addresses) {
        if (!ip.isLoopback && !ip.isMulticast && ip.address != '0.0.0.0') {
          next[ip.address] = network.name;
        }
      }
    }
    interfaces
      ..clear()
      ..addAll(next);
    addresses = discoveryInterface == null
        ? next.keys.toList()
        : [discoveryInterface!];
    notifyListeners();
  }

  /// LocalSend's fallback when multicast finds nothing: try every /24
  /// neighbour of this device's IPv4 addresses on the LocalSend ports, then
  /// identify the ones that answer. Results merge into [peers].
  Future<void> scanSubnet() =>
      _scanTask ??= _scanNow().whenComplete(() => _scanTask = null);

  Future<void> _scanNow() async {
    if (!receiving || stopping) return;
    final generation = _stopGeneration;
    bool current() => generation == _stopGeneration && receiving && !stopping;
    final own = [
      for (final a in addresses)
        if (InternetAddress.tryParse(a)?.type == InternetAddressType.IPv4) a,
    ];
    final targets = <(String, int)>[
      for (final prefix in {
        for (final a in own) a.substring(0, a.lastIndexOf('.')),
      })
        for (var i = 1; i < 255; i++)
          if (!own.contains('$prefix.$i'))
            for (final port in const [53319, 53317]) ('$prefix.$i', port),
    ];
    if (targets.isEmpty) return;
    scanning = true;
    notifyListeners();
    try {
      final open = <(String, int)>[];
      for (var i = 0; i < targets.length; i += 128) {
        await Future.wait([
          for (final target in targets.skip(i).take(128))
            Socket.connect(
                  target.$1,
                  target.$2,
                  timeout: const Duration(milliseconds: 600),
                )
                .then((socket) {
                  socket.destroy();
                  open.add(target);
                })
                .catchError((_) {}),
        ]);
        if (!current()) return;
      }
      final self = (ready?['fingerprint'] as String?)?.toUpperCase();
      for (final (host, port) in open) {
        try {
          final peer = await probe(host, port);
          if (!current()) return;
          final fp = (peer['fingerprint'] as String?)?.toUpperCase();
          if (fp == null || fp == self) continue;
          _scanned[fp] = {
            ...peer,
            'alias': peer['alias'] ?? host,
            'address': '$host:$port',
          };
        } catch (_) {
          // Not a LocalSend peer, or it declined; skip it.
        }
      }
      _mergeScanned();
    } finally {
      if (generation == _stopGeneration) {
        scanning = false;
        notifyListeners();
      }
    }
  }

  void _mergeScanned() {
    for (final peer in _scanned.values) {
      final fp = (peer['fingerprint'] as String).toUpperCase();
      if (!peers.any(
        (p) => (p['fingerprint'] as String?)?.toUpperCase() == fp,
      )) {
        peers.add(peer);
      }
    }
  }

  Future<void> discover() {
    if (!receiving || stopping) {
      return Future<void>.error(const TransferException('closed'));
    }
    if (_discoveryTask != null) return _discoveryTask!;
    final native = service;
    final generation = _stopGeneration;
    final revision = ++_discoveryRevision;
    late final Future<void> task;
    task = _discoverNow(native, generation, revision).whenComplete(() {
      if (identical(_discoveryTask, task)) _discoveryTask = null;
    });
    return _discoveryTask = task;
  }

  Future<void> _discoverNow(
    TransferService native,
    int generation,
    int revision,
  ) async {
    discoveryError = null;
    try {
      await _setMulticast(
        true,
        isCurrent: () => _ownsDiscovery(native, generation, revision),
      );
      if (!_ownsDiscovery(native, generation, revision)) return;
      final result = await native.command({
        'command': 'discovery_start',
        'interface': discoveryInterface,
      });
      if (!_ownsDiscovery(native, generation, revision)) return;
      await _discoveryState(result as Map, native, generation, revision);
    } catch (e) {
      if (!_ownsDiscovery(native, generation, revision)) return;
      discoveryError = code(e);
      discovering = false;
      peers.clear();
      try {
        await _setMulticast(
          false,
          isCurrent: () => _ownsDiscovery(native, generation, revision),
        );
      } catch (_) {}
    }
    if (_ownsDiscovery(native, generation, revision)) notifyListeners();
  }

  Future<void> _discoveryState(
    Map result,
    TransferService native,
    int generation,
    int revision,
  ) async {
    if (!_ownsDiscovery(native, generation, revision)) return;
    discovering = result['enabled'] == true;
    discoveryError = result['error'] as String?;
    peers
      ..clear()
      ..addAll(
        (discovering ? result['peers'] as List : const []).map(
          (p) => Map<String, dynamic>.from(p as Map),
        ),
      );
    _mergeScanned();
    if (!discovering) {
      try {
        await _setMulticast(
          false,
          isCurrent: () => _ownsDiscovery(native, generation, revision),
        );
      } catch (_) {}
    }
  }

  Future<void> ensureLocal() async {
    if (stopping) throw const TransferException('closed');
    if (running) return;
    final generation = _stopGeneration;
    await (_startup ?? _start('127.0.0.1:0', false));
    _checkStartup(generation);
  }

  void _checkStartup(int generation) {
    if (stopping || generation != _stopGeneration) {
      throw const TransferException('closed');
    }
  }

  Future<void> _start(String bind, bool receive) =>
      _startup ??= _startNow(bind, receive).whenComplete(() => _startup = null);
  Future<void> _startNow(String bind, bool receive) async {
    final generation = _stopGeneration;
    starting = true;
    error = null;
    notifyListeners();
    final native = _factory();
    try {
      final dir = await _support();
      _checkStartup(generation);
      final available = await native.start(
        supportRoot: dir.path,
        bind: bind,
        alias: await deviceName(),
      );
      _checkStartup(generation);
      if (!available.available) {
        throw TransferException(available.reason ?? 'closed');
      }
      _service = native;
      _lastDiscoveryPoll = DateTime.fromMillisecondsSinceEpoch(0);
      ready = native.ready;
      receiving = receive;
      _receivingSince = DateTime.now();
      _autoScanned = false;
      trusted.addAll(
        (await SharedPreferences.getInstance()).getStringList(
              'transfer.trusted.v1',
            ) ??
            [],
      );
      await enumerateInterfaces();
      _checkStartup(generation);
      await refresh();
      _checkStartup(generation);
      _timer = Timer.periodic(
        const Duration(milliseconds: 250),
        (_) => unawaited(poll()),
      );
    } catch (e) {
      error = code(e);
      await native.dispose();
      _service = null;
      ready = null;
      receiving = false;
      throw TransferException(error!);
    } finally {
      starting = false;
      notifyListeners();
    }
  }

  Future<Map<String, dynamic>> probe(String host, int port) async {
    final ip = InternetAddress.tryParse(host.trim());
    if (ip == null || port < 1 || port > 65535) {
      throw const TransferException('invalid_input');
    }
    await ensureLocal();
    final address = ip.type == InternetAddressType.IPv6
        ? '[${ip.address}]:$port'
        : '${ip.address}:$port';
    return Map<String, dynamic>.from(
      await service.command({'command': 'probe', 'address': address}) as Map,
    );
  }

  Future<void> confirmPeer(
    Map<String, dynamic> peer, {
    required bool remember,
  }) async {
    final value = peer['fingerprint'];
    if (value is! String) throw const TransferException('identity_mismatch');
    final fp = value.toUpperCase();
    if (!RegExp(r'^[0-9A-F]{64}$').hasMatch(fp)) {
      throw const TransferException('identity_mismatch');
    }
    _confirmed.add(fp);
    if (remember) {
      trusted.add(fp);
      if (trusted.length > 128) trusted.remove(trusted.first);
      await (await SharedPreferences.getInstance()).setStringList(
        'transfer.trusted.v1',
        trusted.toList(),
      );
    }
    notifyListeners();
  }

  bool isPeerConfirmed(Map<String, dynamic> peer) {
    final fingerprint = peer['fingerprint'];
    return fingerprint is String &&
        _confirmed.contains(fingerprint.toUpperCase());
  }

  void _requirePeerConfirmation(Map<String, dynamic> peer) {
    if (!isPeerConfirmed(peer)) {
      throw const TransferException('identity_mismatch');
    }
  }

  Future<void> forgetPeers() async {
    trusted.clear();
    _confirmed.clear();
    await (await SharedPreferences.getInstance()).remove('transfer.trusted.v1');
    notifyListeners();
  }

  Future<String> send(
    Map<String, dynamic> peer,
    List<String> paths, {
    String? pin,
  }) async {
    // The caller can change its selection while startup awaits disk/native I/O.
    // Keep this request fixed, and honor revocation before dispatching metadata.
    final selectedPeer = Map<String, dynamic>.unmodifiable(peer);
    final selectedPaths = List<String>.unmodifiable(paths);
    _requirePeerConfirmation(selectedPeer);
    await ensureLocal();
    _requirePeerConfirmation(selectedPeer);
    final parent = selectedPaths.isEmpty
        ? null
        : File(selectedPaths.first).parent.path;
    final compact =
        selectedPaths.length > 1 &&
        selectedPaths.every((p) => File(p).parent.path == parent);
    final request = <String, dynamic>{
      'command': 'send',
      'peer': selectedPeer,
      'paths': selectedPaths,
      'pin': pin,
    };
    if (compact) {
      request
        ..['command'] = 'send_batch'
        ..remove('paths')
        ..['directory'] = parent
        ..['names'] = selectedPaths
            .map((p) => File(p).uri.pathSegments.last)
            .toList();
    }
    if (utf8.encode(jsonEncode(request)).length > 64 * 1024) {
      throw const TransferException('batch_too_large');
    }
    final result = await service.command(request);
    return result['transfer_id'] as String;
  }

  Future<void> decide(String id, bool accept) async {
    if (accept && !receiving) throw const TransferException('closed');
    await service.command({
      'command': 'decide',
      'transfer_id': id,
      'accept': accept,
    });
    await refresh();
  }

  Future<String> retry(
    String id,
    Map<String, dynamic> peer, {
    String? pin,
  }) async {
    final selectedPeer = Map<String, dynamic>.unmodifiable(peer);
    _requirePeerConfirmation(selectedPeer);
    final result = await service.command({
      'command': 'retry_send',
      'transfer_id': id,
      'peer': selectedPeer,
      'pin': pin,
    });
    await refresh();
    return result['transfer_id'] as String;
  }

  Future<void> cancel(String id) async {
    final kind = transfers[id]?['direction'] == 'send'
        ? 'cancel_send'
        : 'cancel_receive';
    await service.command({'command': kind, 'transfer_id': id});
    await refresh();
  }

  Future<void> poll() async {
    final native = _service;
    if (_polling != null || native == null || !running || stopping) return;
    final generation = _stopGeneration;
    final token = Object();
    _polling = token;
    try {
      final page = await native.drainEvents();
      if (!_ownsRuntime(native, generation)) return;
      var dirty = page['resync'] == true;
      var ended = false;
      // Idle ticks (no events, no discovery poll) must not rebuild listeners.
      var changed = (page['events'] as List).isNotEmpty;
      for (final body in page['events'] as List) {
        if (body['kind'] == 'event') {
          final e = body['event'] as Map;
          if (e['kind'] == 'stopped') ended = true;
          if (e['kind'] == 'committed') {
            final receipt = Map<String, dynamic>.from(e['receipt'] as Map);
            final id = receipt['id'] as String;
            if (!_removedReceipts.contains(id)) {
              _newReceipts[id] = receipt;
              inbox[id] = receipt;
            }
          } else if (e['kind'] == 'receipt_deleted') {
            _removeReceipt(e['receipt_id'] as String);
          }
          if (e['kind'] == 'progress') {
            // A refreshed snapshot may already be newer than queued progress.
            // Terminal snapshots/ACKs win, and live progress cannot go backwards.
            if ([
              'completed',
              'failed',
            ].contains(transfers[e['transfer_id']]?['phase'])) {
              continue;
            }
            for (final file
                in files[e['transfer_id']] ?? <Map<String, dynamic>>[]) {
              if (file['id'] == e['file_id'] && file['phase'] == 'failed') {
                // A peer may retry a checksum failure in the same live session.
                // Only a fresh native snapshot can distinguish that from lag.
                dirty = true;
                continue;
              }
              if (file['id'] == e['file_id'] &&
                  !['sent', 'committed'].contains(file['phase'])) {
                final bytes = (e['bytes'] as int).clamp(0, file['size'] as int);
                if (bytes > (file['bytes'] as int)) file['bytes'] = bytes;
                file['phase'] = 'transferring';
              }
            }
          } else if (e['kind'] != 'stopped') {
            dirty = true;
          }
        } else if (body['kind'] == 'fatal' || body['kind'] == 'stopped') {
          ended = true;
        }
      }
      // Consume terminal events before issuing any query against that runtime.
      if (ended) {
        error = 'closed';
        await stop();
        return;
      }
      if (receiving &&
          _discoveryTask == null &&
          DateTime.now().difference(_lastDiscoveryPoll).inSeconds >= 1) {
        _lastDiscoveryPoll = DateTime.now();
        // Multicast is often blocked (and iOS needs Apple's multicast
        // entitlement), so after a few quiet seconds scan the subnet once.
        if (peers.isEmpty &&
            !_autoScanned &&
            DateTime.now().difference(_receivingSince).inSeconds >= 3) {
          _autoScanned = true;
          unawaited(scanSubnet().catchError((_) {}));
        }
        changed = true;
        final revision = _discoveryRevision;
        try {
          final state = await native.command({'command': 'discovery_status'});
          await _discoveryState(state as Map, native, generation, revision);
        } catch (e) {
          // A manual refresh supersedes older discovery status, but a dead
          // worker/runtime must still follow the normal explicit-restart path.
          if (_ownsDiscovery(native, generation, revision) ||
              ['closed', 'worker_stopped'].contains(code(e))) {
            rethrow;
          }
        }
        if (!_ownsRuntime(native, generation)) return;
      }
      if (dirty) {
        // A refresh already in flight (decide, cancel, retry) may have read its
        // snapshot before these events. Sharing it would consume the dirty
        // flag with stale state, so wait for it and query again.
        final running = _refreshTask;
        if (running != null) {
          await running.then<void>((_) {}, onError: (_) {});
          if (!_ownsRuntime(native, generation)) return;
        }
        await refresh();
        if (!_ownsRuntime(native, generation)) return;
        // UUID order is not commit order. Recover every page after overflow.
        if (page['resync'] == true) {
          while (moreInbox && _ownsRuntime(native, generation)) {
            await loadInbox();
          }
        }
      } else if (changed) {
        notifyListeners();
      }
    } catch (e) {
      if (_ownsRuntime(native, generation)) {
        error = code(e);
        if (error == 'closed' || error == 'worker_stopped') {
          error = 'closed';
          await stop();
        } else {
          notifyListeners();
        }
      }
    } finally {
      if (identical(_polling, token)) _polling = null;
    }
  }

  Future<void> refresh() {
    if (_refreshTask != null) return _refreshTask!;
    final native = service;
    final generation = _stopGeneration;
    late final Future<void> task;
    task = _refreshNow(native, generation).whenComplete(() {
      if (identical(_refreshTask, task)) _refreshTask = null;
    });
    return _refreshTask = task;
  }

  Future<void> _refreshNow(TransferService native, int generation) async {
    final nextTransfers = <String, Map<String, dynamic>>{};
    String? cursor;
    do {
      final page = await native.command({
        'command': 'snapshot',
        'after': cursor,
        'limit': 64,
      });
      for (final row in page['transfers'] as List) {
        nextTransfers[row['id'] as String] = Map<String, dynamic>.from(
          row as Map,
        );
      }
      cursor = page['next'] as String?;
    } while (cursor != null);
    final nextFiles = <String, List<Map<String, dynamic>>>{};
    for (final id in nextTransfers.keys) {
      try {
        final rows = <Map<String, dynamic>>[];
        String? fileCursor;
        do {
          final page = await native.command({
            'command': 'transfer',
            'transfer_id': id,
            'after': fileCursor,
            'limit': 64,
          });
          rows.addAll(
            (page['files'] as List).map(
              (f) => Map<String, dynamic>.from(f as Map),
            ),
          );
          fileCursor = page['next'] as String?;
          if (rows.length > 1024) {
            throw const TransferException('invalid_input');
          }
        } while (fileCursor != null);
        nextFiles[id] = rows;
      } on TransferException catch (e) {
        if (e.code != 'invalid_input') rethrow;
      }
    }
    if (!_ownsRuntime(native, generation)) return;
    transfers
      ..clear()
      ..addAll(nextTransfers);
    files
      ..clear()
      ..addAll(nextFiles);
    await loadInbox(reset: true);
    if (_ownsRuntime(native, generation)) notifyListeners();
  }

  Future<void> loadInbox({bool reset = false}) async {
    final native = service;
    final generation = _stopGeneration;
    while (_inboxTask != null) {
      await _inboxTask;
      if (!_ownsRuntime(native, generation)) return;
    }
    final task = _loadInbox(native, generation, reset: reset);
    _inboxTask = task;
    try {
      await task;
    } finally {
      if (identical(_inboxTask, task)) _inboxTask = null;
    }
  }

  Future<String> loadAllInbox() async {
    await ensureLocal();
    final native = service;
    final generation = _stopGeneration;
    while (moreInbox && _ownsRuntime(native, generation)) {
      await loadInbox();
    }
    if (!_ownsRuntime(native, generation)) {
      throw const TransferException('closed');
    }
    return native.ready!['core_instance_id'] as String;
  }

  Future<void> _loadInbox(
    TransferService native,
    int generation, {
    required bool reset,
  }) async {
    final rows = <String, Map<String, dynamic>>{};
    String? cursor = reset ? null : _receiptCursor;
    var more = false;
    var readPages = 0;
    do {
      final page =
          await native.command({
                'command': 'receipts',
                'after': cursor,
                'limit': 64,
              })
              as List;
      for (final row in page) {
        rows[row['id'] as String] = Map<String, dynamic>.from(row as Map);
      }
      cursor = page.isEmpty ? cursor : page.last['id'] as String;
      more = page.length == 64;
      readPages++;
    } while (reset && more && readPages < _receiptPages);
    if (!_ownsRuntime(native, generation)) return;
    rows.removeWhere((id, _) => _removedReceipts.contains(id));
    if (reset) inbox.clear();
    inbox.addAll(rows);
    // New commits may sort before/after the loaded window; keep them visible.
    inbox.addAll(_newReceipts);
    _receiptCursor = cursor;
    moreInbox = more;
    _receiptPages = reset ? readPages : _receiptPages + readPages;
    notifyListeners();
  }

  Future<TransferIntakeAck> importReceipt(
    String id, {
    String? runtimeId,
  }) async {
    if (runtimeId == null) {
      await ensureLocal();
    } else if (ready?['core_instance_id'] != runtimeId || stopping) {
      throw const TransferException('closed');
    }
    return _hold(() => TransferIntake(service).importReceipt(id));
  }

  Future<void> deleteReceipt(String id) async {
    await ensureLocal();
    final native = service;
    final generation = _stopGeneration;
    await native.command({'command': 'delete_receipt', 'receipt_id': id});
    if (!_ownsRuntime(native, generation)) return;
    _removeReceipt(id);
    notifyListeners();
  }

  Future<TransferStorageSnapshot> inspectStorage() async {
    await ensureLocal();
    final native = service, generation = _stopGeneration;
    final support = await _support();
    if (!_ownsRuntime(native, generation)) {
      throw const TransferException('closed');
    }
    final result = await _hold(
      () => TransferStorage(support.path, native).preview(),
    );
    if (!_ownsRuntime(native, generation)) {
      throw const TransferException('closed');
    }
    return result;
  }

  Future<TransferStorageCleanup> cleanStorage(
    TransferStorageSnapshot plan,
    Set<String> ids,
  ) async {
    await ensureLocal();
    final native = service, generation = _stopGeneration;
    final support = await _support();
    if (!_ownsRuntime(native, generation)) {
      throw const TransferException('closed');
    }
    final result = await _hold(
      () => TransferStorage(support.path, native).clean(plan, ids),
    );
    if (!_ownsRuntime(native, generation)) {
      throw const TransferException('closed');
    }
    for (final id in result.deleted.where((id) => id.startsWith('inbox:'))) {
      _removeReceipt(id.substring('inbox:'.length));
    }
    notifyListeners();
    return result;
  }

  void _removeReceipt(String id) {
    _removedReceipts.add(id);
    inbox.remove(id);
    _newReceipts.remove(id);
  }

  Future<T> _hold<T>(Future<T> Function() work) async {
    if (stopping) throw const TransferException('closed');
    final task = work();
    _reads.add(task);
    try {
      return await task;
    } finally {
      _reads.remove(task);
    }
  }

  Future<T> withReceipt<T>(
    String id,
    Future<T> Function(Map<String, dynamic> lease) work,
  ) async {
    await ensureLocal();
    final native = service;
    return _hold(() async {
      final lease = Map<String, dynamic>.from(
        await native.command({'command': 'acquire_receipt', 'receipt_id': id})
            as Map,
      );
      try {
        return await work(lease);
      } finally {
        await native.command({
          'command': 'release_receipt',
          'lease_id': lease['lease_id'],
        });
      }
    });
  }

  Future<void> exportDesktop(String id, String directory) async {
    await ensureLocal();
    final native = service;
    await _hold(
      () => native.command({
        'command': 'export_receipt',
        'receipt_id': id,
        'directory': directory,
      }),
    );
  }

  Future<void> stop() {
    // Every request revokes pending starts, even when cleanup is already shared.
    _stopGeneration++;
    return _stopTask ??= _stopNow().whenComplete(() => _stopTask = null);
  }

  Future<void> _stopNow() async {
    stopping = true;
    receiving = false;
    discovering = false;
    peers.clear();
    _scanned.clear();
    scanning = false;
    _timer?.cancel();
    _polling = null;
    // New startup must load its own state, without sharing an old query future.
    // Late completions may only clear the task slot that they still own.
    _refreshTask = null;
    _inboxTask = null;
    _discoveryTask = null;
    // A replacement runtime reloads persistent receipts from disk. Neither old
    // commit overlays nor removal markers describe its fresh query window.
    _newReceipts.clear();
    _removedReceipts.clear();
    notifyListeners();
    try {
      try {
        await _startup;
      } catch (_) {
        /* startup already reports its error */
      }
      for (final read in _reads.toList()) {
        try {
          await read;
        } catch (_) {}
      }
      final native = _service;
      _service = null;
      ready = null;
      if (native != null) await native.dispose();
      transfers.clear();
      files.clear();
    } finally {
      try {
        await _setMulticast(false);
      } catch (_) {}
      stopping = false;
      starting = false;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    super.dispose();
  }
}
