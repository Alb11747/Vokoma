// Prints the version of the published nightly to check, from the releases in
// stdin: after a release run the one built from RELEASE_SHA, else WANTED_VERSION,
// else the newest. A pull request also gets the newest if the wanted one is gone.
import {readFileSync} from 'node:fs';

const {GITHUB_EVENT_NAME, RELEASE_SHA = '', WANTED_VERSION = ''} = process.env;
const afterRelease = GITHUB_EVENT_NAME === 'workflow_run';
if (afterRelease && !/^[0-9a-f]{40}$/.test(RELEASE_SHA)) throw Error('The release run has no valid commit');
const wanted = afterRelease ? '' : WANTED_VERSION;
if (wanted && !/^\d+\.\d+\.\d+-nightly\.\d+$/.test(wanted)) throw Error('Invalid version');
const nightlies = JSON.parse(readFileSync(0, 'utf8'))
  .filter(r => r.draft === false && r.prerelease === true && r.tag_name.startsWith('nightly-'))
  .filter(r => !afterRelease || r.target_commitish === RELEASE_SHA)
  .sort((a, b) => Date.parse(b.published_at) - Date.parse(a.published_at));
const found = nightlies.find(r => r.tag_name === `nightly-${wanted}`);
const release = wanted && (found || GITHUB_EVENT_NAME !== 'pull_request') ? found : nightlies[0];
if (!release) throw Error(`No published nightly for ${afterRelease ? RELEASE_SHA : wanted || 'this check'}`);
const version = /^nightly-(\d+\.\d+\.\d+-nightly\.\d+)$/.exec(release.tag_name)?.[1];
if (!version) throw Error('The nightly has an invalid version');
console.log(version);
