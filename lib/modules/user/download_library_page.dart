import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/services/lyric_download_service.dart';
import '../../core/services/online_download_service.dart';
import '../../core/utils/app_toast.dart';

/// 「我的 → 已下载」：左右划三页 —— 已下载 / 播放缓存 / 已下载歌词。
///
/// 三个文件夹都在 Android/data/<包名>/files/ 下：
///   已下载     → md3_downloads
///   播放缓存   → md3_cache
///   已下载歌词 → md3_lyrics
/// 纸条按 pinned 分组显示，不轮询，只监听服务的 ValueNotifier。
/// 多选逻辑三页共用：长按定起点 → 点一下定终点 → 「选到这儿」框住整段。
class DownloadLibraryPage extends StatefulWidget {
  const DownloadLibraryPage({super.key});

  @override
  State<DownloadLibraryPage> createState() => _DownloadLibraryPageState();
}

class _DownloadLibraryPageState extends State<DownloadLibraryPage> {
  final PageController _page = PageController();
  int _tab = 0;
  List<Map<String, dynamic>> _rows = <Map<String, dynamic>>[];
  List<Map<String, dynamic>> _lyricRows = <Map<String, dynamic>>[];

  // 多选：按「具体那一行的 path」记，不按 id —— 同歌不同档能只删一条。
  bool _selecting = false;
  Set<String> _selected = <String>{};
  String? _anchorPath; // 长按那行 = 区间起点
  String? _lastPath;   // 最后点的一行 = 区间终点

  static const Map<String, String> _qualityLabels = <String, String>{
    '128': '标准',
    '320': '高音质',
    'flac': '无损',
    'high': 'Hi-Res',
    'viper_tape': '蝰蛇母带',
  };

  @override
  void initState() {
    super.initState();
    OnlineDownloadService.revision.addListener(_onRevision);
    OnlineDownloadService.tasks.addListener(_onTasks);
    LyricDownloadService.instance.revision.addListener(_onRevision);
    _onRevision();
  }

  @override
  void dispose() {
    OnlineDownloadService.revision.removeListener(_onRevision);
    OnlineDownloadService.tasks.removeListener(_onTasks);
    LyricDownloadService.instance.revision.removeListener(_onRevision);
    _page.dispose();
    super.dispose();
  }

  void _onTasks() {
    if (mounted) setState(() {});
  }

  /// ValueNotifier 的回调是 void，用 unawaited 明确丢掉 Future。
  void _onRevision() => unawaited(_refresh());

  Future<void> _refresh() async {
    final rows = await OnlineDownloadService.instance.rows();
    final lyrics = await LyricDownloadService.instance.rows();
    if (!mounted) return;
    setState(() {
      _rows = rows;
      _lyricRows = lyrics;
    });
  }

  String _q(String? v) =>
      _qualityLabels[v] ?? (v == null || v.isEmpty ? '—' : v);

  String _size(dynamic bytes) {
    final n = bytes is int ? bytes : (int.tryParse('$bytes') ?? 0);
    if (n <= 0) return '—';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(0)} KB';
    return '${(n / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  List<Map<String, dynamic>> _of(bool pinned) => _rows
      .where((r) => (r['pinned'] == true) == pinned)
      .toList(growable: false);

