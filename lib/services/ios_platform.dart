import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:archive/archive.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart' as share_plus;

import 'app_log.dart';
import 'desktop_platform.dart';
import 'platform_channel.dart';

/// iOS 平台通道适配：
/// - 播放器通道 `fqapp/native_player` 接到进程内 `media_kit`（与 `DesktopPlatform`
///   共用同一套播放器宿主，不调用 Windows `kernel32.dll` / `window_manager`）；
/// - 原生已实现的通道（`fqapp/secure_keys`、`fqapp/fanqie_account`、`fqapp/ios_files`、
///   `fqapp/system_tts`、`fqapp/audio_session`、`fqapp/ios_screen`）直通 iOS 原生桥；
/// - 文件导入/导出、阅读器亮屏/字体与系统分享按 iOS 能力落地。
class IosPlatform {
  IosPlatform._();
  static final instance = IosPlatform._();

  static const _iosFiles = MethodChannel('fqapp/ios_files');
  static const _iosScreen = MethodChannel('fqapp/ios_screen');
  static const _audioSession = MethodChannel('fqapp/audio_session');

  bool _initialized = false;
  bool _readerAwake = false;
  bool _playerAwake = false;
  String? _readerSession;
  Timer? _readerTimer;

  Future<void> initialize() async {
    if (!isIosPlatform || _initialized) return;
    _initialized = true;
    MediaKit.ensureInitialized();
    PlatformChannels.invoke = invoke;
    PlatformChannels.events = events;
    AppLog.i('ios-platform', 'iOS 进程内播放器与平台通道已初始化');
  }

  Stream<dynamic> events(String name) {
    switch (name) {
      case 'fqapp/native_player/events':
      case 'fqapp/reader/events':
        return DesktopPlatform.instance.events(name);
      default:
        return EventChannel(name).receiveBroadcastStream();
    }
  }

  Future<dynamic> invoke(
    String channel,
    String method,
    dynamic arguments,
  ) async {
    final args = arguments is Map ? arguments : const <dynamic, dynamic>{};
    switch (channel) {
      case 'fqapp/native_player':
        return DesktopPlatform.instance.handleNativePlayer(
          method,
          args,
          onKeepScreenOn: (on) async {
            _playerAwake = on;
            await _syncIdleTimer();
          },
          onAudioSessionPrepare: _ensureAudioSession,
        );
      case 'fqapp/reader':
        return _reader(method, args);
      case 'fqapp/library_backup':
        return _backup(method, args);
      case 'fqapp/local_books':
        if (method == 'pickBookFile') return _pickBook();
        return null;
      case 'fqapp/downloads':
        if (method == 'saveText') {
          final path = await _saveViaShareSheet(
            args['fileName'] as String,
            Uint8List.fromList(utf8.encode(args['text'] as String)),
          );
          if (path == null) {
            throw PlatformException(code: 'cancelled', message: '已取消保存');
          }
          return {'path': path, 'public': false};
        }
        return null;
      case 'fqapp/share':
        if (method == 'shareText') {
          final text = '${args['text'] ?? ''}';
          final title = '${args['title'] ?? ''}';
          if (text.isEmpty) return false;
          await share_plus.Share.share(
            text,
            subject: title.isEmpty ? null : title,
          );
          return true;
        }
        return false;
      case 'fqapp/eink-refresh':
        return false;
      case 'fqapp/volume-key':
      case 'fqapp/fair_memory':
        return null;
      case 'fqapp/player_system_ui':
        // 让 PlayerSystemUi 回落到 SystemChrome.setEnabledSystemUIMode。
        throw MissingPluginException('$channel/$method');
      default:
        return MethodChannel(channel).invokeMethod<dynamic>(method, arguments);
    }
  }

  Future<void> _syncIdleTimer() async {
    try {
      await _iosScreen.invokeMethod<void>('setKeepScreenOn', {
        'on': _readerAwake || _playerAwake,
      });
    } catch (_) {}
  }

  Future<void> _ensureAudioSession(String mode) async {
    try {
      await _audioSession.invokeMethod<void>('ensurePlayback', {'mode': mode});
    } catch (_) {}
  }

  Future<dynamic> _reader(String method, Map args) async {
    switch (method) {
      case 'start':
        _readerSession = args['session'] as String?;
        _readerTimer?.cancel();
        _readerTimer = Timer.periodic(
          const Duration(minutes: 1),
          (_) => _readerStatus(),
        );
        return _readerStatus();
      case 'setBrightness':
        return true;
      case 'keepScreenOn':
        _readerAwake = args['on'] == true;
        await _syncIdleTimer();
        return null;
      case 'stop':
      case 'suspend':
        _readerTimer?.cancel();
        _readerAwake = false;
        await _syncIdleTimer();
        return null;
      case 'setImmersive':
        return null;
      case 'deviceInfo':
        return const {'model': 'iPhone', 'manufacturer': 'Apple'};
      case 'pickFont':
        final file = await openFile(
          acceptedTypeGroups: [
            const XTypeGroup(
              label: '字体',
              extensions: ['ttf', 'otf', 'ttc'],
              uniformTypeIdentifiers: ['public.font', 'public.data'],
            ),
          ],
        );
        if (file == null) return null;
        if (await file.length() > 32 * 1024 * 1024) {
          throw PlatformException(code: 'file_size', message: '字体不能超过 32 MB');
        }
        final root = await getApplicationSupportDirectory();
        final fonts = await Directory(
          '${root.path}/fonts',
        ).create(recursive: true);
        final safe = file.name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
        final target = File(
          '${fonts.path}/${DateTime.now().microsecondsSinceEpoch}-$safe',
        );
        await File(file.path).copy(target.path);
        return {'path': target.path, 'name': file.name};
    }
    return null;
  }

