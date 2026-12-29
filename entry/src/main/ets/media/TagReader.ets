import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppLog } from '../common/AppLog';

const ILST_TITLE = '\u00A9nam';
const ILST_ARTIST = '\u00A9ART';
const ILST_ALBUM = '\u00A9alb';
const ILST_LYRIC = '\u00A9lyr';

export class AudioMeta {
  title: string = '';
  artist: string = '';
  album: string = '';
  durationMs: number = -1;
  lyricText: string = '';
  coverData: Uint8Array | null = null;
  coverExt: string = 'jpg';
}

/**
 * 轻量音频标签解析：支持 ID3v2.2/2.3/2.4 (MP3)、FLAC、WAV、OGG/Opus、MP4/M4A。
 * 仅读取元数据，不做任何网络操作。
 */
export class TagReader {
  static async readMeta(uri: string, suffix: string): Promise<AudioMeta> {
    const meta = new AudioMeta();
    let file: fs.File | undefined = undefined;
    try {
      const size = (await fs.stat(uri)).size;
      if (size <= 0) {
        return meta;
      }
      file = await fs.open(uri, fs.OpenMode.READ_ONLY);
      if (suffix === 'mp3') {
        await TagReader.readMp3(file, size, meta);
      } else if (suffix === 'flac') {
        await TagReader.readFlac(file, size, meta);
      } else if (suffix === 'wav') {
        await TagReader.readWav(file, size, meta);
      } else if (suffix === 'ogg' || suffix === 'oga' || suffix === 'opus') {
        await TagReader.readOgg(file, size, meta);
      } else if (suffix === 'm4a' || suffix === 'mp4') {
        await TagReader.readMp4(file, size, meta);
      }
    } catch (error) {
      const err = error as BusinessError;
      AppLog.warn(`tag read failed, code ${err.code}, suffix ${suffix}`);
    } finally {
      if (file !== undefined) {
        try {
          await fs.close(file);
        } catch (error) {
          AppLog.warn('close file failed');
        }
      }
    }
    return meta;
  }

  private static async readAt(file: fs.File, offset: number, length: number, fileSize: number): Promise<Uint8Array> {
    const safeOffset = Math.max(0, Math.min(offset, fileSize));
    const len = Math.max(0, Math.min(length, fileSize - safeOffset));
    if (len === 0) {
      return new Uint8Array(0);
    }
    const buffer = new ArrayBuffer(len);
    await fs.read(file.fd, buffer, { offset: safeOffset });
    return new Uint8Array(buffer);
  }

  private static tagAt(bytes: Uint8Array, offset: number, len: number): string {
    let s = '';
    for (let i = 0; i < len; i++) {
      s += String.fromCharCode(bytes[offset + i]);
    }
    return s;
  }

  // ---------- 文本解码 ----------

  private static decodeUtf8(bytes: Uint8Array): string {
    if (bytes.length === 0) {
      return '';
    }
    try {
      const decoder = util.TextDecoder.create('utf-8');
      return decoder.decodeWithStream(bytes);
    } catch (error) {
      return '';
    }
  }

  private static decodeLatin1(bytes: Uint8Array): string {
    let s = '';
    for (let i = 0; i < bytes.length; i++) {
      s += String.fromCharCode(bytes[i]);
    }
    return s;
  }

  private static decodeUtf16(bytes: Uint8Array, bigEndian: boolean): string {
    let data = bytes;
    if (data.length >= 2 && data[0] === 0xFF && data[1] === 0xFE) {
      bigEndian = false;
      data = data.subarray(2);
    } else if (data.length >= 2 && data[0] === 0xFE && data[1] === 0xFF) {
      bigEndian = true;
      data = data.subarray(2);
    }
    let s = '';
    for (let i = 0; i + 1 < data.length; i += 2) {
      const code = bigEndian ? (data[i] << 8) | data[i + 1] : (data[i + 1] << 8) | data[i];
      if (code === 0) {
        break;
      }
      s += String.fromCharCode(code);
    }
    return s;
  }