  int _total(List<Map<String, dynamic>> list) =>
      list.fold<int>(0, (s, r) => s + ((r['size'] as int?) ?? 0));

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('已下载'),
        actions: <Widget>[
          IconButton(
            tooltip: '目录位置',
            onPressed: () => _showDirs(context),
            icon: const Icon(Icons.info_outline),
          ),
          IconButton(
            tooltip: '刷新',
            onPressed: _onRevision,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: Column(
        children: <Widget>[
          // 三条下划线 tab：像 Material TabBar，但不依赖 TabController。
          Row(
            children: <Widget>[
              Expanded(child: _tabCell(0, '已下载', cs)),
              Expanded(child: _tabCell(1, '播放缓存', cs)),
              Expanded(child: _tabCell(2, '已下载歌词', cs)),
            ],
          ),
          const Divider(height: 1),
          Expanded(
            child: PageView(
              controller: _page,
              onPageChanged: (i) {
                setState(() => _tab = i);
                _exitSelect();
              },
              children: <Widget>[
                _pinnedPage(cs),
                _cachePage(cs),
                _lyricPage(cs),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _tabCell(int i, String label, ColorScheme cs) {
    final on = _tab == i;
    return InkWell(
      onTap: () => _page.animateToPage(
        i,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          SizedBox(
            height: 48,
            child: Center(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: on ? FontWeight.w600 : FontWeight.w400,
                  color: on ? cs.primary : cs.onSurfaceVariant,
                ),
              ),
            ),
          ),
          Container(
            height: 2,
            color: on ? cs.primary : Colors.transparent,
          ),
        ],
      ),
    );
  }

  Widget _summary(ColorScheme cs, List<Map<String, dynamic>> list, String clearLabel,
      VoidCallback onClear) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: <Widget>[
          Text(
            '${list.length} 首 · ${_size(_total(list))}',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const Spacer(),
          TextButton.icon(
            onPressed: list.isEmpty ? null : onClear,
            icon: const Icon(Icons.delete_sweep, size: 18),
            label: Text(clearLabel),
          ),
        ],
      ),
    );
  }

  /// 第一页：已下载（含进行中的任务条 + 手动存好的文件）。
  Widget _pinnedPage(ColorScheme cs) {
    final list = _of(true);
    final running = OnlineDownloadService.tasks.value
        .where((t) => t.status == DownloadStatus.downloading)
        .toList(growable: false);
    if (list.isEmpty && running.isEmpty) {
      return _empty(
        cs,
        Icons.download_done,
        '还没有已下载歌曲',
        '下载歌曲后可离线播放',
      );
    }
    return Column(
      children: <Widget>[
        _selecting
            ? _selectBar(context, cs, list)
            : _summary(cs, list, '清空已下载', () => _confirmClear(context, true)),
        const Divider(height: 1),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _refresh,
            child: ListView.builder(
              padding: const EdgeInsets.only(bottom: 24),
              itemCount: running.length + list.length,
              itemBuilder: (context, i) {
                if (i < running.length) return _taskTile(cs, running[i]);
                return _rowTile(cs, list[i - running.length], true);
              },
            ),
          ),
        ),
      ],
    );
  }

