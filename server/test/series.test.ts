import assert from "node:assert/strict";
import { test } from "node:test";
import { parseSeries } from "../src/library/series.js";

const anime = (path: string) => parseSeries("a", "anime", path);
const release = "[Group] 星の海 (BD 1080p HEVC)";
test("series uses explicit episode markers, release folders and Unicode titles", () => {
  const first = anime(`${release}/Season 01/01.mkv`)!;
  assert.ok(first.key);
  assert.deepEqual(first, {
    key: first.key,
    title: "星の海",
    season: 1,
    episode: 1,
  });
  for (const file of [
    "S02/[Group] 星の海 - 03v2 [1080p] [BEEFC0DE].mkv",
    "Season 2/[Group] 星の海 [03] [720p].mp4",
    "Season 1/星の海.S02E03.Fog.1080p.WEB-DL.mkv",
    "S02/EP03 - Fog.mkv",
    "星の海 [S02E03] [1080p].mkv",
    "S02/03 - Fog.mkv",
    "星の海 Season 2 - 03.mkv",
  ]) {
    assert.deepEqual(
      anime(`${release}/${file}`),
      { ...first, season: 2, episode: 3 },
      file,
    );
  }
  assert.equal(anime("星の海 - 12.5v2.mkv")?.episode, 12.5);
  assert.equal(
    anime("星の海 - 12.5v2.mkv")?.key,
    anime("星の海 - 13.mkv")?.key,
  );
  const tv = parseSeries("t", "tv", "City.Lights.2x08.1080p.mkv")!;
  assert.deepEqual(tv, {
    key: tv.key,
    title: "City Lights",
    season: 2,
    episode: 8,
  });
});

test("series keeps release paths, parents, roots and shared-folder titles distinct", () => {
  const keys = [
    "East/[One] Sky/Season 1/01.mkv",
    "West/[One] Sky/Season 1/01.mkv",
    "East/[Two] Sky/Season 1/01.mkv",
    "East/[One] Sky/Other - 01.mkv",
    "Sky - 01.mkv",
    "Other - 01.mkv",
  ].map((path) => anime(path)!.key);
  keys.push(parseSeries("b", "anime", "Sky - 01.mkv")!.key);
  assert.equal(new Set(keys).size, keys.length);
  assert.equal(anime("01.mkv"), undefined);
  assert.equal(anime("Season 1/S01E03.mkv"), undefined);
  assert.equal(parseSeries("s", "stream", "Sky - 01.ts"), undefined);
});

test("series keeps numeric titles, years and technical tags out of episode numbers", () => {
  const numeric = anime("[Group] 86 - 03 [1920x1080] [12345678].mkv")!;
  assert.equal(numeric.title, "86");
  assert.equal(numeric.episode, 3);
  for (const file of [
    "District 9",
    "Sky - 2021",
    "Sky - 1080",
    "Sky 720p",
    "Sky [12345678]",
    "Sky 1920x1080",
    "Sky (2022)",
  ]) {
    assert.equal(anime(file + ".mkv")?.episode, undefined, file);
  }
  const movies = ["1917", "Sky - 2", "Sky (1999)", "Sky (2020)", "River"].map(
    (name) => {
      const film = parseSeries("m", "movie", `Movies/${name} [1080p].mkv`)!;
      assert.equal(film.title, name);
      assert.equal(film.episode, undefined);
      return film.key;
    },
  );
  assert.equal(new Set(movies).size, movies.length);
});

test("series ignores special markers in an episode title", () => {
  for (const name of ["Sky - 03 - The Ending", "03 - The Ending"]) {
    assert.deepEqual(anime(`Sky/S01/${name}.mkv`), {
      key: anime("Sky/S01/01.mkv")!.key,
      title: "Sky",
      season: 1,
      episode: 3,
    });
  }
  assert.deepEqual(anime("Sky/03 - The Ending.mkv"), {
    key: anime("Sky/01.mkv")!.key,
    title: "Sky",
    episode: 3,
  });
  assert.equal(anime("86/86 - Ending.mkv")?.special, "ending");
  const numeric = anime("86/S01/86 - 03.mkv")!;
  assert.equal(numeric.title, "86");
  assert.deepEqual(anime("86/S01/86 - S01E03.mkv"), numeric);
  assert.equal(anime("86/S01/86 - OVA 1.mkv")?.special, "ova");
});

test("series identifies extras and specials without inventing season or episode numbers", () => {
  const key = anime("Sky/S01/01.mkv")!.key;
  for (const [path, special] of [
    ["OVAs/01", "ova"],
    ["Season 00/Specials/SP01", "special"],
    ["Extras/NCOP01", "opening"],
    ["Extras/Sky - NCED 01", "ending"],
    ["Sky OVA 1", "ova"],
    ["Sky - ONA 1", "ona"],
    ["Extras/01", "extra"],
  ] as const) {
    const entry = anime(`Sky/${path}.mkv`)!;
    assert.deepEqual(
      entry,
      {
        key,
        title: "Sky",
        ...(path.startsWith("Season") && { season: 0 }),
        episode: 1,
        special,
      },
      path,
    );
  }
  assert.deepEqual(anime("Sky/OVA.mkv"), { key, title: "Sky", special: "ova" });
});

test("filename releases separate mixed editions without changing the title", () => {
  const one = anime("Mixed/[One] Sky - 01.mkv")!;
  assert.equal(one.title, "Sky");
  assert.equal(one.key, anime("Mixed/[One] Sky - 02 [720p].ts")!.key);
  for (const other of ["[Two] Sky", "Sky", "[One] River"]) {
    assert.notEqual(one.key, anime(`Mixed/${other} - 02.mkv`)!.key);
  }
  assert.notEqual(
    anime("[One] Sky/[Two] Sky - 02.mkv")!.key,
    anime("[One] Sky/01.mkv")!.key,
  );
  assert.equal(anime("Mixed/[1080p].mkv"), undefined);
});

test("release tags before and after episode markers survive metadata cleanup", () => {
  const one = anime("Mixed/Sky [One] - 01.mkv")!;
  assert.notEqual(one.key, anime("Mixed/Sky [Two] - 02.mkv")!.key);
  assert.notEqual(one.key, anime("Mixed/Sky - 02 [Two].mkv")!.key);
  for (const name of [
    "[One] Sky [02v2] [BEEFC0DE]",
    "Sky - 03 [One] [BD 1080p HEVC 10bit FLAC] [HDR10+]",
    "Sky [One] [S02E04] [WEB-DL] [1920x1080] [H.264] [Dual Audio]",
    "Sky [OVA1] [One] [720p] [12345678]",
  ]) {
    assert.equal(anime(`Mixed/${name}.mkv`)!.key, one.key, name);
  }
});
