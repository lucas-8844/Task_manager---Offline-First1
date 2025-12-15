import 'dart:async';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:task_manager/services/connectivity_service.dart';
import 'package:task_manager/services/database_service.dart';

class SyncService {
  SyncService._();
  static final instance = SyncService._();

  StreamSubscription? _connSub;

  void start() {
    // Avoid starting multiple times
    if (_connSub != null) return;

    // Immediately trigger a sync, in case we are already online
    _sync();

    // Listen for connectivity changes
    _connSub = ConnectivityService.instance.stream.listen((status) {
      if (status != ConnectivityResult.none) {
        _sync();
      }
    });
  }

  Future<void> _sync() async {
    // This will be the main sync logic.
    // We'll delegate the complex reconciliation to DatabaseService.
    await DatabaseService.instance.reconcile();
  }

  void dispose() {
    _connSub?.cancel();
    _connSub = null;
  }
}
