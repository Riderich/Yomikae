import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:jhentai/src/service/app_release_service.dart';
import 'package:jhentai/src/service/log.dart';
import 'package:jhentai/src/utils/route_util.dart';
import 'package:url_launcher/url_launcher_string.dart';

/// A newer release: what changed, and on Android a button that downloads the
/// right APK and opens the installer; elsewhere a link to the release page.
class UpdateDialog extends StatefulWidget {
  final String currentVersion;
  final AppRelease release;

  const UpdateDialog({Key? key, required this.currentVersion, required this.release}) : super(key: key);

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  AppReleaseAsset? _apk;
  CancelToken? _cancelToken;
  double? _progress;
  File? _downloaded;
  String? _message;

  bool get _downloading => _cancelToken != null;

  @override
  void initState() {
    super.initState();
    appReleaseService.apkForThisDevice(widget.release).then((apk) {
      if (mounted) {
        setState(() => _apk = apk);
      }
    });
  }

  @override
  void dispose() {
    _cancelToken?.cancel();
    super.dispose();
  }

  Future<void> _downloadAndInstall() async {
    final CancelToken token = CancelToken();
    setState(() {
      _cancelToken = token;
      _progress = 0;
      _message = null;
    });
    try {
      final File file = await appReleaseService.download(
        widget.release,
        _apk!,
        cancelToken: token,
        onProgress: (received, total) {
          final int expected = total > 0 ? total : _apk!.size;
          if (mounted && expected > 0) {
            setState(() => _progress = received / expected);
          }
        },
      );
      if (!mounted) {
        return;
      }
      setState(() {
        _downloaded = file;
        _cancelToken = null;
      });
      await _install();
    } catch (e) {
      if (token.isCancelled || !mounted) {
        return;
      }
      log.error('Download update failed', e);
      setState(() {
        _cancelToken = null;
        _progress = null;
        _message = '${'updateDownloadFailed'.tr}: ${e is DioException ? e.message ?? e.type.name : e}';
      });
    }
  }

  Future<void> _install() async {
    try {
      final bool started = await appReleaseService.install(_downloaded!);
      if (mounted) {
        setState(() => _message = started ? 'updateInstallerOpened'.tr : 'updateAllowInstallHint'.tr);
      }
    } catch (e) {
      log.error('Open installer failed', e);
      if (mounted) {
        setState(() => _message = '${'updateInstallFailed'.tr}: $e');
      }
    }
  }

  void _cancel() {
    _cancelToken?.cancel();
    setState(() {
      _cancelToken = null;
      _progress = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final String notes = _readableNotes(widget.release.notes);
    return AlertDialog(
      title: Text('availableUpdate'.tr),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${'CurrentVersion'.tr}: ${widget.currentVersion}'),
            const SizedBox(height: 4),
            Text('${'LatestVersion'.tr}: ${widget.release.version}', style: const TextStyle(fontWeight: FontWeight.bold)),
            if (notes.isNotEmpty) ...[
              const SizedBox(height: 12),
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: SingleChildScrollView(child: SelectableText(notes, style: Theme.of(context).textTheme.bodySmall)),
                ),
              ),
            ],
            if (_downloading) ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(value: _progress),
              const SizedBox(height: 6),
              Text('updateDownloading'.trParams({'percent': ((_progress ?? 0) * 100).toStringAsFixed(0)})),
            ],
            if (_message != null) ...[
              const SizedBox(height: 12),
              Text(_message!, style: TextStyle(color: Theme.of(context).colorScheme.primary)),
            ],
          ],
        ),
      ),
      actions: _downloading
          ? [TextButton(onPressed: _cancel, child: Text('cancel'.tr))]
          : [
              TextButton(
                child: Text('updateSkipVersion'.tr),
                onPressed: () {
                  appReleaseService.dismiss(widget.release);
                  backRoute();
                },
              ),
              TextButton(child: Text('updateLater'.tr), onPressed: backRoute),
              if (_downloaded != null)
                FilledButton(onPressed: _install, child: Text('updateInstall'.tr))
              else if (appReleaseService.canInstallInApp && _apk != null)
                FilledButton(onPressed: _downloadAndInstall, child: Text('updateDownloadAndInstall'.tr))
              else
                FilledButton(
                  child: Text('updateOpenReleasePage'.tr),
                  onPressed: () {
                    backRoute();
                    launchUrlString(widget.release.pageUrl, mode: LaunchMode.externalApplication);
                  },
                ),
            ],
      actionsPadding: const EdgeInsets.only(left: 16, right: 16, top: 8, bottom: 12),
    );
  }

  /// The release notes up to the download table and checksums (the app picks
  /// the file itself), with the heaviest Markdown taken out.
  static String _readableNotes(String notes) {
    String text = notes;
    for (final String heading in ['## 下载哪个', '## SHA-256']) {
      final int at = text.indexOf(heading);
      if (at >= 0) {
        text = text.substring(0, at);
      }
    }
    return text
        .replaceAll(RegExp(r'^#{1,6}\s*', multiLine: true), '')
        .replaceAll('**', '')
        .replaceAll('`', '')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }
}
