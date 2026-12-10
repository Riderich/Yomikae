import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:retry/retry.dart';

import '../enum/config_enum.dart';
import '../network/eh_request.dart';
import '../utils/toast_util.dart';
import '../utils/version_util.dart';
import '../widget/update_dialog.dart';
import 'local_config_service.dart';
import 'log.dart';

AppReleaseService appReleaseService = AppReleaseService();

class AppReleaseAsset {
  final String name;
  final String url;
  final int size;

  const AppReleaseAsset({required this.name, required this.url, required this.size});
}

/// A published GitHub release of this app.
class AppRelease {
  /// e.g. v8.2.7
  final String tag;
  final String notes;
  final String pageUrl;
  final List<AppReleaseAsset> assets;

  const AppRelease({required this.tag, required this.notes, required this.pageUrl, required this.assets});

  /// e.g. 8.2.7
  String get version => tag.replaceFirst('v', '').split('+')[0];

  /// File name -> SHA-256, from the "hash  file" lines the release notes list.
  Map<String, String> get checksums {
    final Map<String, String> result = {};
    for (final RegExpMatch m in RegExp(r'^([0-9a-fA-F]{64})\s+\*?(\S+)\s*$', multiLine: true).allMatches(notes)) {
      result[m.group(2)!] = m.group(1)!.toLowerCase();
    }
    return result;
  }
}

/// Checks GitHub for a newer release and, on Android, downloads the APK for
/// this device and hands it to the system installer.
class AppReleaseService {
  static const String repository = 'Riderich/Yomikae';
  static const MethodChannel _channel = MethodChannel('top.jtmonster.jhentai.app_update');

  bool get canInstallInApp => GetPlatform.isAndroid;

  Future<String> currentVersion() async => (await PackageInfo.fromPlatform()).version.trim();

  Future<AppRelease> fetchLatestRelease() {
    return retry(
      () => ehRequest.get(url: 'https://api.github.com/repos/$repository/releases/latest', parser: _parseRelease),
      maxAttempts: 3,
      retryIf: (e) => e is DioException,
    );
  }

  static AppRelease _parseRelease(Headers headers, dynamic data) {
    final Map release = data as Map;
    return AppRelease(
      tag: (release['tag_name'] as String).trim(),
      notes: (release['body'] as String?) ?? '',
      pageUrl: release['html_url'] as String,
      assets: ((release['assets'] as List?) ?? [])
          .map((a) => AppReleaseAsset(name: a['name'] as String, url: a['browser_download_url'] as String, size: (a['size'] as num).toInt()))
          .toList(),
    );
  }

  /// Looks for a newer release. At launch ([manual] false) it stays quiet
  /// unless there is one the user has not dismissed; from the settings it
  /// also says when the app is up to date or the check failed.
  Future<void> checkForUpdate({bool manual = false}) async {
    final AppRelease release;
    try {
      release = await fetchLatestRelease();
    } catch (e) {
      log.info('Check update failed: $e');
      if (manual) {
        toast('checkUpdateFailed'.tr);
      }
      return;
    }

    final String current = await currentVersion();
    log.info('Latest version: [${release.tag}], current version: [$current]');
    if (compareVersion('v$current', 'v${release.version}') >= 0) {
      if (manual) {
        toast('alreadyLatestVersion'.trParams({'version': current}));
      }
      return;
    }

    if (!manual) {
      final String? dismissed = await localConfigService.read(configKey: ConfigEnum.dismissVersion);
      if (dismissed == release.tag) {
        return;
      }
    }

    SchedulerBinding.instance.addPostFrameCallback((_) {
      Get.dialog(UpdateDialog(currentVersion: current, release: release));
    });
  }

  Future<void> dismiss(AppRelease release) {
    return localConfigService.write(configKey: ConfigEnum.dismissVersion, value: release.tag);
  }

  /// The APK built for this device's CPU, best match first, or null.
  Future<AppReleaseAsset?> apkForThisDevice(AppRelease release) async {
    if (!GetPlatform.isAndroid) {
      return null;
    }
    final List<String> abis = (await DeviceInfoPlugin().androidInfo).supportedAbis;
    for (final String abi in abis) {
      final AppReleaseAsset? asset = release.assets.firstWhereOrNull((a) => a.name.endsWith('-$abi.apk'));
      if (asset != null) {
        return asset;
      }
    }
    return null;
  }

  /// Downloads [asset] into the cache and checks it against the size GitHub
  /// reports and the checksum in the release notes, when they list one.
  Future<File> download(
    AppRelease release,
    AppReleaseAsset asset, {
    ProgressCallback? onProgress,
    CancelToken? cancelToken,
  }) async {
    final Directory dir = Directory(join((await getTemporaryDirectory()).path, 'app_update'));
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
    await dir.create(recursive: true);

    final File file = File(join(dir.path, asset.name));
    await ehRequest.download(url: asset.url, path: file.path, onReceiveProgress: onProgress, cancelToken: cancelToken);

    final int size = await file.length();
    if (asset.size > 0 && size != asset.size) {
      await file.delete();
      throw StateError('updateFileBroken'.tr);
    }
    final String? expected = release.checksums[asset.name] ?? await _checksumFromSumsFile(release, asset.name);
    if (expected != null) {
      final String actual = (await sha256.bind(file.openRead()).first).toString();
      if (actual != expected) {
        await file.delete();
        log.error('Update checksum mismatch for ${asset.name}: expected $expected, got $actual');
        throw StateError('updateFileBroken'.tr);
      }
    }
    log.info('Update downloaded: ${file.path}');
    return file;
  }

  /// The checksum of [fileName] from the SHA256SUMS.txt that automated
  /// releases attach, or null when there is none.
  Future<String?> _checksumFromSumsFile(AppRelease release, String fileName) async {
    final AppReleaseAsset? sums = release.assets.firstWhereOrNull((a) => a.name == 'SHA256SUMS.txt');
    if (sums == null) {
      return null;
    }
    final String text = await ehRequest.get(
      url: sums.url,
      options: Options(responseType: ResponseType.plain),
      parser: (Headers headers, dynamic data) => data.toString(),
    );
    return AppRelease(tag: release.tag, notes: text, pageUrl: release.pageUrl, assets: const []).checksums[fileName];
  }

  /// Opens the system installer for [apk]. Returns false when Android first
  /// needs the user to allow this app to install apps; its settings page is
  /// opened for that, and installing can be tried again afterwards.
  Future<bool> install(File apk) async {
    final String? result = await _channel.invokeMethod<String>('installApk', {'path': apk.path});
    return result == 'started';
  }
}
