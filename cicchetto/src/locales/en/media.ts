// Uploads, the question before they leave, a long paste, a shared file, and the
// viewer of a picture, a video or a text.
export default {
  "confirm.removeAria": "Remove {name}",
  "confirm.playAria": "Play {name}",
  "confirm.cancel": "Cancel",

  "dropUploadZone.dropUpload": "Drop to upload",

  "mediaViewer.showingFirstKib":
    'showing the first {n} KiB of this file — "open in browser" for the whole thing',
  "mediaViewer.loadingMediaAria": "Loading media",
  "mediaViewer.failedLoadTry": 'failed to load — try "open in browser"',
  "mediaViewer.goneServerNo": "gone — the server has no file at this link (expired or removed)",
  "mediaViewer.copiedFirstKib":
    'copied the first {n} KiB — the rest was never fetched; "open in browser" for all of it',
  "mediaViewer.copiedSource": "copied the source",
  "mediaViewer.closeMediaViewerAria": "Close media viewer backdrop",
  "mediaViewer.mediaViewerAria": "Media viewer",
  "mediaViewer.copy": "copy",
  "mediaViewer.openBrowser": "open in browser",
  "mediaViewer.share": "share",
  "mediaViewer.closeMediaViewerAria2": "Close media viewer",

  "mediaShare.fileCouldNot": "this file could not be shared — share again to send the link",

  "pasteRoute.uploadTxt": "Upload as .txt",
  "pasteRoute.confirmTitle": { one: "Paste as {n} message?", other: "Paste as {n} messages?" },
  "pasteRoute.confirmBody":
    "This paste will be sent to {channel} as {n} separate messages. Sending can flood it with a burst — or send it as one text file instead.",
  "pasteRoute.confirm": "Paste",
  "pasteRoute.overLimitTitle": "Too many messages to send",
  "pasteRoute.overLimitBody":
    "This paste would be {n} separate messages to {channel} — more than the {max} a burst may be. Upload it as a text file instead and post the link.",

  "shareTargetOutcome.sharedFileHad":
    "Shared file had nowhere to go — open a channel or a query, then share again.",
  "shareTargetOutcome.nothingShareCould": "Nothing in that share could be uploaded.",
  "shareTargetOutcome.sharedFileDropped":
    "Shared file was dropped when another dialog took over — share it again.",

  "uploadOrchestrator.unsupportedFileType": "Unsupported file type — supported: {types}.",
  // {option} is videoProcessing.shrinkVideosBefore
  "uploadOrchestrator.tickWhenSending": 'Tick "{option}" when sending to compress it first.',
  // {option} is videoProcessing.shrinkVideosBefore
  "uploadOrchestrator.turnSettingsCompress": 'Turn on "{option}" in Settings to compress it first.',
  "uploadOrchestrator.fileTooLarge": "File is too large (max {size}).",
  "uploadOrchestrator.fileCouldNot": "The file could not be sent. Try again.",
  "uploadOrchestrator.videoTooLong": "Video too long (max {time}).",
  "uploadOrchestrator.videoProcessingFailed":
    "Video processing failed ({reason}); the original is too large (max {size}).",
  "uploadOrchestrator.previewNotSupported": "{size} · preview not supported",
  "uploadOrchestrator.encryptedChatSends":
    "an encrypted chat sends text only: the upload host would keep this file unencrypted",
  "uploadOrchestrator.send": "Send to {channel}?",
  "uploadOrchestrator.eachFileBelow":
    "Each file below is uploaded and its link is posted there. This cannot be taken back.",
  "uploadOrchestrator.send2": "Send",
  "uploadOrchestrator.choice": "Delete after",

  "videoProcessing.shrinkVideosBefore": "Shrink videos before sending",

  // from here to originalBack: the {reason} of uploadOrchestrator.videoProcessingFailed and of encryptedAttachments.couldntRemoveMetadata, inside brackets
  "mediaReason.noEncoder": "this browser cannot make H.264 video",
  "mediaReason.unreadableMetadata": "the length of the video could not be read",
  // a name on one track of the file, which cannot be removed
  "mediaReason.trackName": "one of the tracks has a name, which would stay in the copy",
  "mediaReason.noVideoTrack": "no video track in the file",
  "mediaReason.invalidConversion": "the video cannot be converted",
  "mediaReason.noOutput": "the conversion gave no file",
  // nothing was removed from it
  "mediaReason.originalBack": "the video came back unchanged",
} as const;
