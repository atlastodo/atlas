/**
 * The attachment blob format: a file encrypted under its own key (AEK) in fixed-size chunks, so
 * no client ever holds the whole file.
 *
 * ```text
 * bytes 0..8     magic "ATLSBLOB"
 * byte  8        format version (2)
 * bytes 9..13    chunk size, u32 big-endian (64 KiB as written here)
 * bytes 13..21   nonce prefix, random per file
 * then per chunk AES-256-GCM ciphertext ‖ 16-byte tag
 * ```
 *
 * STREAM construction: chunk `i` uses nonce `prefix ‖ u32be(i)` and authenticates the header plus
 * a flag byte that is 1 on the last chunk only, so reordering, dropping, appending or a changed
 * header all fail. Every chunk but the last is exactly the chunk size.
 *
 * Older clients wrote one AES-256-GCM message (12-byte IV, ciphertext, tag), recognised by the
 * missing magic: still read, never written.
 */

import { b64, coreCall, unb64 } from "../core";
import { utf8ToBytes } from "./utils";

/** Verification failed (address, chunk, truncation or plain-sha mismatch): the bytes must never be trusted. */
export class BlobIntegrityError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "BlobIntegrityError";
  }
}

const MAGIC = utf8ToBytes("ATLSBLOB");
export const BLOB_FORMAT_VERSION = 2;
export const BLOB_HEADER_LENGTH = MAGIC.length + 1 + 4 + 8;
export const BLOB_CHUNK_SIZE = 64 * 1024;
export const BLOB_TAG_LENGTH = 16;
/** Opening holds one chunk at a time, so a header naming enormous chunks is refused. */
const MAX_CHUNK_SIZE = 4 * 1024 * 1024;
const LEGACY_IV_LENGTH = 12;

export function sealedBlobSize(plainSize: number, chunkSize: number = BLOB_CHUNK_SIZE): number {
  return coreCall("sealedBlobSize", { plainSize, chunkSize });
}

export function maxPlainSize(blobSize: number, chunkSize: number = BLOB_CHUNK_SIZE): number {
  return coreCall("maxPlainSize", { blobSize, chunkSize });
}

/** Write {@link header} first, then each {@link seal} result in order. */
export class BlobSealer {
  readonly header: Uint8Array;
  readonly chunkSize: number;
  private readonly headerB64: string;
  private index = 0;
  private done = false;

  constructor(
    private readonly aek: Uint8Array,
    opts: { chunkSize?: number; noncePrefix?: Uint8Array } = {},
  ) {
    if (aek.length !== 32) throw new Error(`AES-256 key must be 32 bytes, got ${aek.length}`);
    this.chunkSize = opts.chunkSize ?? BLOB_CHUNK_SIZE;
    if (this.chunkSize < 1 || this.chunkSize > MAX_CHUNK_SIZE) {
      throw new Error(`chunk size ${this.chunkSize} is out of range`);
    }
    if (opts.noncePrefix && opts.noncePrefix.length !== 8) {
      throw new Error("the nonce prefix must be 8 bytes");
    }
    this.header = unb64(
      coreCall("blobHeader", {
        chunkSize: this.chunkSize,
        noncePrefix: opts.noncePrefix && b64(opts.noncePrefix),
      }),
    );
    this.headerB64 = b64(this.header);
  }

  /** Exactly {@link chunkSize} bytes, or at most that for the last (`final`). */
  seal(chunk: Uint8Array, final: boolean): Uint8Array {
    if (this.done) throw new Error("the blob is already sealed");
    if (final ? chunk.length > this.chunkSize : chunk.length !== this.chunkSize) {
      throw new Error(`chunk ${this.index} has ${chunk.length} bytes`);
    }
    if (this.index > 0xffffffff) throw new Error("too many chunks");
    const sealed = unb64(
      coreCall("sealBlobChunk", {
        aek: b64(this.aek),
        header: this.headerB64,
        index: this.index,
        chunk: b64(chunk),
        last: final,
      }),
    );
    this.index++;
    this.done = final;
    return sealed;
  }
}

/** {@link push} returns authenticated chunks (the last only once the end is known); call {@link finish} at the end. */
export class BlobOpener {
  private readonly head = new Uint8Array(BLOB_HEADER_LENGTH);
  private headLength = 0;
  private format: "chunked" | "legacy" | null = null;
  private header: string | null = null;
  /** The chunk being filled: opened only once more bytes show it is not the last. */
  private chunk: Uint8Array | null = null;
  private chunkLength = 0;
  private index = 0;
  private legacy: Uint8Array[] = [];
  private finished = false;

