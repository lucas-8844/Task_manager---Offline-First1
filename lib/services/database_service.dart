import 'dart:convert';
import 'package:path/path.dart';
import 'package:sqflite/sqflite.dart';

import 'package:task_manager/models/task.dart';
import 'package:task_manager/services/api_service.dart';
import 'package:task_manager/services/connectivity_service.dart';

class DatabaseService {
  static final DatabaseService instance = DatabaseService._init();
  static Database? _database;

  DatabaseService._init();

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDB('tasks.db');
    return _database!;
  }

  Future<Database> _initDB(String filePath) async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, filePath);

    return openDatabase(
      path,
      version: 2,
      onCreate: _createDB,
      onUpgrade: _upgradeDB,
    );
  }

  Future<void> _createDB(Database db, int version) async {
    await db.execute('''
      CREATE TABLE tasks (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        description TEXT,
        completed INTEGER NOT NULL,
        priority TEXT NOT NULL,
        createdAt TEXT NOT NULL,
        updatedAt TEXT NOT NULL,
        synced INTEGER NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE sync_queue (
        queue_id INTEGER PRIMARY KEY AUTOINCREMENT,
        action TEXT NOT NULL,         -- CREATE | UPDATE | DELETE
        task_id TEXT NOT NULL,
        payload TEXT,                 -- JSON para CREATE/UPDATE
        createdAt TEXT NOT NULL
      )
    ''');
  }

  Future<void> _upgradeDB(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 2) {
      await db.execute("ALTER TABLE tasks ADD COLUMN updatedAt TEXT");
      await db.execute("ALTER TABLE tasks ADD COLUMN synced INTEGER");
      await db.execute(
          "UPDATE tasks SET updatedAt = createdAt WHERE updatedAt IS NULL");
      await db.execute("UPDATE tasks SET synced = 1 WHERE synced IS NULL");

      await db.execute('''
        CREATE TABLE IF NOT EXISTS sync_queue (
          queue_id INTEGER PRIMARY KEY AUTOINCREMENT,
          action TEXT NOT NULL,
          task_id TEXT NOT NULL,
          payload TEXT,
          createdAt TEXT NOT NULL
        )
      ''');
    }
  }

  // -----------------------------
  // CRUD Offline-first
  // -----------------------------

  Future<Task> create(Task task) async {
    final db = await database;
    final online = await ConnectivityService.instance.isOnline();

    final localTask = task.copyWith(
      updatedAt: DateTime.now(),
      synced: online,
    );

    await db.insert('tasks', localTask.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);

    if (!online) {
      await _enqueue('CREATE', localTask.id, payload: localTask.toMap());
      return localTask;
    }

    try {
      await ApiService.instance.upsertTask(localTask);
      await _markSynced(localTask.id, true);
    } catch (_) {
      await _markSynced(localTask.id, false);
      await _enqueue('CREATE', localTask.id, payload: localTask.toMap());
    }

    return localTask;
  }

  Future<List<Task>> readAll() async {
    final db = await database;
    final result = await db.query('tasks', orderBy: 'createdAt DESC');
    return result.map((map) => Task.fromMap(map)).toList();
  }

  Future<Task?> read(String id) async {
    final db = await database;
    final maps = await db.query('tasks', where: 'id = ?', whereArgs: [id]);
    if (maps.isEmpty) return null;
    return Task.fromMap(maps.first);
  }

  Future<int> update(Task task) async {
    final db = await database;
    final online = await ConnectivityService.instance.isOnline();

    final localTask = task.copyWith(
      updatedAt: DateTime.now(),
      synced: online,
    );

    final rows = await db.update(
      'tasks',
      localTask.toMap(),
      where: 'id = ?',
      whereArgs: [localTask.id],
    );

    if (!online) {
      await _enqueue('UPDATE', localTask.id, payload: localTask.toMap());
      return rows;
    }

    try {
      await ApiService.instance.upsertTask(localTask);
      await _markSynced(localTask.id, true);
    } catch (_) {
      await _markSynced(localTask.id, false);
      await _enqueue('UPDATE', localTask.id, payload: localTask.toMap());
    }

    return rows;
  }

  Future<int> delete(String id) async {
    final db = await database;
    final online = await ConnectivityService.instance.isOnline();

    final rows = await db.delete('tasks', where: 'id = ?', whereArgs: [id]);

    if (!online) {
      await _enqueue('DELETE', id);
      return rows;
    }

    try {
      await ApiService.instance.deleteTask(id);
    } catch (_) {
      await _enqueue('DELETE', id);
    }

    return rows;
  }

  // -----------------------------
  // Queue helpers
  // -----------------------------

  Future<void> _enqueue(String action, String taskId,
      {Map<String, dynamic>? payload}) async {
    final db = await database;
    await db.insert('sync_queue', {
      'action': action,
      'task_id': taskId,
      'payload': payload != null ? jsonEncode(payload) : null,
      'createdAt': DateTime.now().toIso8601String(),
    });
  }

  Future<void> _markSynced(String id, bool synced) async {
    final db = await database;
    await db.update(
      'tasks',
      {'synced': synced ? 1 : 0},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<List<Map<String, dynamic>>> _readQueue() async {
    final db = await database;
    return db.query('sync_queue', orderBy: 'queue_id ASC');
  }

  Future<void> _deleteQueueItem(int queueId) async {
    final db = await database;
    await db.delete('sync_queue', where: 'queue_id = ?', whereArgs: [queueId]);
  }

  Future<void> _upsertLocal(Task task, {required bool synced}) async {
    final db = await database;
    final t = task.copyWith(synced: synced);
    await db.insert('tasks', t.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  // -----------------------------
  // Sync + LWW
  // -----------------------------

  /// Roda:
  /// 1) push da fila (offline actions)
  /// 2) pull do servidor e merge LWW
  Future<void> reconcile() async {
    final online = await ConnectivityService.instance.isOnline();
    if (!online) return;

    // 1) PUSH: processa fila
    final queue = await _readQueue();
    for (final item in queue) {
      final queueId = item['queue_id'] as int;
      final action = item['action'] as String;
      final taskId = item['task_id'] as String;
      final payloadStr = item['payload'] as String?;

      try {
        if (action == 'DELETE') {
          await ApiService.instance.deleteTask(taskId);
          await _deleteQueueItem(queueId);
          continue;
        }

        if (payloadStr == null) throw Exception('Payload ausente');
        final payload = jsonDecode(payloadStr) as Map<String, dynamic>;
        final local = Task.fromMap(payload);

        // LWW (client vs server) antes de subir
        final server = await ApiService.instance.fetchTaskById(local.id);

        if (server == null) {
          await ApiService.instance.upsertTask(local);
          await _markSynced(local.id, true);
        } else {
          if (server.updatedAt.isAfter(local.updatedAt)) {
            // servidor ganha -> sobrescreve local
            await _upsertLocal(server, synced: true);
          } else {
            // local ganha -> sobe
            await ApiService.instance.upsertTask(local);
            await _markSynced(local.id, true);
          }
        }

        await _deleteQueueItem(queueId);
      } catch (_) {
        // se falhar, para e tenta depois
        break;
      }
    }

    // 2) PULL: traz tudo do servidor e aplica LWW
    try {
      final serverTasks = await ApiService.instance.fetchAllTasks();
      for (final serverTask in serverTasks) {
        final local = await read(serverTask.id);

        if (local == null) {
          await _upsertLocal(serverTask, synced: true);
          continue;
        }

        if (serverTask.updatedAt.isAfter(local.updatedAt)) {
          // servidor mais recente -> atualiza local
          await _upsertLocal(serverTask, synced: true);
        } else {
          // local mais recente -> se não sincronizou, sobe
          if (!local.synced) {
            await ApiService.instance.upsertTask(local);
            await _markSynced(local.id, true);
          }
        }
      }
    } catch (_) {
      // se o pull falhar, ignora (offline-first continua)
    }
  }
}
