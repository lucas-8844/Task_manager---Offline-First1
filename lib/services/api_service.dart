import 'dart:math';
import 'package:task_manager/models/task.dart';

class ApiService {
  ApiService._();
  static final instance = ApiService._();

  // In-memory "remote" database
  final Map<String, Task> _remoteDb = {};
  final _random = Random();

  Future<void> _simulateLatency() async {
    await Future.delayed(Duration(milliseconds: 200 + _random.nextInt(800)));
  }

  Future<Task> upsertTask(Task task) async {
    await _simulateLatency();
    final serverTask = task.copyWith(synced: true);
    _remoteDb[task.id] = serverTask;
    return serverTask;
  }

  Future<void> deleteTask(String id) async {
    await _simulateLatency();
    _remoteDb.remove(id);
  }

  Future<Task?> fetchTaskById(String id) async {
    await _simulateLatency();
    return _remoteDb[id];
  }

  Future<List<Task>> fetchAllTasks() async {
    await _simulateLatency();
    return _remoteDb.values.toList();
  }
}
