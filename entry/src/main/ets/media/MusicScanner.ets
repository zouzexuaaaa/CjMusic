import { fileIo as fs, picker, fileShare } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { LibraryRepository } from '../data/LibraryRepository';
import { TagReader } from './TagReader';
import { Song, FolderInfo } from '../model/Song';
import { AppLog } from '../common/AppLog';

export class ScanProgress {
  done: number = 0;
  total: number = 0;
}

export class ScanResult {
  added: number = 0;
  updated: number = 0;
  unchanged: number = 0;
  duplicates: number = 0;
  failed: number = 0;
  total: number = 0;
}

/**
 * 本地音乐扫描：用户授权文件夹 → 持久化授权 → 递归扫描 → 标签解析入库。
 * 增量策略：URI + size + mtime 未变则跳过；文件消失则从库中移除。
 */
export class MusicScanner {
  static readonly AUDIO_SUFFIXES: string[] = ['mp3', 'flac', 'aac', 'wav', 'ogg', 'm4a', 'oga', 'opus'];

  static async pickAndAddFolders(context: common.Context): Promise<FolderInfo[]> {
    const options = new picker.DocumentSelectOptions();
    options.selectMode = picker.DocumentSelectMode.FOLDER;
    options.maxSelectNumber = 9;
    const documentPicker = new picker.DocumentViewPicker();
    const uris: string[] = await documentPicker.select(options);
    const added: FolderInfo[] = [];
    for (const uri of uris) {
      const name = MusicScanner.folderNameOf(uri);
      try {
        const policy: fileShare.PolicyInfo = { uri: uri, operationMode: fileShare.OperationMode.READ_MODE };
        const policies: fileShare.PolicyInfo[] = [policy];
        await fileShare.persistPermission(policies);
      } catch (error) {
        const err = error as BusinessError;
        AppLog.warn(`persist grant failed, code ${err.code}`);
      }
      await LibraryRepository.addFolder(context, uri, name);
      const info = new FolderInfo();
      info.uri = uri;
      info.name = name;
      added.push(info);
    }
    return added;
  }

  private static lastSegment(uri: string): string {
    const idx = uri.lastIndexOf('/');
    let name = idx >= 0 ? uri.substring(idx + 1) : uri;
    try {
      name = decodeURIComponent(name);
    } catch (error) {
      // 保留原始名称
    }
    return name;
  }

  static folderNameOf(uri: string): string {
    const name = MusicScanner.lastSegment(uri);
    return name === '' ? '文件夹' : name;
  }

  static fileNameOf(uri: string): string {
    return MusicScanner.lastSegment(uri);
  }

  static titleFromName(fileName: string): string {
    const dot = fileName.lastIndexOf('.');
    const base = dot > 0 ? fileName.substring(0, dot) : fileName;
    let start = 0;
    while (start < base.length && base.charCodeAt(start) >= 48 && base.charCodeAt(start) <= 57) {
      start += 1;
    }
    if (start > 0 && start < base.length
      && (base.charAt(start) === ' ' || base.charAt(start) === '-' || base.charAt(start) === '.' || base.charAt(start) === '_')) {
      return base.substring(start + 1).trim();
    }
    return base.trim();
  }

  private static suffixOf(uri: string): string {
    const name = MusicScanner.fileNameOf(uri);
    const dot = name.lastIndexOf('.');
    if (dot < 0 || dot === name.length - 1) {
      return '';
    }
    return name.substring(dot + 1).toLowerCase();
  }

  private static matchFolder(fileUri: string, folderUris: string[]): string {
    let best = '';
    for (const folderUri of folderUris) {
      if (fileUri.startsWith(folderUri) && folderUri.length > best.length) {
        best = folderUri;
      }
    }
    return best;
  }

  private static async listFilesDeep(folderUri: string): Promise<string[]> {
    const out: string[] = [];
    let listPath = folderUri;
    if (folderUri.startsWith('file://')) {
      try {
        const dir = fs.openSync(folderUri, fs.OpenMode.READ_ONLY);
        listPath = dir.path;
        fs.closeSync(dir);
      } catch (error) {
        const err = error as BusinessError;
        AppLog.warn(`open folder failed, code ${err.code}, uri ${folderUri}`);
        return out;
      }
    }
    let names: string[] = [];
    try {
      names = await fs.listFile(listPath, { recursion: true });
    } catch (error) {
      const err = error as BusinessError;
      AppLog.warn(`list folder failed, code ${err.code}, uri ${folderUri}`);
      return out;
    }
    const base = folderUri.endsWith('/') ? folderUri.substring(0, folderUri.length - 1) : folderUri;
    for (const name of names) {
      if (name.indexOf('://') >= 0) {
        out.push(name);
      } else if (name.startsWith('/')) {
        out.push(`${base}${name}`);
      } else {
        out.push(`${base}/${name}`);
      }
    }
    return out;
  }

