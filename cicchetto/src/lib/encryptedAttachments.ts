// issue 2517 — sending a file in an end-to-end encrypted query: strip its
// metadata, seal it, upload the ciphertext to grappa's encrypted door, and
// send the key inside the Olm message. Nothing here touches a plain upload:
// the plain door keeps the server's own strip (#39) and never comes here.
//
// The order is the spec's (issue 2517 comment 6726621841): the strip first,
// because grappa cannot do it on ciphertext and a file that cannot be
// stripped is not sent at all; then the cap, on the PLAINTEXT, with the
// category's own cap — the server has one cap for every category, the
// largest plus the tag, and cannot tell which category a blob was; then the
// seal; then the upload; then the message that carries the key.
//
// A video is the transcode's tag-free output or nothing (`transcodeVideo`
// with the "transcode" stripper and `encryptedVideoOutcome`): the plain path
// may fall back to the original and let the server strip it, and this one
// has nobody to fall back to.

import { sealBytes } from "./e2e/fileCrypto";
import type { FileInner } from "./e2e/fileInner";
import { sendEncryptedFile } from "./encryptedChats";
import { formatBytes } from "./formatBytes";
import { t } from "./i18n";
import { encryptedVideoOutcome, stripImageMetadata } from "./metadataStrip";
import { baseMime, categoryOf, type UploadCategory } from "./uploadCategory";
import { friendlyErrorMessage } from "./uploadFailureMessage";
import {
  type EncryptedUploadAnswer,
  embeddedHost,
  type UploadError,
  type UploadProgress,
  uploadEncryptedCiphertext,
} from "./uploadHost";

/** What became of an encrypted attachment: sent, or why not (the sentence the compose box shows). */
export type AttachmentOutcome = { ok: true } | { ok: false; error: string };

export type AttachmentRequest = {
  networkSlug: string;
  /** The peer whose encrypted chat this went to. */
  peer: string;
  file: File;
  /** The embedded host's TTL token: seconds as a string, as the plain door takes it. */
  ttl: string | undefined;
  /** The server's video ceiling, read by the caller at dispatch (`uploadVideoMaxDurationSeconds`). */
  maxDurationSeconds: number;
  signal: AbortSignal;
  onPhase: (phase: "transcoding" | "uploading", loaded: number, total: number) => void;
};

/**
 * Sends `file` to `peer` in an encrypted query, or says why it cannot be
 * sent. Never throws: every way out is an answer.
 *
 * The `try` is not decoration. Only the upload and the send had their own
 * catches; the stages BEFORE them — the metadata strip, the video transcode,
 * the seal, even `arrayBuffer()` — could throw straight out of here, and the
 * caller (`dispatchEncrypted`) has nothing to catch with: measured, a plain
 * `Error` out of `stripImageMetadata` left the upload card on "uploading" at
 * 0/4 bytes with no error, plus an unhandled rejection. A preparation that
 * throws is a refusal like any other, so it gets the same shape.
 */
export async function sendEncryptedAttachment(req: AttachmentRequest): Promise<AttachmentOutcome> {
  try {
    return await prepareAndSendEncrypted(req);
  } catch {
    return {
      ok: false,
      error: req.signal.aborted
        ? t("encryptedAttachments.uploadCancelled")
        : t("encryptedAttachments.fileCouldNot"),
    };
  }
}

