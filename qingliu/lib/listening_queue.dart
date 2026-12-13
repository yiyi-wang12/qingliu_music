import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

/// 一条等待上报的听歌时长。
///
/// 只记「哪台服务器、哪个账号、哪首歌、攒了多少单位」。歌曲 id 由服务端按
/// 相对路径算出来，同一台服务器上离线记的和在线记的指向同一首歌，所以
/// 断网期间攒下的单位在联网后直接补报即可，不需要额外对账。
class ListeningPending {
  ListeningPending({
    required this.scope,
    required this.songId,
    required this.units,
    this.name = '',
    this.artist = '',
    this.updatedAt = 0,
  });

  /// 归属：`服务器身份|账号`。换服务器或换账号不会串账。
  final String scope;
  final String songId;
  String name;
  String artist;
  int units;
  int updatedAt;

  String get key => '$scope|$songId';

  Map<String, dynamic> toJson() => {
        'scope': scope,
        'song_id': songId,
        'units': units,
        'name': name,
        'artist': artist,
        'updated_at': updatedAt,
      };

  static ListeningPending? fromJson(Map<String, dynamic> json) {
    final scope = json['scope']?.toString() ?? '';
    final songId = json['song_id']?.toString() ?? '';
    if (scope.isEmpty || songId.isEmpty) return null;
    final units = (json['units'] as num?)?.toInt() ?? 0;
    if (units <= 0) return null;
    return ListeningPending(
      scope: scope,
      songId: songId,
      units: units,
      name: json['name']?.toString() ?? '',
      artist: json['artist']?.toString() ?? '',
      updatedAt: (json['updated_at'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 听歌时长的本地待同步队列。
///
/// 为什么落盘而不是留在内存里：手机在地铁、电梯里断网是常态，进程还可能
/// 被系统杀掉。内存队列一丢，那一小时就白听了。落盘之后只要联网，下次
/// 启动或自动重连成功都会把它补报上去。
///
/// 文件放在 `music_cache/listening_queue.json`，和曲库快照同目录。
class ListeningQueue {
  File? _file;
  bool ready = false;

  /// 最多记多少首待同步。曲库再大也不会把磁盘写爆。
  static const int maxEntries = 800;

  /// 单首上限：一天。和服务端单次上报的上限对齐。
  static const int maxUnitsPerEntry = 24 * 3600 ~/ 6;

  final Map<String, ListeningPending> _items = <String, ListeningPending>{};

  Future<void> init() async {
    try {
      final base = await getApplicationSupportDirectory();
      final dir = Directory('${base.path}/music_cache');
      await dir.create(recursive: true);
      _file = File('${dir.path}/listening_queue.json');
      ready = true;
      await _load();
    } catch (_) {
      _file = null;
      ready = false;
    }
  }

  int get length => _items.length;

  int pendingUnitsOf(String scope) {
    var total = 0;
    for (final item in _items.values) {
      if (item.scope == scope) total += item.units;
    }
    return total;
  }

  /// 这个账号在这台服务器上还没报上去的条目，按最后写入时间排序。
  List<ListeningPending> entriesOf(String scope) {
    final list = _items.values.where((item) => item.scope == scope).toList();
    list.sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    return list;
  }

  /// 累加一批单位。同一首歌多次累加会合并成一条。
  Future<void> add({
    required String scope,
    required String songId,
    required int units,
    String name = '',
    String artist = '',
  }) async {
    if (units <= 0 || songId.isEmpty || scope.isEmpty) return;
    final key = '$scope|$songId';
    final existing = _items[key];
    if (existing != null) {
      existing.units = (existing.units + units).clamp(0, maxUnitsPerEntry);
      if (name.isNotEmpty) existing.name = name;
      if (artist.isNotEmpty) existing.artist = artist;
      existing.updatedAt = DateTime.now().millisecondsSinceEpoch;
    } else {
      _items[key] = ListeningPending(
        scope: scope,
        songId: songId,
        units: units.clamp(0, maxUnitsPerEntry),
        name: name,
        artist: artist,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      _trim();
    }
    await _save();
  }

  /// 上报成功后扣掉对应的单位；扣到 0 就删掉这条。
  Future<void> consume(ListeningPending entry, int units) async {
    final live = _items[entry.key];
    if (live == null) return;
    live.units -= units;
    if (live.units <= 0) {
      _items.remove(entry.key);
    }
    await _save();
  }

  /// 超量时丢掉最老的那些，先保近期的。
  void _trim() {
    if (_items.length <= maxEntries) return;
    final sorted = _items.values.toList()
      ..sort((a, b) => a.updatedAt.compareTo(b.updatedAt));
    final extra = _items.length - maxEntries;
    for (var i = 0; i < extra; i++) {
      _items.remove(sorted[i].key);
    }
  }

  Future<void> _load() async {
    final file = _file;
    if (file == null || !file.existsSync()) return;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return;
      final raw = decoded['entries'];
      if (raw is! List) return;
      for (final item in raw) {
        if (item is! Map) continue;
        final entry =
            ListeningPending.fromJson(Map<String, dynamic>.from(item));
        if (entry != null) _items[entry.key] = entry;
      }
    } catch (_) {
      // 文件损坏就当空的，别让启动失败
    }
  }

  Future<void> _save() async {
    final file = _file;
    if (file == null) return;
    try {
      final payload = <String, dynamic>{
        'entries': _items.values.map((item) => item.toJson()).toList(),
      };
      await file.writeAsString(jsonEncode(payload), flush: true);
    } catch (_) {
      // 写盘失败不影响本次会话，下一次累加会再写一遍
    }
  }

  Future<void> clear() async {
    _items.clear();
    final file = _file;
    if (file == null || !file.existsSync()) return;
    try {
      await file.delete();
    } catch (_) {}
  }
}
