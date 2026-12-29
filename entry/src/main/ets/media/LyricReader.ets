import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { Song } from '../model/Song';
import { TagReader } from './TagReader';
import { LyricLine, Lyrics } from './Lyrics';

export class LyricReader {
  static async read(song: Song): Promise<LyricLine[]> {
    if (song.onlineMid !== '') {
      return [];
    }
    const base = song.uri.substring(0, song.uri.lastIndexOf('.'));
    // 每次打开时检查外置歌词，即使音频本身没有变化也可添加或替换 .lrc。
    for (const ext of ['.lrc', '.LRC']) {
      let file: fs.File | undefined;
      try {
        file = await fs.open(base + ext, fs.OpenMode.READ_ONLY);
        const size = (await fs.stat(file.fd)).size;
        if (size <= 0 || size > 1024 * 1024) {
          continue;
        }
        const buffer = new ArrayBuffer(size);
        const read = await fs.read(file.fd, buffer);
        const data = new Uint8Array(buffer, 0, read);
        const encoding = data[0] === 255 && data[1] === 254 ? 'utf-16le' :
          (data[0] === 254 && data[1] === 255 ? 'utf-16be' : 'utf-8');
        let text = util.TextDecoder.create(encoding).decodeToString(data);
        if (text.indexOf('\uFFFD') >= 0 && encoding === 'utf-8') {
          text = util.TextDecoder.create('gb18030').decodeToString(data);
        }
        const lines = Lyrics.parse(text);
        if (lines.length > 0) {
          return lines;
        }
      } catch {
        // 无同名歌词时回退到内嵌标签。
      } finally {
        if (file !== undefined) {
          await fs.close(file);
        }
      }
    }
    return song.hasLyric ? Lyrics.parse((await TagReader.readMeta(song.uri, song.suffix)).lyricText) : [];
  }
}