  constructor(private readonly aek: Uint8Array) {
    if (aek.length !== 32) throw new Error(`AES-256 key must be 32 bytes, got ${aek.length}`);
  }

  push(bytes: Uint8Array): Uint8Array[] {
    if (this.finished) throw new Error("the blob is already finished");
    const out: Uint8Array[] = [];
    let at = 0;
    if (this.format === null) {
      const take = Math.min(BLOB_HEADER_LENGTH - this.headLength, bytes.length);
      this.head.set(bytes.subarray(0, take), this.headLength);
      this.headLength += take;
      at = take;
      if (this.headLength >= MAGIC.length && !this.hasMagic()) {
        this.format = "legacy";
        this.legacy.push(this.head.slice(0, this.headLength));
      } else if (this.headLength === BLOB_HEADER_LENGTH) {
        this.readHeader();
      }
    }
    if (this.format === "legacy") {
      if (at < bytes.length) this.legacy.push(bytes.slice(at));
      return out;
    }
    const chunk = this.chunk;
    if (this.format !== "chunked" || !chunk) return out;
    while (at < bytes.length) {
      if (this.chunkLength === chunk.length) {
        // More bytes follow a full chunk, so it is not the last one.
        out.push(this.open(chunk, false));
        this.chunkLength = 0;
      }
      const take = Math.min(chunk.length - this.chunkLength, bytes.length - at);
      chunk.set(bytes.subarray(at, at + take), this.chunkLength);
      this.chunkLength += take;
      at += take;
    }
    return out;
  }

  finish(): Uint8Array[] {
    if (this.finished) throw new Error("the blob is already finished");
    this.finished = true;
    if (this.format === null) {
      // Only part of a chunked blob's header arrived, or too little of anything to tell.
      if (this.headLength >= MAGIC.length) {
        throw new BlobIntegrityError("the blob ends inside its header");
      }
      this.legacy.push(this.head.slice(0, this.headLength));
    }
    if (this.format !== "chunked") return [this.openLegacy()];
    if (this.chunkLength < BLOB_TAG_LENGTH) {
      throw new BlobIntegrityError("the blob is cut short: its last chunk is missing");
    }
    return [this.open(this.chunk!.subarray(0, this.chunkLength), true)];
  }

  private hasMagic(): boolean {
    for (let i = 0; i < MAGIC.length; i++) if (this.head[i] !== MAGIC[i]) return false;
    return true;
  }

  private readHeader(): void {
    const header = b64(this.head);
    let chunkSize: number;
    try {
      chunkSize = coreCall<number>("parseBlobHeader", { header });
    } catch (e) {
      throw new BlobIntegrityError((e as Error).message.replace(/^blob integrity: /, ""));
    }
    this.format = "chunked";
    this.header = header;
    this.chunk = new Uint8Array(chunkSize + BLOB_TAG_LENGTH);
  }

  private open(sealed: Uint8Array, final: boolean): Uint8Array {
    try {
      const plain = unb64(
        coreCall("openBlobChunk", {
          aek: b64(this.aek),
          header: this.header,
          index: this.index,
          sealed: b64(sealed),
          last: final,
        }),
      );
      this.index++;
      return plain;
    } catch {
      throw new BlobIntegrityError(
        final
          ? `the blob's last chunk (${this.index}) does not open: tampered, wrong key, or cut short`
          : `blob chunk ${this.index} does not open: tampered, reordered or wrong key`,
      );
    }
  }

  private openLegacy(): Uint8Array {
    const length = this.legacy.reduce((n, piece) => n + piece.length, 0);
    if (length < LEGACY_IV_LENGTH + BLOB_TAG_LENGTH) {
      throw new BlobIntegrityError(
        `blob is ${length} bytes — too short to carry the ${LEGACY_IV_LENGTH}-byte IV prefix and ${BLOB_TAG_LENGTH}-byte tag`,
      );
    }
    const whole = new Uint8Array(length);
    let at = 0;
    for (const piece of this.legacy) {
      whole.set(piece, at);
      at += piece.length;
    }
    this.legacy = [];
    try {
      return unb64(coreCall("openLegacyBlob", { aek: b64(this.aek), blob: b64(whole) }));
    } catch {
      throw new BlobIntegrityError("the blob does not open: tampered or wrong key");
    }
  }
}