  private static decodeText(bytes: Uint8Array, enc: number): string {
    if (bytes.length === 0) {
      return '';
    }
    if (enc === 1) {
      return TagReader.decodeUtf16(bytes, false);
    }
    if (enc === 2) {
      return TagReader.decodeUtf16(bytes, true);
    }
    if (enc === 3) {
      return TagReader.decodeUtf8(bytes);
    }
    return TagReader.decodeLatin1(bytes);
  }

  private static cleanText(s: string): string {
    let end = s.length;
    while (end > 0 && s.charCodeAt(end - 1) <= 0x20) {
      end -= 1;
    }
    return s.substring(0, end);
  }

  // ---------- ID3v2 ----------

  private static isFrameId(id: string): boolean {
    if (id.length === 0) {
      return false;
    }
    for (let i = 0; i < id.length; i++) {
      const c = id.charCodeAt(i);
      if (!((c >= 48 && c <= 57) || (c >= 65 && c <= 90))) {
        return false;
      }
    }
    return true;
  }

  private static deUnsync(bytes: Uint8Array): Uint8Array {
    const out: number[] = [];
    let i = 0;
    while (i < bytes.length) {
      out.push(bytes[i]);
      if (bytes[i] === 0xFF && i + 1 < bytes.length && bytes[i + 1] === 0x00) {
        i += 2;
      } else {
        i += 1;
      }
    }
    const result = new Uint8Array(out.length);
    for (let j = 0; j < out.length; j++) {
      result[j] = out[j];
    }
    return result;
  }

  private static parseId3v2(data: Uint8Array, meta: AudioMeta): number {
    if (data.length < 10 || data[0] !== 0x49 || data[1] !== 0x44 || data[2] !== 0x33) {
      return 0;
    }
    const version = data[3];
    const flags = data[5];
    const tagSize = ((data[6] & 0x7F) << 21) | ((data[7] & 0x7F) << 14) | ((data[8] & 0x7F) << 7) | (data[9] & 0x7F);
    let body = data.subarray(10, Math.min(10 + tagSize, data.length));
    if ((flags & 0x80) !== 0 && version < 4) {
      body = TagReader.deUnsync(body);
    }
    let pos = 0;
    if ((flags & 0x40) !== 0 && version >= 3 && body.length >= 4) {
      if (version === 4) {
        pos = ((body[0] & 0x7F) << 21) | ((body[1] & 0x7F) << 14) | ((body[2] & 0x7F) << 7) | (body[3] & 0x7F);
      } else {
        pos = 4 + (((body[0] & 0x7F) << 21) | ((body[1] & 0x7F) << 14) | ((body[2] & 0x7F) << 7) | (body[3] & 0x7F));
      }
    }
    const idLen = version === 2 ? 3 : 4;
    const headerLen = version === 2 ? 6 : 10;
    while (pos + headerLen <= body.length) {
      const id = TagReader.tagAt(body, pos, idLen);
      if (!TagReader.isFrameId(id)) {
        break;
      }
      let frameSize = 0;
      if (version === 2) {
        frameSize = (body[pos + 3] << 16) | (body[pos + 4] << 8) | body[pos + 5];
      } else if (version === 4) {
        frameSize = ((body[pos + 4] & 0x7F) << 21) | ((body[pos + 5] & 0x7F) << 14) | ((body[pos + 6] & 0x7F) << 7) | (body[pos + 7] & 0x7F);
      } else {
        frameSize = (body[pos + 4] << 24) | (body[pos + 5] << 16) | (body[pos + 6] << 8) | body[pos + 7];
      }
      if (frameSize <= 0 || pos + headerLen + frameSize > body.length) {
        break;
      }
      let content = body.subarray(pos + headerLen, pos + headerLen + frameSize);
      if (version === 4 && (body[pos + 9] & 0x02) !== 0) {
        content = TagReader.deUnsync(content);
      }
      TagReader.applyId3Frame(id, content, meta);
      pos += headerLen + frameSize;
    }
    return 10 + tagSize + ((flags & 0x10) !== 0 ? 10 : 0);
  }