  /// 第二页：播放缓存（自动存的）。
  Widget _cachePage(ColorScheme cs) {
    final list = _of(false);
    if (list.isEmpty) {
      return _empty(
        cs,
        Icons.cached,
        '还没有播放缓存',
        '点播在线歌曲会自动整首存进来',
      );
    }
    return Column(
      children: <Widget>[
        _selecting
            ? _selectBar(context, cs, list)
            : _summary(cs, list, '清空播放缓存', () => _confirmClear(context, false)),
        const Divider(height: 1),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _refresh,
            child: ListView.builder(
              padding: const EdgeInsets.only(bottom: 24),
              itemCount: list.length,
              itemBuilder: (context, i) => _rowTile(cs, list[i], false),
            ),
          ),
        ),
      ],
    );
  }

  /// 第三页：已下载歌词。多选 / 全选 / 区间选择与前两页完全共用。
  Widget _lyricPage(ColorScheme cs) {
    final list = _lyricRows;
    if (list.isEmpty) {
      return _empty(
        cs,
        Icons.description_outlined,
        '还没有已下载歌词',
        '播放页「添加到歌单」右侧点「歌词」即可保存',
      );
    }
    return Column(
      children: <Widget>[
        _selecting
            ? _selectBar(context, cs, list)
            : _summary(cs, list, '清空歌词', () => _confirmClearLyric(context)),
        const Divider(height: 1),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _refresh,
            child: ListView.builder(
              padding: const EdgeInsets.only(bottom: 24),
              itemCount: list.length,
              itemBuilder: (context, i) =>
                  _lyricRowTile(cs, list[i]),
            ),
          ),
        ),
      ],
    );
  }

  Widget _empty(ColorScheme cs, IconData icon, String title, String sub) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 72, color: cs.onSurfaceVariant.withValues(alpha: 0.3)),
            const SizedBox(height: 20),
            Text(
              title,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: cs.onSurface,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              sub,
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }

  Widget _taskTile(ColorScheme cs, DownloadTask t) {
    final pct = (t.progress * 100).toInt();
    return ListTile(
      leading: Icon(Icons.download, color: cs.onSurfaceVariant),
      title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            '${_q(t.quality)} · ${pct > 0 ? '下载中 $pct%' : '下载中'}',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: t.progress > 0 ? t.progress : null,
            minHeight: 3,
          ),
        ],
      ),
    );
  }

  Widget _rowTile(ColorScheme cs, Map<String, dynamic> r, bool pinned) {
    final name = '${r['title'] ?? r['id'] ?? ''}';
    final artist = '${r['artist'] ?? ''}';
    final path = '${r['path'] ?? ''}';
    final on = _selected.contains(path);
    return ListTile(
      // 用图标当复选框，避免 Checkbox.onChanged 和 ListTile.onTap 双触发。
      leading: _selecting
          ? Icon(
              on ? Icons.check_box : Icons.check_box_outline_blank,
              color: on ? cs.primary : cs.onSurfaceVariant,
            )
          : Icon(
              pinned ? Icons.download_done : Icons.music_note,
              color: cs.onSurfaceVariant,
            ),
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '$artist · ${_q(r['requested']?.toString())} · ${_size(r['size'])}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ),
      onTap: _selecting ? () => _toggle(path) : null,
      onLongPress: () => _enterSelect(path),
      trailing: _selecting
          ? null
          : IconButton(
              tooltip: '删除这一档',
              icon: const Icon(Icons.delete_outline),
              onPressed: () => _deleteOne(context, r),
            ),
    );
  }

  Widget _lyricRowTile(ColorScheme cs, Map<String, dynamic> r) {
    final path = '${r['path'] ?? ''}';
    final on = _selected.contains(path);
    return ListTile(
      leading: _selecting
          ? Icon(
              on ? Icons.check_box : Icons.check_box_outline_blank,
              color: on ? cs.primary : cs.onSurfaceVariant,
            )
          : Icon(Icons.description_outlined, color: cs.onSurfaceVariant),
      title: Text('${r['title'] ?? ''}',
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        '${r['artist'] ?? ''} · 增强 LRC · ${_size(r['size'])}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ),
      onTap: _selecting ? () => _toggle(path) : () => _showLyricActions(context, r),
      onLongPress: () => _enterSelect(path),
      trailing: _selecting
          ? null
          : IconButton(
              tooltip: '删除这份歌词',
              icon: const Icon(Icons.delete_outline),
              onPressed: () => _deleteLyricOne(context, r),
            ),
    );
  }

  void _enterSelect(String path) {
    if (path.isEmpty) return;
    setState(() {
      _selecting = true;
      _anchorPath = path;
      _lastPath = path;
      _selected = <String>{path};
    });
  }

  void _toggle(String path) {
    if (path.isEmpty) return;
    setState(() {
      _lastPath = path;
      if (_selected.contains(path)) {
        _selected.remove(path);
      } else {
        _selected.add(path);
      }
    });
  }

  void _exitSelect() {
    if (!_selecting && _selected.isEmpty) return;
    setState(() {
      _selecting = false;
      _selected = <String>{};
      _anchorPath = null;
      _lastPath = null;
    });
  }

  /// 手机没 Shift：长按定起点 → 点一下定终点 → 「选到这儿」框住整段。
  void _selectRange(List<Map<String, dynamic>> list) {
    final a = _anchorPath;
    final b = _lastPath;
    if (a == null || b == null) return;
    final paths = list.map((r) => '${r['path'] ?? ''}').toList();
    final i = paths.indexOf(a);
    final j = paths.indexOf(b);
    if (i < 0 || j < 0) return;
    final lo = i < j ? i : j;
    final hi = i < j ? j : i;
    setState(() {
      for (var k = lo; k <= hi; k++) {
        if (paths[k].isNotEmpty) _selected.add(paths[k]);
      }
    });
  }

  Widget _selectBar(
      BuildContext context, ColorScheme cs, List<Map<String, dynamic>> list) {
    final paths = list
        .map((r) => '${r['path'] ?? ''}')
        .where((e) => e.isNotEmpty)
        .toSet();
    final allOn = paths.isNotEmpty && _selected.containsAll(paths);
    final n = _selected.length;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Wrap(
        spacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: <Widget>[
          Text('已选 $n 条',
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          TextButton(
            onPressed: () => setState(() {
              if (allOn) {
                _selected.clear();
              } else {
                _selected.addAll(paths);
              }
            }),
            child: Text(allOn ? '取消全选' : '全选'),
          ),
          TextButton(
            onPressed: () => _selectRange(list),
            child: const Text('选到这儿'),
          ),
          TextButton(
            onPressed: n == 0 ? null : () => _confirmDeleteSelected(context),
            child: const Text('删除'),
          ),
          IconButton(
            tooltip: '退出多选',
            onPressed: _exitSelect,
            icon: const Icon(Icons.close, size: 18),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDeleteSelected(BuildContext context) async {
    final n = _selected.length;
    final isLyric = _tab == 2;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text('删掉选中的 $n 条？'),
        content: Text(isLyric
            ? '只删这几份歌词文件；歌曲和音频文件都不动。'
            : '只删这几条音质对应的文件；同歌其它音质、另一个页面都不动。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final removed = isLyric
        ? await LyricDownloadService.instance.deletePaths(_selected)
        : await OnlineDownloadService.instance.removePaths(_selected);
    _exitSelect();
    await _refresh();
    showToast('删掉 $removed 条');
  }

  Future<void> _deleteOne(BuildContext context, Map<String, dynamic> r) async {
    final path = '${r['path'] ?? ''}';
    if (path.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('删掉这一条？'),
        content: Text(
            '只删「${r['title'] ?? ''}」的 ${_q(r['requested']?.toString())} 这一档，其它音质保留。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await OnlineDownloadService.instance.removePaths(<String>{path});
    await _refresh();
  }

  Future<void> _deleteLyricOne(
      BuildContext context, Map<String, dynamic> r) async {
    final path = '${r['path'] ?? ''}';
    if (path.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('删掉这份歌词？'),
        content: Text('只删「${r['title'] ?? ''}」的歌词文件，歌曲不受影响。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await LyricDownloadService.instance.deletePaths(<String>{path});
    await _refresh();
  }

  Future<void> _confirmClear(BuildContext context, bool pinned) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: Text(pinned ? '清空已下载？' : '清空播放缓存？'),
        content: Text(
          pinned
              ? '只删手动下载的，播放缓存会留下。'
              : '只删播放时自动存的，手动下载的会留下。',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final n = pinned
        ? await OnlineDownloadService.instance.clearPinned()
        : await OnlineDownloadService.instance.clearAuto();
    await _refresh();
    showToast('清掉 $n 首');
  }

  Future<void> _confirmClearLyric(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('清空已下载歌词？'),
        content: const Text('只删 md3_lyrics 里的歌词文件，歌曲与缓存都不动。'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(d, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(d, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final n = await LyricDownloadService.instance.clearAll();
    await _refresh();
    showToast('清掉 $n 份歌词');
  }

  // ---------------------------------------------------------------- 歌词操作

  /// 点一份已下载歌词：竖排三选项（图3 那种），取消 / 分享 / 嵌入。
  Future<void> _showLyricActions(
      BuildContext context, Map<String, dynamic> r) async {
    final choice = await showDialog<String>(
      context: context,
      builder: (d) => AlertDialog(
        contentPadding: const EdgeInsets.symmetric(vertical: 8),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.share_outlined),
              title: const Text('分享'),
              onTap: () => Navigator.pop(d, 'share'),
            ),
            ListTile(
              leading: const Icon(Icons.input_outlined),
              title: const Text('嵌入到歌曲'),
              onTap: () => Navigator.pop(d, 'embed'),
            ),
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('取消'),
              onTap: () => Navigator.pop(d, 'cancel'),
            ),
          ],
        ),
      ),
    );
    if (choice == 'share') {
      await LyricDownloadService.instance.share('${r['path']}');
    } else if (choice == 'embed') {
      await _showEmbedDialog(context, r);
    }
  }

  /// 自动在下载目录里搜同名歌曲（忽略音质标记）→ 勾选 → 取消/确定 → 嵌入。
  Future<void> _showEmbedDialog(
      BuildContext context, Map<String, dynamic> r) async {
    final stem = '${r['stem'] ?? ''}';
    if (stem.isEmpty) return;
    final candidates =
        await LyricDownloadService.instance.findMatchingSongs(stem);
    if (!mounted) return;
    if (candidates.isEmpty) {
      showToast('下载目录里没找到同名歌曲（已下载 / 播放缓存）', long: true);
      return;
    }
    final chosen = await showDialog<List<String>>(
      context: context,
      builder: (d) => _EmbedPickerDialog(candidates: candidates),
    );
    if (chosen == null || chosen.isEmpty) return;
    showToast('正在把歌词嵌入 ${chosen.length} 个文件…');
    final out = await LyricDownloadService.instance
        .embedInto('${r['path']}', chosen);
    if (!mounted) return;
    showToast(out.message, long: true);
  }

  Future<void> _showDirs(BuildContext context) async {
    String cache;
    String dl;
    String lyrics;
    try {
      cache = await OnlineDownloadService.cacheDirPath();
      dl = await OnlineDownloadService.downloadDirPath();
      lyrics = await LyricDownloadService.lyricDirPath();
    } catch (_) {
      cache = '读取失败';
      dl = '读取失败';
      lyrics = '读取失败';
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (d) => AlertDialog(
        title: const Text('三个文件夹'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Text('已下载', style: TextStyle(fontWeight: FontWeight.w600)),
              Text(dl, style: const TextStyle(fontSize: 12)),
              const SizedBox(height: 12),
              const Text('播放缓存',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              Text(cache, style: const TextStyle(fontSize: 12)),
              const SizedBox(height: 12),
              const Text('已下载歌词',
                  style: TextStyle(fontWeight: FontWeight.w600)),
              Text(lyrics, style: const TextStyle(fontSize: 12)),
              const SizedBox(height: 12),
              const Text(
                '都在 App 私有外部目录里，卸载会一起清掉；'
                '两个包名（精简版 / 兼容版）各有一套，互不共享。',
                style: TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(d),
            child: const Text('好'),
          ),
        ],
      ),
    );
  }
}

/// 同名歌曲勾选框：点行只是切换选中，最后必须点「取消 / 确定」。
class _EmbedPickerDialog extends StatefulWidget {
  final List<Map<String, dynamic>> candidates;
  const _EmbedPickerDialog({required this.candidates});

  @override
  State<_EmbedPickerDialog> createState() => _EmbedPickerDialogState();
}

class _EmbedPickerDialogState extends State<_EmbedPickerDialog> {
  late Set<String> _sel;

  @override
  void initState() {
    super.initState();
    // 默认全选：不同音质一般都要嵌同一份歌词，省一次逐个点。
    _sel = widget.candidates.map((e) => '${e['path']}').toSet();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('选要嵌入的歌曲'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          const Text(
            '只写歌词标签，音频数据不动；写不进去会自动改成同名 .lrc。'
            '原歌词文件与歌曲都会保留。',
            style: TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: SizedBox(
              width: double.maxFinite,
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: widget.candidates.length,
                itemBuilder: (c, i) {
                  final r = widget.candidates[i];
                  final p = '${r['path']}';
                  return CheckboxListTile(
                    value: _sel.contains(p),
                    title: Text('${r['name']}',
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text('${r['dir']} · ${r['quality']}',
                        style: const TextStyle(fontSize: 12)),
                    onChanged: (v) => setState(() {
                      if (v == true) {
                        _sel.add(p);
                      } else {
                        _sel.remove(p);
                      }
                    }),
                  );
                },
              ),
            ),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, _sel.toList()),
          child: const Text('确定'),
        ),
      ],
    );
  }
}
