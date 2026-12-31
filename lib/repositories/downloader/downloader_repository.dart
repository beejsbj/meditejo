import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:medito/providers/library/library_providers.dart'
    show libraryDatabaseProvider;
import 'package:medito/services/download_service.dart';
import 'package:medito/services/library/feed_identity.dart'
    show deleteEpisodeDownloads, episodeFileId, previousEpisodeDownload;
import 'package:medito/services/library/lib_ids.dart' show isLibTrackId;
import 'package:path_provider/path_provider.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'downloader_repository.g.dart';

abstract class DownloaderRepository {
  Future<void> downloadFile(
    String url, {
    required String fileName,
    void Function(int, int)? onReceiveProgress,
  });

  Future<String?> getDownloadedFile(String fileName);

  Future<void> deleteDownloadedFile(String fileName);

  Future<bool> isFileDownloaded(String name);
}

class DownloaderRepositoryImpl extends DownloaderRepository {
  final DownloadService _downloadService;
  final Ref ref;

  DownloaderRepositoryImpl({required this.ref})
    : _downloadService = DownloadService();

  // Recording a format change needs to know whether this exact filename
  // exists. A fallback filename must never replace the original record.
  @override
  Future<bool> isFileDownloaded(String name) async {
    var file = await getApplicationDocumentsDirectory();
    var savePath = '${file.path}/$name';

    return await File(savePath).exists();
  }

  @override
  Future<void> downloadFile(
    String url, {
    required String fileName,
    void Function(int, int)? onReceiveProgress,
  }) async {
    if (await getDownloadedFile(fileName) != null) return;
    final directory = await getApplicationDocumentsDirectory();
    await _downloadService.downloadFile(
      url,
      '${directory.path}/$fileName',
      onProgress: onReceiveProgress,
    );
  }

  @override
  Future<void> deleteDownloadedFile(String fileName) async {
    if (kIsWeb || fileName.contains('/') || fileName.contains(r'\')) return;
    if (isLibTrackId(fileName)) {
      final db = ref.read(libraryDatabaseProvider);
      final directory = await getApplicationDocumentsDirectory();
      return deleteEpisodeDownloads(db, directory, fileName);
    }
    final path = await getDownloadedFile(fileName);
    if (path != null) await File(path).delete();
  }

  @override
  Future<String?> getDownloadedFile(String fileName) async {
    if (kIsWeb) return null;
    final db = episodeFileId(fileName) == null
        ? null
        : ref.read(libraryDatabaseProvider);
    final directory = await getApplicationDocumentsDirectory();
    final file = File('${directory.path}/$fileName');
    if (await file.exists()) return file.path;
    if (db == null) return null;
    return previousEpisodeDownload(db, directory, fileName);
  }
}

@riverpod
DownloaderRepository downloaderRepository(Ref ref) {
  return DownloaderRepositoryImpl(ref: ref);
}