  private static decodeTextFrame(content: Uint8Array): string {
    if (content.length <= 1) {
      return '';
    }
    return TagReader.decodeText(content.subarray(1), content[0]);
  }

  private static applyId3Frame(id: string, content: Uint8Array, meta: AudioMeta): void {
    if (id === 'TIT2' || id === 'TT2') {
      meta.title = TagReader.cleanText(TagReader.decodeTextFrame(content));
    } else if (id === 'TPE1' || id === 'TP1') {
      meta.artist = TagReader.cleanText(TagReader.decodeTextFrame(content));
    } else if (id === 'TALB' || id === 'TAL') {
      meta.album = TagReader.cleanText(TagReader.decodeTextFrame(content));
    } else if (id === 'USLT' || id === 'ULT') {
      const text = TagReader.parseUslt(content);
      if (text !== '') {
        meta.lyricText = text;
      }
    } else if (id === 'APIC') {
      TagReader.parseApic(content, meta);
    } else if (id === 'PIC') {
      TagReader.parsePic(content, meta);
    }
  }

  private static parseUslt(content: Uint8Array): string {
    if (content.length < 5) {
      return '';
    }
    const enc = content[0];
    let pos = 4;
    if (enc === 1 || enc === 2) {
      while (pos + 1 < content.length && !(content[pos] === 0 && content[pos + 1] === 0)) {
        pos += 2;
      }
      pos += 2;
    } else {
      while (pos < content.length && content[pos] !== 0) {
        pos += 1;
      }
      pos += 1;
    }
    if (pos >= content.length) {
      return '';
    }
    return TagReader.decodeText(content.subarray(pos), enc);
  }

  private static parseApic(content: Uint8Array, meta: AudioMeta): void {
    if (content.length < 4 || meta.coverData !== null) {
      return;
    }
    const enc = content[0];
    let pos = 1;
    while (pos < content.length && content[pos] !== 0) {
      pos += 1;
    }
    const mime = TagReader.decodeLatin1(content.subarray(1, pos));
    pos += 1;
    pos += 1;
    if (enc === 1 || enc === 2) {
      while (pos + 1 < content.length && !(content[pos] === 0 && content[pos + 1] === 0)) {
        pos += 2;
      }
      pos += 2;
    } else {
      while (pos < content.length && content[pos] !== 0) {
        pos += 1;
      }
      pos += 1;
    }
    if (pos >= content.length) {
      return;
    }
    meta.coverData = content.slice(pos);
    meta.coverExt = mime.indexOf('png') >= 0 ? 'png' : 'jpg';
  }

  private static parsePic(content: Uint8Array, meta: AudioMeta): void {
    if (content.length < 6 || meta.coverData !== null) {
      return;
    }
    const format = TagReader.tagAt(content, 1, 3);
    let pos = 5;
    while (pos < content.length && content[pos] !== 0) {
      pos += 1;
    }
    pos += 1;
    if (pos >= content.length) {
      return;
    }
    meta.coverData = content.slice(pos);
    meta.coverExt = format === 'PNG' ? 'png' : 'jpg';
  }

  // ---------- MP3 ----------

  private static async readMp3(file: fs.File, fileSize: number, meta: AudioMeta): Promise<void> {
    const header = await TagReader.readAt(file, 0, 10, fileSize);
    let id3Total = 0;
    if (header.length >= 10 && header[0] === 0x49 && header[1] === 0x44 && header[2] === 0x33) {
      const tagSize = ((header[6] & 0x7F) << 21) | ((header[7] & 0x7F) << 14) | ((header[8] & 0x7F) << 7) | (header[9] & 0x7F);
      const tagData = await TagReader.readAt(file, 0, 10 + tagSize, fileSize);
      id3Total = TagReader.parseId3v2(tagData, meta);
    }
    const frameData = await TagReader.readAt(file, id3Total, 16384, fileSize);
    meta.durationMs = TagReader.mp3Duration(frameData, 0, fileSize - id3Total);
  }

