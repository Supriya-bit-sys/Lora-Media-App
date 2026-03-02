import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';

class DatabaseService {
  static Database? _db;

  static Future<Database> get database async {
    if (_db != null) return _db!;
    _db = await _initDB();
    return _db!;
  }
  static Future<List<Map<String, dynamic>>> getPendingMessages() async {
  final db = await database;
  return await db.query(
    'messages',
    where: 'status = ?',
    whereArgs: ['pending'],
    orderBy: 'timestamp ASC',
  );
}
  static Future<Database> _initDB() async {
    String path = join(await getDatabasesPath(), 'messages.db');

    return await openDatabase(
      path,
      version: 2,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE messages(
            id TEXT PRIMARY KEY,
            text TEXT,
            timestamp INTEGER,
            status TEXT,
            fromUser TEXT,
            isImage INTEGER DEFAULT 0,
            retryCount INTEGER DEFAULT 0,
            lastAttempt INTEGER DEFAULT 0
          )
        ''');
      },
    );
  }

  static Future<void> insertMessage(Map<String, dynamic> message) async {
    final db = await database;
    await db.insert('messages', message,
        conflictAlgorithm: ConflictAlgorithm.ignore);
  }

  static Future<void> updateStatus(String id, String status) async {
    final db = await database;
    await db.update(
      'messages',
      {'status': status},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  static Future<List<Map<String, dynamic>>> getAllMessages() async {
    final db = await database;
    return await db.query('messages', orderBy: 'timestamp DESC');
  }

  static Future<void> deleteMessage(String id) async {
    final db = await database;
    await db.delete('messages', where: 'id = ?', whereArgs: [id]);
  }
  static Future<void> incrementRetry(String id) async {
  final db = await database;
  await db.rawUpdate(
    'UPDATE messages SET retryCount = retryCount + 1 WHERE id = ?',
    [id],
  );
}
static Future<bool> messageExists(String id) async {
  final db = await database;
  final result = await db.query(
    'messages',
    where: 'id = ?',
    whereArgs: [id],
  );
  return result.isNotEmpty;
}
static Future<Map<String, dynamic>?> getMessageById(String id) async {
  final db = await database;

  final result = await db.query(
    'messages',
    where: 'id = ?',
    whereArgs: [id],
  );

  if (result.isNotEmpty) {
    return result.first;
  }

  return null;
}
static Future<void> markAttempt(String id) async {
  final db = await database;
  await db.rawUpdate(
    'UPDATE messages SET retryCount = retryCount + 1, lastAttempt = ? WHERE id = ?',
    [DateTime.now().millisecondsSinceEpoch, id],
  );
}
}

