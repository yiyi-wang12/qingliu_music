import 'dart:async';

import 'package:just_audio/just_audio.dart';

import 'api.dart';
import 'listening_queue.dart';
import 'models.dart';
import 'player_controller.dart';

/// 听歌时长统计。
///
/// 服务端按 6 秒一个单位存整数，这里跟着播放位置累计：位置每前进 6 秒
/// 记 1 个单位，攒够 [flushUnits] 个单位上报一次，暂停 / 切歌 / 停止时
/// 立刻把攒下的补齐。进排行榜页前也会主动冲一次，数字不会落后半分钟。
///
/// 用位置流而不是定时器：暂停、后台播放、拖动进度都能分辨出来，
/// 拖进度造成的跳变（位置突然前跳）不计入时长。
///
/// 单位先写进 [ListeningQueue]（落盘），再尝试上报：
///   - 在线：写盘后立刻上报，成功就把这条删掉；
///   - 离线：只写盘。进程被杀、切歌、断网都不丢，联网后由
///     [AppState] 的自动重连触发 [syncPending] 一次补齐。
///
/// 之前是纯内存攒批，离线时直接丢弃，所以断网听一晚上等于白听。
class ListeningTracker {
  ListeningTracker({
    required this.player,
    required this.apiOf,
    required this.scopeOf,
    required this.queue,
  });

  /// 服务端一个单位对应的秒数。
  static const int unitSeconds = 6;

  /// 攒够几个单位上报一次（5 单位 = 30 秒），避免每 6 秒打一次请求。
  static const int flushUnits = 5;

  /// 位置一次前进超过这个值就当成拖动进度，不计时长。
  static const int _maxStepMs = 5000;

  final PlayerController player;

  /// 在线可写的客户端；离线时为 null，此时只落盘不上报。
  final MusicApi? Function() apiOf;

  /// 当前归属（`服务器身份|账号`）。未登录时为 null。
  final String? Function() scopeOf;

  final ListeningQueue queue;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<PlayerState>? _stateSub;

  String? _songId;
  Song? _song;
  Duration? _lastPos;
  int _accMs = 0;
  int _pending = 0;

  /// 上报串成一条链，保证先后顺序，也不会同一批报两次。
  Future<void> _chain = Future<void>.value();

  bool get started => _posSub != null;

  /// 当前账号还没报上去的单位数（排行榜页拿来显示）。
  int get pendingUnits {
    final scope = scopeOf();
    if (scope == null) return 0;
    return queue.pendingUnitsOf(scope) + _pending;
  }

  void start() {
    if (started) return;
    _posSub = player.positionStream.listen(_onPosition);
    _stateSub = player.playerStateStream.listen(_onState);
  }

  /// 把当前攒下的单位发出去，返回的 Future 在那批请求结束后完成。
  Future<void> flush() {
    _enqueue();
    return _chain;
  }

  /// 联网后把队列里攒下的单位一次补齐。
  ///
  /// 由登录成功 / 网络恢复时调用。失败（还是连不上）就原样留着，
  /// 下次再试，不会丢数据。
  Future<void> syncPending() {
    _append(_drain);
    return _chain;
  }

  /// 把任务接到串行链上。链上一次异常不能把后面的任务全废掉，
  /// 所以每一步都兜住错误。
  void _append(Future<void> Function() job) {
    _chain = _chain.then((_) => job()).catchError((Object _) {});
  }

  /// 清空计时状态（退出登录用）。落盘队列不动：那是这个账号的账，
  /// 下次登录同一台服务器还要补报。
  void reset() {
    _pending = 0;
    _accMs = 0;
    _songId = null;
    _song = null;
    _lastPos = null;
  }

  void dispose() {
    _posSub?.cancel();
    _posSub = null;
    _stateSub?.cancel();
    _stateSub = null;
    reset();
  }

  void _onPosition(Duration pos) {
    final song = player.current;
    if (song == null) {
      // 队列被清空（停止播放）：上一首的零头先报掉
      _enqueue();
      _songId = null;
      _song = null;
      _lastPos = null;
      _accMs = 0;
      return;
    }
    if (song.id != _songId) {
      // 换歌：上一首攒下的先报掉，再从这首歌的当前位置重新起算
      _enqueue();
      _songId = song.id;
      _song = song;
      _lastPos = pos;
      _accMs = 0;
      return;
    }
    _song = song;
    final last = _lastPos;
    _lastPos = pos;
    if (last == null) return;
    if (!player.isPlaying) return;
    final delta = pos - last;
    if (delta <= Duration.zero) return;
    if (delta.inMilliseconds > _maxStepMs) return;
    _accMs += delta.inMilliseconds;
    while (_accMs >= unitSeconds * 1000) {
      _accMs -= unitSeconds * 1000;
      _pending++;
    }
    if (_pending >= flushUnits) _enqueue();
  }

  void _onState(PlayerState state) {
    if (state.playing) return;
    // 暂停 / 播完 / 停止：先把不足一批的单位送出去，界面数字才跟得上
    _enqueue();
    if (player.current == null) {
      _songId = null;
      _song = null;
      _lastPos = null;
      _accMs = 0;
    }
  }

  void _enqueue() {
    final units = _pending;
    final song = _song;
    if (units <= 0) {
      _pending = 0;
      return;
    }
    // 没有归属（未登录）只能丢掉：没法记账，留着会在切歌时
    // 被记到下一首头上，串账比少记更难查。
    final scope = scopeOf();
    if (song == null || scope == null) {
      _pending = 0;
      return;
    }
    _pending = 0;
    _append(() async {
      await queue.add(
        scope: scope,
        songId: song.id,
        units: units,
        name: song.name,
        artist: song.artist,
      );
      await _drain();
    });
  }

  /// 把当前归属下所有待同步条目按顺序报上去。
  ///
  /// 一条失败就停下（多半还是没网），已成功的已经从队列里扣掉了，
  /// 下次从断点接着报，不会重复计数。
  Future<void> _drain() async {
    final client = apiOf();
    final scope = scopeOf();
    if (client == null || scope == null) return;
    for (final entry in queue.entriesOf(scope)) {
      final units = entry.units;
      if (units <= 0) continue;
      try {
        await client.reportListening(
          entry.songId,
          units: units,
          name: entry.name,
          artist: entry.artist,
        );
      } catch (_) {
        return;
      }
      await queue.consume(entry, units);
    }
  }
}