  private static mp3Duration(data: Uint8Array, start: number, audioBytes: number): number {
    const limit = Math.min(data.length - 4, start + 16384);
    for (let i = start; i < limit; i++) {
      if (data[i] !== 0xFF || (data[i + 1] & 0xE0) !== 0xE0) {
        continue;
      }
      const versionBits = (data[i + 1] >> 3) & 0x03;
      const layerBits = (data[i + 1] >> 1) & 0x03;
      if (versionBits === 1 || layerBits === 0) {
        continue;
      }
      const isMpeg1 = versionBits === 3;
      const bitrateIdx = (data[i + 2] >> 4) & 0x0F;
      const srIdx = (data[i + 2] >> 2) & 0x03;
      if (bitrateIdx === 0 || bitrateIdx === 15 || srIdx === 3) {
        continue;
      }
      const baseSr = srIdx === 0 ? 44100 : (srIdx === 1 ? 48000 : 32000);
      const sampleRate = isMpeg1 ? baseSr : (versionBits === 2 ? baseSr / 2 : baseSr / 4);
      const bitrateTable = isMpeg1
        ? [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        : [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0];
      const bitrate = bitrateTable[bitrateIdx] * 1000;
      const samplesPerFrame = isMpeg1 ? 1152 : 576;
      const xingOff = i + 4 + (isMpeg1 ? 17 : 9);
      if (xingOff + 12 < data.length) {
        const tag = TagReader.tagAt(data, xingOff, 4);
        if (tag === 'Xing' || tag === 'Info') {
          const xingFlags = (data[xingOff + 4] << 24) | (data[xingOff + 5] << 16) | (data[xingOff + 6] << 8) | data[xingOff + 7];
          if ((xingFlags & 0x01) !== 0) {
            const frames = (((data[xingOff + 8] << 24) | (data[xingOff + 9] << 16) | (data[xingOff + 10] << 8) | data[xingOff + 11]) >>> 0);
            if (frames > 0 && sampleRate > 0) {
              return Math.round(frames * samplesPerFrame / sampleRate * 1000);
            }
          }
        }
      }
      if (bitrate > 0 && sampleRate > 0) {
        return Math.round(audioBytes * 8 / bitrate * 1000);
      }
      return -1;
    }
    return -1;
  }

  // ---------- FLAC ----------

  private static async readFlac(file: fs.File, fileSize: number, meta: AudioMeta): Promise<void> {
    const data = await TagReader.readAt(file, 0, Math.min(fileSize, 1024 * 1024), fileSize);
    if (data.length < 8 || data[0] !== 0x66 || data[1] !== 0x4C || data[2] !== 0x61 || data[3] !== 0x43) {
      return;
    }
    let pos = 4;
    let last = false;
    while (!last && pos + 4 <= data.length) {
      const headerByte = data[pos];
      last = (headerByte & 0x80) !== 0;
      const blockType = headerByte & 0x7F;
      const blockLen = (data[pos + 1] << 16) | (data[pos + 2] << 8) | data[pos + 3];
      if (blockLen <= 0) {
        break;
      }
      const bodyStart = pos + 4;
      const bodyEnd = Math.min(bodyStart + blockLen, data.length);
      if (blockType === 0 && bodyEnd - bodyStart >= 18) {
        const sr = (data[bodyStart + 10] << 12) | (data[bodyStart + 11] << 4) | (data[bodyStart + 12] >> 4);
        const totalSamples = (data[bodyStart + 13] >> 4) * 4294967296
          + (((data[bodyStart + 13] & 0x0F) << 24) | (data[bodyStart + 14] << 16) | (data[bodyStart + 15] << 8) | data[bodyStart + 16]);
        if (sr > 0 && totalSamples > 0) {
          meta.durationMs = Math.round(totalSamples / sr * 1000);
        }
      } else if (blockType === 4) {
        TagReader.parseVorbisComment(data.subarray(bodyStart, bodyEnd), meta);
      } else if (blockType === 6) {
        TagReader.parseFlacPicture(data.subarray(bodyStart, bodyEnd), meta);
      }
      pos = bodyStart + blockLen;
    }
  }

  private static parseVorbisComment(b: Uint8Array, meta: AudioMeta): void {
    let pos = 0;
    if (b.length < 8) {
      return;
    }
    const vendorLen = b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24);
    pos = 4 + vendorLen;
    if (pos + 4 > b.length) {
      return;
    }
    const count = b[pos] | (b[pos + 1] << 8) | (b[pos + 2] << 16) | (b[pos + 3] << 24);
    pos += 4;
    for (let i = 0; i < count && pos + 4 <= b.length; i++) {
      const len = b[pos] | (b[pos + 1] << 8) | (b[pos + 2] << 16) | (b[pos + 3] << 24);
      pos += 4;
      if (len < 0 || pos + len > b.length) {
        break;
      }
      const entry = TagReader.decodeUtf8(b.subarray(pos, pos + len));
      pos += len;
      const eq = entry.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const key = entry.substring(0, eq).toUpperCase();
      const value = entry.substring(eq + 1);
      if (key === 'TITLE' && meta.title === '') {
        meta.title = value;
      } else if ((key === 'ARTIST' || key === 'ALBUMARTIST') && meta.artist === '') {
        meta.artist = value;
      } else if (key === 'ALBUM' && meta.album === '') {
        meta.album = value;
      } else if ((key === 'LYRICS' || key === 'UNSYNCEDLYRICS') && meta.lyricText === '') {
        meta.lyricText = value;
      }
    }
  }

