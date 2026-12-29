// Logging in with Discord, without a server and without a token that could be passed on.
//
// The page never redeems the code it gets. It hands it to the Mac together with a salt, and
// the Mac works out the verifier from its own key, the visitor's key and that salt. So the
// code is worth nothing to anybody but this Mac, and only from this visitor.
import { concat } from './hpke.js';
import { fromBase64URL, toBase64URL } from './link.js';
import { Identities, token } from './session.js';

// Of the registered application. Public. Without one there is no button.
export const clientId = '';

const lifetime = 10 * 60_000;
const encoder = new TextEncoder();
const hash = async bytes => new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));

// Both keys are 65 bytes, uncompressed; the salt is 16.
export const verifierFor = async (host, visitor, salt) =>
  toBase64URL(await hash(concat(encoder.encode('screc discord 1'), host, visitor, fromBase64URL(salt))));

export const isAvailable = () => !!clientId && !!globalThis.indexedDB;

// Leaves the page. The link must not travel along, so it waits in the browser's store, not
// in that of the tab: on a phone the way back may open another one. `silently`: for people
// who have agreed before; Discord then asks nothing.
export async function logIn(session, silently = false) {
  const { host, key } = session;
  await session.keep();
  const state = token(), salt = token();
  await Identities.save(`discord ${state}`, { link: location.hash.slice(1) || `@${location.pathname.split('/').pop()}`, salt, time: Date.now() });
  const challenge = toBase64URL(await hash(encoder.encode(await verifierFor(host, key, salt))));
  location.assign('https://discord.com/oauth2/authorize?' + new URLSearchParams({
    response_type: 'code', client_id: clientId, scope: 'identify', state,
    redirect_uri: new URL('.', import.meta.url).href,
    code_challenge: challenge, code_challenge_method: 'S256', ...(silently && { prompt: 'none' }),
  }));
}

// Call first of all. Puts the link back into the address, and returns null if this is not a
// way back from Discord, or else { discord: { code, salt } }, or {} if it did not work out.
export async function comeBack() {
  const answer = new URLSearchParams(location.search);
  const state = answer.get('state'), code = answer.get('code');
  if (!state || !(code || answer.has('error'))) return null;
  // At once: the code has no business in the history. Setting `hash` would reload.
  history.replaceState(null, '', location.pathname);
  const id = `discord ${state}`;
  const { link, salt, time } = await Identities.load(id);
  await Identities.remove(id);
  if (!link) return {};
  history.replaceState(null, '', `${location.pathname}#${link}`);
  return /^[\w-]{1,256}$/.test(code ?? '') && Date.now() - time < lifetime ? { discord: { code, salt } } : {};
}