  static async scanAll(context: common.Context, onProgress: (progress: ScanProgress) => void): Promise<ScanResult> {
    const result = new ScanResult();
    const folderUris = await LibraryRepository.getFolderUris(context);
    AppLog.info(`scanAll start, ${folderUris.length} folders`);
    if (folderUris.length === 0) {
      return result;
    }
    const coverDir = `${context.filesDir}/covers`;
    try {
      if (!fs.accessSync(coverDir)) {
        fs.mkdirSync(coverDir, true);
      }
    } catch (error) {
      AppLog.warn('create cover dir failed');
    }
    const existing = await LibraryRepository.getAllSongMetas(context);
    const progress = new ScanProgress();
    const candidates: string[] = [];
    const listedFolders: string[] = [];
    for (const folderUri of folderUris) {
      const files = await MusicScanner.listFilesDeep(folderUri);
      if (files.length > 0) {
        listedFolders.push(folderUri);
      }
      for (const file of files) {
        candidates.push(file);
      }
    }
    const audioFiles: string[] = [];
    for (const file of candidates) {
      if (MusicScanner.AUDIO_SUFFIXES.indexOf(MusicScanner.suffixOf(file)) >= 0) {
        audioFiles.push(file);
      }
    }
    result.total = audioFiles.length;
    progress.total = audioFiles.length;
    const seen = new Set<string>();
    const keepByFolder = new Map<string, string[]>();
    let done = 0;
    for (const fileUri of audioFiles) {
      done += 1;
      progress.done = done;
      const folderUri = MusicScanner.matchFolder(fileUri, folderUris);
      const keepList = keepByFolder.get(folderUri);
      if (keepList !== undefined) {
        keepList.push(fileUri);
      } else {
        keepByFolder.set(folderUri, [fileUri]);
      }
      try {
        const stat = fs.statSync(fileUri);
        const mtime = Math.floor(stat.mtime);
        const prev = existing.get(fileUri);
        if (prev !== undefined && prev.size === stat.size && prev.mtime === mtime) {
          result.unchanged += 1;
        } else {
          const suffix = MusicScanner.suffixOf(fileUri);
          const meta = await TagReader.readMeta(fileUri, suffix);
          const song = new Song();
          song.uri = fileUri;
          song.folderUri = folderUri;
          song.fileName = MusicScanner.fileNameOf(fileUri);
          song.title = meta.title !== '' ? meta.title : MusicScanner.titleFromName(song.fileName);
          song.artist = meta.artist !== '' ? meta.artist : '未知艺术家';
          song.album = meta.album !== '' ? meta.album : '未知专辑';
          song.durationMs = meta.durationMs;
          song.size = stat.size;
          song.mtime = mtime;
          song.suffix = suffix;
          song.hasLyric = meta.lyricText !== '' || MusicScanner.hasSidecarLrc(fileUri);
          if (meta.coverData !== null) {
            song.coverPath = MusicScanner.saveCover(coverDir, fileUri, meta.coverData, meta.coverExt);
          }
          const dedupeKey = `${song.title}|${song.artist}|${song.size}`;
          if (seen.has(dedupeKey)) {
            result.duplicates += 1;
          } else {
            seen.add(dedupeKey);
            const id = await LibraryRepository.upsertSong(context, song);
            if (id >= 0) {
              result.added += 1;
            } else {
              result.updated += 1;
            }
          }
        }
      } catch (error) {
        result.failed += 1;
      }
      if (done % 8 === 0) {
        onProgress(progress);
        await MusicScanner.yieldTick();
      }
    }
    onProgress(progress);
    for (const folderUri of listedFolders) {
      const keep = keepByFolder.get(folderUri);
      const keepList = keep !== undefined ? keep : [];
      await LibraryRepository.deleteFolderSongsExcept(context, folderUri, keepList);
    }
    return result;
  }

  private static hasSidecarLrc(fileUri: string): boolean {
    const dot = fileUri.lastIndexOf('.');
    if (dot < 0) {
      return false;
    }
    const lrcUri = `${fileUri.substring(0, dot)}.lrc`;
    try {
      fs.statSync(lrcUri);
      return true;
    } catch (error) {
      return false;
    }
  }

  private static saveCover(coverDir: string, fileUri: string, data: Uint8Array, ext: string): string {
    let hash = 0;
    for (let i = 0; i < fileUri.length; i++) {
      hash = (hash * 31 + fileUri.charCodeAt(i)) % 2147483647;
    }
    const path = `${coverDir}/c${hash}.${ext}`;
    try {
      if (!fs.accessSync(path)) {
        const file = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
        fs.writeSync(file.fd, data.buffer);
        fs.closeSync(file);
      }
      return path;
    } catch (error) {
      return '';
    }
  }

  private static yieldTick(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, 0);
    });
  }
}