  private static parseFlacPicture(b: Uint8Array, meta: AudioMeta): void {
    let pos = 4;
    if (b.length < 32 || meta.coverData !== null) {
      return;
    }
    const mimeLen = (b[pos] << 24) | (b[pos + 1] << 16) | (b[pos + 2] << 8) | b[pos + 3];
    pos += 4;
    if (mimeLen < 0 || pos + mimeLen > b.length) {
      return;
    }
    const mime = TagReader.decodeLatin1(b.subarray(pos, pos + mimeLen));
    pos += mimeLen;
    const descLen = (b[pos] << 24) | (b[pos + 1] << 16) | (b[pos + 2] << 8) | b[pos + 3];
    pos += 4 + descLen + 16;
    if (pos + 4 > b.length) {
      return;
    }
    const dataLen = (b[pos] << 24) | (b[pos + 1] << 16) | (b[pos + 2] << 8) | b[pos + 3];
    pos += 4;
    if (dataLen <= 0 || pos + dataLen > b.length) {
      return;
    }
    meta.coverData = b.slice(pos, pos + dataLen);
    meta.coverExt = mime.indexOf('png') >= 0 ? 'png' : 'jpg';
  }

  // ---------- WAV ----------

  private static async readWav(file: fs.File, fileSize: number, meta: AudioMeta): Promise<void> {
    const data = await TagReader.readAt(file, 0, Math.min(fileSize, 1024 * 1024), fileSize);
    if (data.length < 12) {
      return;
    }
    if (TagReader.tagAt(data, 0, 4) !== 'RIFF' || TagReader.tagAt(data, 8, 4) !== 'WAVE') {
      return;
    }
    let pos = 12;
    let byteRate = 0;
    while (pos + 8 <= data.length) {
      const chunkId = TagReader.tagAt(data, pos, 4);
      const chunkSize = data[pos + 4] | (data[pos + 5] << 8) | (data[pos + 6] << 16) | (data[pos + 7] << 24);
      if (chunkId === 'fmt ' && pos + 24 <= data.length) {
        byteRate = data[pos + 16] | (data[pos + 17] << 8) | (data[pos + 18] << 16) | (data[pos + 19] << 24);
      } else if (chunkId === 'data') {
        if (byteRate > 0 && chunkSize > 0) {
          meta.durationMs = Math.round(chunkSize / byteRate * 1000);
        }
      } else if (chunkId === 'ID3 ' || chunkId === 'id3 ') {
        const chunkBody = data.subarray(pos + 8, Math.min(pos + 8 + chunkSize, data.length));
        TagReader.parseId3v2(chunkBody, meta);
      }
      if (chunkSize < 0) {
        break;
      }
      pos += 8 + chunkSize + (chunkSize & 1);
    }
  }

