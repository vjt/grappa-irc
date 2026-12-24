// issue 2430 — the table a SAS's 7 indices name (2430 ruling 6252974216:
// SAS by emoji). It is Matrix's, verbatim, so that the emoji mean what
// vodozemac's `emoji_indices` means by them: index, emoji, English name.
//
// Source: matrix-org/matrix-spec, data-definitions/sas-emoji.json at
// 7aaeac07608f97942eff88634a56b630a745ce56 (Apache-2.0). The names
// here stay the specification's English. The screen shows the catalogue's, in the
// language of the page: two people may compare in two languages, so the emoji
// decides and the name only helps.

import type { Key } from "../i18n";

/** Index → [emoji, English name, key of the name on the screen]. */
export const SAS_EMOJI: readonly (readonly [string, string, Extract<Key, `sas.${string}`>])[] = [
  ["🐶", "Dog", "sas.dog"],
  ["🐱", "Cat", "sas.cat"],
  ["🦁", "Lion", "sas.lion"],
  ["🐎", "Horse", "sas.horse"],
  ["🦄", "Unicorn", "sas.unicorn"],
  ["🐷", "Pig", "sas.pig"],
  ["🐘", "Elephant", "sas.elephant"],
  ["🐰", "Rabbit", "sas.rabbit"],
  ["🐼", "Panda", "sas.panda"],
  ["🐓", "Rooster", "sas.rooster"],
  ["🐧", "Penguin", "sas.penguin"],
  ["🐢", "Turtle", "sas.turtle"],
  ["🐟", "Fish", "sas.fish"],
  ["🐙", "Octopus", "sas.octopus"],
  ["🦋", "Butterfly", "sas.butterfly"],
  ["🌷", "Flower", "sas.flower"],
  ["🌳", "Tree", "sas.tree"],
  ["🌵", "Cactus", "sas.cactus"],
  ["🍄", "Mushroom", "sas.mushroom"],
  ["🌏", "Globe", "sas.globe"],
  ["🌙", "Moon", "sas.moon"],
  ["☁️", "Cloud", "sas.cloud"],
  ["🔥", "Fire", "sas.fire"],
  ["🍌", "Banana", "sas.banana"],
  ["🍎", "Apple", "sas.apple"],
  ["🍓", "Strawberry", "sas.strawberry"],
  ["🌽", "Corn", "sas.corn"],
  ["🍕", "Pizza", "sas.pizza"],
  ["🎂", "Cake", "sas.cake"],
  ["❤️", "Heart", "sas.heart"],
  ["😀", "Smiley", "sas.smiley"],
  ["🤖", "Robot", "sas.robot"],
  ["🎩", "Hat", "sas.hat"],
  ["👓", "Glasses", "sas.glasses"],
  ["🔧", "Spanner", "sas.spanner"],
  ["🎅", "Santa", "sas.santa"],
  ["👍", "Thumbs Up", "sas.thumbsUp"],
  ["☂️", "Umbrella", "sas.umbrella"],
  ["⌛", "Hourglass", "sas.hourglass"],
  ["⏰", "Clock", "sas.clock"],
  ["🎁", "Gift", "sas.gift"],
  ["💡", "Light Bulb", "sas.lightBulb"],
  ["📕", "Book", "sas.book"],
  ["✏️", "Pencil", "sas.pencil"],
  ["📎", "Paperclip", "sas.paperclip"],
  ["✂️", "Scissors", "sas.scissors"],
  ["🔒", "Lock", "sas.lock"],
  ["🔑", "Key", "sas.key"],
  ["🔨", "Hammer", "sas.hammer"],
  ["☎️", "Telephone", "sas.telephone"],
  ["🏁", "Flag", "sas.flag"],
  ["🚂", "Train", "sas.train"],
  ["🚲", "Bicycle", "sas.bicycle"],
  ["✈️", "Aeroplane", "sas.aeroplane"],
  ["🚀", "Rocket", "sas.rocket"],
  ["🏆", "Trophy", "sas.trophy"],
  ["⚽", "Ball", "sas.ball"],
  ["🎸", "Guitar", "sas.guitar"],
  ["🎺", "Trumpet", "sas.trumpet"],
  ["🔔", "Bell", "sas.bell"],
  ["⚓", "Anchor", "sas.anchor"],
  ["🎧", "Headphones", "sas.headphones"],
  ["📁", "Folder", "sas.folder"],
  ["📌", "Pin", "sas.pin"],
];