  Map<String, dynamic> _readerStatus() => {
    'session': _readerSession,
    'timestamp': DateTime.now().millisecondsSinceEpoch,
    'systemBrightness': 1.0,
  };

  Future<String?> _saveViaShareSheet(String name, Uint8List bytes) {
    return _iosFiles.invokeMethod<String>('saveFile', {
      'name': name,
      'bytes': bytes,
    });
  }

  Future<Directory> _captureDirectory() async {
    final root = await getApplicationSupportDirectory();
    return Directory('${root.path}/fanqie_capture').create(recursive: true);
  }

  bool _validPart(String name) =>
      RegExp(r'^part-[0-9]+-[a-fA-F0-9-]+\.json$').hasMatch(name);

  Future<dynamic> _backup(String method, Map args) async {
    switch (method) {
      case 'saveBackup':
        return await _saveViaShareSheet(
              args['name'] as String,
              args['bytes'] as Uint8List,
            ) !=
            null;
      case 'openBackup':
        final maxBytes =
            ((args['maxBytes'] as num?)?.toInt() ?? 128 * 1024 * 1024).clamp(
              1,
              256 * 1024 * 1024,
            );
        final selected = await openFile(
          acceptedTypeGroups: [
            const XTypeGroup(
              label: '备份文件',
              extensions: ['json', 'zip'],
              uniformTypeIdentifiers: [
                'public.json',
                'public.zip-archive',
                'public.data',
              ],
            ),
          ],
        );
        if (selected == null) return null;
        if (await selected.length() > maxBytes) {
          throw PlatformException(code: 'file_size', message: '备份文件过大');
        }
        return selected.readAsBytes();
      case 'storeFanqieCapture':
        final root = await _captureDirectory();
        final temp = File('${root.path}/latest.tmp');
        await temp.writeAsBytes(args['bytes'] as Uint8List, flush: true);
        await temp.rename('${root.path}/latest.json');
        return true;
      case 'latestFanqieCapture':
        final root = await _captureDirectory();
        final file = File('${root.path}/latest.json');
        return await file.exists() ? file.readAsBytes() : null;
      case 'storeFanqieCapturePart':
        final root = await _captureDirectory();
        final random = Random.secure();
        final suffix = List.generate(
          12,
          (_) => random.nextInt(16).toRadixString(16),
        ).join();
        final name =
            'part-${DateTime.now().microsecondsSinceEpoch}-$suffix.json';
        await File(
          '${root.path}/$name',
        ).writeAsBytes(args['bytes'] as Uint8List, flush: true);
        return name;
      case 'readFanqieCapturePart':
        final name = args['name'] as String;
        if (!_validPart(name)) {
          throw PlatformException(code: 'invalid_part', message: '分卷名称无效');
        }
        final root = await _captureDirectory();
        final file = File('${root.path}/$name');
        return await file.exists() ? file.readAsBytes() : null;
      case 'exportFanqieCapture':
        final root = await _captureDirectory();
        final archive = Archive();
        final bytes = args['bytes'] as Uint8List;
        archive.addFile(ArchiveFile('capture.json', bytes.length, bytes));
        for (final name in (args['parts'] as List).cast<String>().toSet()) {
          if (!_validPart(name)) throw PlatformException(code: 'invalid_part');
          final partBytes = await File('${root.path}/$name').readAsBytes();
          archive.addFile(ArchiveFile(name, partBytes.length, partBytes));
        }
        return await _saveViaShareSheet(
              args['name'] as String,
              Uint8List.fromList(ZipEncoder().encode(archive)),
            ) !=
            null;
    }
    throw MissingPluginException(method);
  }

  Future<Map<String, dynamic>?> _pickBook() async {
    final file = await openFile(
      acceptedTypeGroups: [
        const XTypeGroup(
          label: '本地书籍',
          extensions: ['txt', 'epub'],
          uniformTypeIdentifiers: [
            'public.plain-text',
            'org.idpf.epub-container',
            'public.data',
          ],
        ),
      ],
    );
    if (file == null) return null;
    if (await file.length() > 32 * 1024 * 1024) {
      throw PlatformException(code: 'file_size', message: '书籍不能超过 32 MB');
    }
    final bytes = await file.readAsBytes();
    return {
      'name': file.name,
      'bytes': bytes,
      'byteLength': bytes.length,
      if (file.name.toLowerCase().endsWith('.txt'))
        'text': decodeDesktopText(bytes),
    };
  }
}