  // ---------- OGG / Opus ----------

  private static async readOgg(file: fs.File, fileSize: number, meta: AudioMeta): Promise<void> {
    const head = await TagReader.readAt(file, 0, Math.min(fileSize, 512 * 1024), fileSize);
    if (head.length < 28 || head[0] !== 0x4F || head[1] !== 0x67 || head[2] !== 0x67 || head[3] !== 0x53) {
      return;
    }
    const segCount = head[26];
    let page0Len = 27 + segCount;
    for (let i = 0; i < segCount; i++) {
      page0Len += head[27 + i];
    }
    let sampleRate = 0;
    let isOpus = false;
    const packet0 = head.subarray(27 + segCount, Math.min(page0Len, head.length));
    if (packet0.length > 7) {
      const magic = TagReader.tagAt(packet0, 0, 7);
      if (magic === '\u0001vorbis' && packet0.length >= 16) {
        sampleRate = packet0[12] | (packet0[13] << 8) | (packet0[14] << 16) | (packet0[15] << 24);
      } else if (TagReader.tagAt(packet0, 0, 8) === 'OpusHead') {
        isOpus = true;
      }
    }
    const page2Start = page0Len;
    if (page2Start + 28 <= head.length) {
      const segCount2 = head[page2Start + 26];
      const packetStart = page2Start + 27 + segCount2;
      if (packetStart + 8 <= head.length) {
        const magic2 = TagReader.tagAt(head, packetStart, 7);
        if (magic2 === '\u0003vorbis') {
          TagReader.parseVorbisComment(head.subarray(packetStart + 7), meta);
        } else if (TagReader.tagAt(head, packetStart, 8) === 'OpusTags') {
          TagReader.parseVorbisComment(head.subarray(packetStart + 8), meta);
        }
      }
    }
    const tail = await TagReader.readAt(file, Math.max(0, fileSize - 65536), 65536, fileSize);
    for (let i = tail.length - 27; i >= 0; i--) {
      if (tail[i] === 0x4F && tail[i + 1] === 0x67 && tail[i + 2] === 0x67 && tail[i + 3] === 0x53 && tail[i + 4] === 0x00) {
        const granule = tail[i + 6] | (tail[i + 7] << 8) | (tail[i + 8] << 16) | (tail[i + 9] << 24);
        const rate = isOpus ? 48000 : sampleRate;
        if (granule > 0 && rate > 0) {
          meta.durationMs = Math.round(granule / rate * 1000);
        }
        break;
      }
    }
  }

  // ---------- MP4 / M4A ----------

  private static async readMp4(file: fs.File, fileSize: number, meta: AudioMeta): Promise<void> {
    let pos = 0;
    let guard = 0;
    while (pos + 8 <= fileSize && guard < 64) {
      guard += 1;
      const header = await TagReader.readAt(file, pos, 16, fileSize);
      if (header.length < 8) {
        return;
      }
      let size = ((header[0] << 24) | (header[1] << 16) | (header[2] << 8) | header[3]) >>> 0;
      const type = TagReader.tagAt(header, 4, 4);
      if (size === 1) {
        size = 0;
      }
      if (size === 0) {
        size = fileSize - pos;
      }
      if (size < 8) {
        return;
      }
      if (type === 'moov') {
        const moov = await TagReader.readAt(file, pos, Math.min(size, 8 * 1024 * 1024), fileSize);
        TagReader.mp4Walk(moov, 0, moov.length, meta);
        return;
      }
      pos += size;
    }
  }

