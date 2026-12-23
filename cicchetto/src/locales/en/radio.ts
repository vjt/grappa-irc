// The radio, its player, and what /np answers.
export default {
  "audioMiniPlayer.pauseAria": "pause",
  "audioMiniPlayer.playAria": "play",
  "audioMiniPlayer.live": "live",
  "audioMiniPlayer.seekAria": "seek",
  "audioMiniPlayer.shareAria": "share",
  "audioMiniPlayer.hidePlayerKeepAria": "hide player, keep playing",
  "audioMiniPlayer.closeAria": "close",

  "railRadio.hiFi": "[hi-fi]",
  "railRadio.showPlayerAria": "show player — {station}",
  "railRadio.stopRadioAria": "stop radio",
  "railRadio.closeRadioPickerAria": "close radio picker",
  "railRadio.radio": "radio",

  "audioPlayer.aborted": "playback was stopped before it started",
  "audioPlayer.network": "connection lost",
  "audioPlayer.decode": "the audio stream is corrupted",
  "audioPlayer.unsupported": "this browser cannot play this source",
  "audioPlayer.unknown": "playback failed",

  "cmdRadio.npNothingPlaying":
    "/np: nothing is playing — tune a station from the radio picker first",
  "cmdRadio.npPublishesNo": "/np: {station} publishes no track information",
  "cmdRadio.npNoTrack": "/np: no track from {station} yet — its feed has not answered",
  "cmdRadio.npLastTrack":
    "/np: the last track from {station} is over {n} minutes old — not sending it",
} as const;
