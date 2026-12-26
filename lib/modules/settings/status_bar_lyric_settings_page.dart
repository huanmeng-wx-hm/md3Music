import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/services/desktop_lyric_service.dart';
import '../../core/utils/app_haptics.dart';
import '../../widgets/seed_color_picker.dart';

/// 悬浮窗状态栏歌词（酷狗式顶部单行）设置页。
///
/// 对应「椒盐」那页的全部可调项：总开关、位置（左右 / 上下 / 宽度）、
/// 样式（大小 / 颜色 / 描边 / 居左 / 不显示翻译 / 在播放界面隐藏）。
/// 「选择颜色」复用仓内现成的 [showCustomColorPicker]：HSV 色盘 + 直接输色号，
/// 不采用「设备歌词」那套渐变拖条。
///
/// 状态栏歌词依附桌面歌词悬浮窗；总开关第一次打开时会自动开启桌面歌词，
/// 需要悬浮窗权限。歌曲暂停时原生窗口自动隐藏，恢复播放再显示。
class StatusBarLyricSettingsPage extends StatefulWidget {
  const StatusBarLyricSettingsPage({super.key});

  @override
  State<StatusBarLyricSettingsPage> createState() =>
      _StatusBarLyricSettingsPageState();
}

class _StatusBarLyricSettingsPageState
    extends State<StatusBarLyricSettingsPage> {
  final DesktopLyricService _svc = DesktopLyricService.instance;

  @override
  void initState() {
    super.initState();
    _svc.addListener(_onServiceChanged);
  }

  @override
  void dispose() {
    _svc.removeListener(_onServiceChanged);
    super.dispose();
  }

  void _onServiceChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _pickColor() async {
    final picked = await showCustomColorPicker(
      context,
      initial: Color(_svc.sblColor),
      title: '自定义主题色',
    );
    if (picked != null) {
      // 写入带 alpha 的 ARGB，与原生侧 Paint.color 直接对齐。
      await _svc.setSblColor(picked.toARGB32());
    }
  }

  Widget _section(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }

  Widget _slider({
    required String label,
    required String value,
    required double current,
    required double min,
    required double max,
    int? divisions,
    required Future<void> Function(double) onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 0),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(label, style: const TextStyle(fontSize: 15)),
              Text(value, style: const TextStyle(fontSize: 15)),
            ],
          ),
        ),
        Slider(
          value: current.clamp(min, max).toDouble(),
          min: min,
          max: max,
          divisions: divisions,
          onChanged: (v) {
            AppHaptics.lightImpact(HapticCategory.slider);
            unawaited(onChanged(v));
          },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _svc.statusBarMode;
    final hex = (_svc.sblColor & 0xFFFFFF)
        .toRadixString(16)
        .padLeft(6, '0')
        .toUpperCase();

    return Scaffold(
      appBar: AppBar(title: const Text('悬浮窗状态栏歌词'), centerTitle: true),
      body: ListView(
        children: [
          const SizedBox(height: 8),
          SwitchListTile.adaptive(
            title: const Text('悬浮窗状态栏歌词'),
            subtitle: const Text(
              '此功能需要悬浮窗权限，歌曲暂停时会自动隐藏悬浮窗歌词显示，'
              '在播放状态下且有滚动歌词的情况以方便调整歌词',
            ),
            value: enabled,
            onChanged: (value) {
              AppHaptics.lightImpact(HapticCategory.control);
              unawaited(_svc.setStatusBarMode(value));
            },
          ),
          _section('位置'),
          _slider(
            label: '左右位置',
            value: '${_svc.sblXPercent} %',
            current: _svc.sblXPercent.toDouble(),
            min: 0,
            max: 100,
            divisions: 100,
            onChanged: (v) => _svc.setSblXPercent(v.round()),
          ),
          _slider(
            label: '上下位置',
            value: '${_svc.sblYPx} px',
            current: _svc.sblYPx.toDouble(),
            min: 0,
            max: 80,
            divisions: 80,
            onChanged: (v) => _svc.setSblYPx(v.round()),
          ),
          _slider(
            label: '宽度',
            value: '${_svc.sblWidthDp} dp',
            current: _svc.sblWidthDp.toDouble(),
            min: 60,
            max: 360,
            divisions: 300,
            onChanged: (v) => _svc.setSblWidthDp(v.round()),
          ),
          _section('样式'),
          _slider(
            label: '大小',
            value: '${_svc.sblFontDp.toStringAsFixed(1)} dp',
            current: _svc.sblFontDp,
            min: 8,
            max: 24,
            divisions: 160,
            onChanged: (v) => _svc.setSblFontDp(v),
          ),
          ListTile(
            leading: const Icon(Icons.palette_outlined),
            title: const Text('选择颜色'),
            subtitle: Text('当前色号 #$hex'),
            trailing: CircleAvatar(
              backgroundColor: Color(_svc.sblColor),
              radius: 12,
            ),
            onTap: _pickColor,
          ),
          SwitchListTile.adaptive(
            title: const Text('歌词文本描边'),
            value: _svc.sblOutline,
            onChanged: (v) => unawaited(_svc.setSblOutline(v)),
          ),
          SwitchListTile.adaptive(
            title: const Text('歌词文本居左对齐'),
            subtitle: const Text('未开启时候将保持在设定的歌词宽度内居中对齐'),
            value: _svc.sblAlignLeft,
            onChanged: (v) => unawaited(_svc.setSblAlignLeft(v)),
          ),
          SwitchListTile.adaptive(
            title: const Text('状态栏歌词不显示翻译'),
            subtitle: const Text('歌词翻译通过同时间戳识别'),
            value: _svc.sblHideTranslation,
            onChanged: (v) => unawaited(_svc.setSblHideTranslation(v)),
          ),
          SwitchListTile.adaptive(
            title: const Text('在播放界面隐藏'),
            value: _svc.sblHideInPlayer,
            onChanged: (v) => unawaited(_svc.setSblHideInPlayer(v)),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