  private static mp4Walk(data: Uint8Array, start: number, end: number, meta: AudioMeta): void {
    let pos = start;
    while (pos + 8 <= end) {
      let size = ((data[pos] << 24) | (data[pos + 1] << 16) | (data[pos + 2] << 8) | data[pos + 3]) >>> 0;
      const type = TagReader.tagAt(data, pos + 4, 4);
      if (size === 0) {
        size = end - pos;
      }
      if (size < 8 || pos + size > end) {
        break;
      }
      if (type === 'mvhd') {
        TagReader.parseMvhd(data.subarray(pos + 8, pos + size), meta);
      } else if (type === 'moov' || type === 'udta' || type === 'trak' || type === 'mdia') {
        TagReader.mp4Walk(data, pos + 8, pos + size, meta);
      } else if (type === 'meta') {
        TagReader.mp4Walk(data, pos + 12, pos + size, meta);
      } else if (type === 'ilst') {
        TagReader.parseIlst(data, pos + 8, pos + size, meta);
      }
      pos += size;
    }
  }

  private static parseMvhd(body: Uint8Array, meta: AudioMeta): void {
    if (body.length < 4) {
      return;
    }
    const version = body[0];
    if (version === 1) {
      if (body.length < 28) {
        return;
      }
      const timescale = body[20] | (body[21] << 8) | (body[22] << 16) | (body[23] << 24);
      const duration = body[24] | (body[25] << 8) | (body[26] << 16) | (body[27] << 24);
      if (timescale > 0 && duration > 0) {
        meta.durationMs = Math.round(duration / timescale * 1000);
      }
    } else {
      if (body.length < 20) {
        return;
      }
      const timescale = body[12] | (body[13] << 8) | (body[14] << 16) | (body[15] << 24);
      const duration = body[16] | (body[17] << 8) | (body[18] << 16) | (body[19] << 24);
      if (timescale > 0 && duration > 0) {
        meta.durationMs = Math.round(duration / timescale * 1000);
      }
    }
  }

  private static parseIlst(data: Uint8Array, start: number, end: number, meta: AudioMeta): void {
    let pos = start;
    while (pos + 8 <= end) {
      let size = ((data[pos] << 24) | (data[pos + 1] << 16) | (data[pos + 2] << 8) | data[pos + 3]) >>> 0;
      const name = TagReader.tagAt(data, pos + 4, 4);
      if (size === 0) {
        size = end - pos;
      }
      if (size < 8 || pos + size > end) {
        break;
      }
      let p2 = pos + 8;
      while (p2 + 8 <= pos + size) {
        const s2 = ((data[p2] << 24) | (data[p2 + 1] << 16) | (data[p2 + 2] << 8) | data[p2 + 3]) >>> 0;
        const t2 = TagReader.tagAt(data, p2 + 4, 4);
        if (s2 < 8 || p2 + s2 > pos + size) {
          break;
        }
        if (t2 === 'data' && s2 >= 16) {
          const dataType = ((data[p2 + 8] & 0xFF) << 16) | ((data[p2 + 9] & 0xFF) << 8) | (data[p2 + 10] & 0xFF);
          const payload = data.subarray(p2 + 16, p2 + s2);
          TagReader.applyIlstValue(name, dataType, payload, meta);
        }
        p2 += s2;
      }
      pos += size;
    }
  }

  private static applyIlstValue(name: string, dataType: number, payload: Uint8Array, meta: AudioMeta): void {
    if (name === ILST_TITLE) {
      meta.title = TagReader.decodeUtf8(payload);
    } else if (name === ILST_ARTIST) {
      meta.artist = TagReader.decodeUtf8(payload);
    } else if (name === ILST_ALBUM) {
      meta.album = TagReader.decodeUtf8(payload);
    } else if (name === ILST_LYRIC) {
      meta.lyricText = TagReader.decodeUtf8(payload);
    } else if (name === 'covr' && payload.length > 0 && meta.coverData === null) {
      meta.coverData = payload.slice();
      meta.coverExt = dataType === 14 ? 'png' : 'jpg';
    }
  }
}