async function prepareAndSendEncrypted(req: AttachmentRequest): Promise<AttachmentOutcome> {
  const mime = baseMime(req.file.type);
  const category = categoryOf(mime);
  // The same accept gate as the plain path, against the same store: the
  // bytes always land on grappa, whatever host the admin picked.
  if (category === null || !embeddedHost.acceptedMimeTypes[category].includes(mime)) {
    return {
      ok: false,
      error: t("encryptedAttachments.unsupportedFileType", {
        type: mime || t("encryptedAttachments.unknown"),
      }),
    };
  }
  const cap = embeddedHost.maxFileSizeBytes(category);
  // The cap is on what ACTUALLY uploads, and a video's transcode changes its
  // size — the plain path says the same thing and checks after the transform
  // (`uploadOrchestrator`'s "Cap check runs on the file that will ACTUALLY
  // upload"). Refusing a video here on its ORIGINAL size turned away files the
  // transcode would have brought under the limit; the post-strip check below
  // still refuses one that is genuinely too big.
  if (category !== "video" && cap !== null && req.file.size > cap) {
    return { ok: false, error: t("encryptedAttachments.fileTooLarge", { size: formatBytes(cap) }) };
  }

  const stripped = await stripForEncrypted(req, category, cap);
  if ("error" in stripped) return { ok: false, error: stripped.error };
  if (req.signal.aborted) return { ok: false, error: t("encryptedAttachments.uploadCancelled") };

  const bytes = new Uint8Array(await stripped.file.arrayBuffer());
  // The strip can shrink a video; the cap is on what actually goes.
  if (cap !== null && bytes.length > cap) {
    return { ok: false, error: t("encryptedAttachments.fileTooLarge", { size: formatBytes(cap) }) };
  }

  const sealed = await sealBytes(bytes);
  if (req.signal.aborted) return { ok: false, error: t("encryptedAttachments.uploadCancelled") };

  req.onPhase("uploading", 0, sealed.ciphertext.length);
  // The last progress seen, for the failure sentence: a stream cut halfway
  // says how much went, in the same words as the plain door.
  let lastProgress: UploadProgress | null = null;
  let answer: EncryptedUploadAnswer;
  try {
    answer = await uploadEncryptedCiphertext(
      new Blob([sealed.ciphertext.buffer as ArrayBuffer], { type: "application/octet-stream" }),
      req.ttl,
      (p: UploadProgress) => {
        lastProgress = p;
        req.onPhase("uploading", p.loaded, p.total);
      },
      req.signal,
    );
  } catch (err) {
    return { ok: false, error: friendlyErrorMessage(err as UploadError, lastProgress) };
  }

  const inner: FileInner = {
    t: "file",
    url: answer.url,
    key: sealed.key,
    iv: sealed.iv,
    name: stripped.file.name,
    // The type of the file that GOES, not of the one that came in: a video's
    // transcode answers `video/mp4`, and the inner used to keep the original
    // (`video/quicktime`), so the peer's card named a container the bytes are
    // not and `inlineKindOf` sent a playable mp4 down the save path.
    mime: baseMime(stripped.file.type) || mime,
    size: bytes.length,
    category,
    expires_at: answer.expiresAt,
  };
  // The upload already succeeded, so a throw here would leave the compose box
  // stuck on "uploading" with the blob on the server and no message naming
  // it. Every way out of this function is an answer.
  try {
    await sendEncryptedFile(req.networkSlug, req.peer, inner);
  } catch {
    return {
      ok: false,
      error: t("encryptedAttachments.fileUploadedBut"),
    };
  }
  return { ok: true };
}

/**
 * `req.file` without the metadata it may not carry, or why it cannot be
 * sent. An image is walked and refused rather than sent as it is; a video is
 * the transcode's output or a refusal; a document or an audio file passes,
 * as it does on the plain door, where nothing strips it either.
 */
async function stripForEncrypted(
  req: AttachmentRequest,
  category: UploadCategory,
  cap: number | null,
): Promise<{ file: File } | { error: string }> {
  if (category === "image") {
    const bytes = new Uint8Array(await req.file.arrayBuffer());
    const stripped = stripImageMetadata(bytes, req.file.type);
    if ("refused" in stripped) return { error: imageRefusal(stripped.refused.reason) };
    // `stripImageMetadata` answers a view of the bytes it walked, so the
    // buffer is the file's own: the assertion is the view's declaration,
    // not a promise about anything else.
    const kept = stripped.ok as Uint8Array<ArrayBuffer>;
    return { file: new File([kept], req.file.name, { type: baseMime(req.file.type) }) };
  }
  if (category === "video") {
    req.onPhase("transcoding", 0, 1);
    // Lazy chunk, as in `prepareVideo`: mediabunny only loads for a video.
    const { transcodeVideo } = await import("./videoTranscode");
    const result = await transcodeVideo(
      req.file,
      cap ?? 50 * 1024 * 1024,
      req.maxDurationSeconds,
      "transcode",
      (fraction) => req.onPhase("transcoding", fraction, 1),
      req.signal,
    );
    if (req.signal.aborted) return { error: t("encryptedAttachments.uploadCancelled") };
    const outcome = encryptedVideoOutcome(req.file, result);
    if ("refused" in outcome) {
      return {
        error:
          outcome.refused.reason === "video_too_long"
            ? t("encryptedAttachments.videoTooLong")
            : t("encryptedAttachments.couldntRemoveMetadata", { reason: outcome.refused.detail }),
      };
    }
    return { file: outcome.ok };
  }
  return { file: req.file };
}

function imageRefusal(
  reason: "unsupported_type" | "unknown_container" | "type_mismatch" | "malformed",
): string {
  switch (reason) {
    case "unsupported_type":
      return t("encryptedAttachments.unsupportedType");
    case "unknown_container":
      return t("encryptedAttachments.unknownContainer");
    case "type_mismatch":
      return t("encryptedAttachments.typeMismatch");
    case "malformed":
      return t("encryptedAttachments.malformed");
  }
}
