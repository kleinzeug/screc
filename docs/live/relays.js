// The Nostr relays that carry connection messages, numbered by position.
//
// The same table is in screc/Live/RelayTable.swift, and a test compares the two.
// Append only: links in the wild refer to these numbers, so never reorder and
// never give a dead number to another relay. Set `current: false` instead.
// New relays go onto this page before an app that uses them ships.
export const relays = [
  { url: 'wss://relay.primal.net', current: true },
  { url: 'wss://relay.snort.social', current: true },
  { url: 'wss://nos.lol', current: true },
  { url: 'wss://relay.nostr.net', current: true },
  { url: 'wss://relay.ditto.pub', current: true },
  { url: 'wss://offchain.pub', current: true },
];

// Relay n is the bit of value 1 << n. The page uses those the link names plus its
// own current ones. Numbers it does not know are ignored.
export const relaysFor = bits =>
  relays.filter((relay, n) => relay.current || bits & (1 << n)).map(relay => relay.url);
