# Pocket JM — public catalog search prototype

Scope: user-initiated title search and work metadata details only, no chapters, image retrieval, reading, downloading, login, cookies or account data. No search history, persistent catalog cache or bulk collection. Original first-party adapters are committed with this branch and cannot be updated remotely. Both services are credited in the search results.

## Upstream evaluation (pinned references)

- Venera core: GPL-3.0, [a0eba914f4c2a84ac1bc925adec2baabe920b9be](https://github.com/venera-app/venera/tree/a0eba914f4c2a84ac1bc925adec2baabe920b9be), [Comic Source specification](https://github.com/venera-app/venera/blob/a0eba914f4c2a84ac1bc925adec2baabe920b9be/doc/comic_source.md).
- Config repository: [a04e05591f7832f7166d6660546613c114d6738a](https://github.com/venera-app/venera-configs/tree/a04e05591f7832f7166d6660546613c114d6738a). At that commit neither the root listing nor repository license metadata establishes a common reuse license. No script was copied.
- [MangaDex source](https://github.com/venera-app/venera-configs/blob/a04e05591f7832f7166d6660546613c114d6738a/manga_dex.js): search/details concept is portable; the full source also uses host-specific HTTP, HTML, and cookie interfaces.
- [Shonen Jump Plus source](https://github.com/venera-app/venera-configs/blob/a04e05591f7832f7166d6660546613c114d6738a/shonen_jump_plus.js): includes device identifiers and token state. Not included.

Venera depends on a QuickJS host that implements platform APIs (Network, storage, HTML processing and account methods). JavaScriptCore can execute the ECMAScript subset but cannot execute Venera sources unchanged. This prototype deliberately does not implement the general Venera host or license unverified scripts. It uses two **original** data adapters; AniList is a metadata service, not a Venera reader source.

## Public APIs and terms

- [MangaDex documentation / acceptable use](https://api.mangadex.org/docs/): credit MangaDex; no ads or paid services. Only GET /manga with title, limit 15 and contentRating[]=safe; GET /manga/{UUID} for details. The adapter rejects non-safe entries in both operations. No chapter or image requests.
- [AniList API terms](https://docs.anilist.co/guide/terms-of-use): noncommercial interactive use, no hoarding, storage/backup or competing tracker. Pocket JM's prototype does not track catalogs or accounts; only fixed GraphQL MANGA search and detail queries are sent to https://graphql.anilist.co. adult entries are excluded. No user history or lists.
- [AniList Media query](https://docs.anilist.co/guide/graphql/queries/media) and [root query schema](https://docs.anilist.co/reference/query).
- Public API responses are live and cannot be pinned to a Git commit. The above Venera references and bundled adapter source revision are fixed instead.

## Isolation

Swift constructs two allowlisted host/path/operation shapes directly. User input is a URL query parameter or GraphQL variable, never an endpoint or executable expression. Swift uses ephemeral sessions without cookies, credentials, cache, redirects, with time and body limits. Each JavaScriptCore context is fresh, evaluates only the bundled trusted adapter, receives a JSON string, and returns a JSON string. No native export, source import, WebView, file, login, or network API is exposed. This is not a sandbox for arbitrary untrusted downloaded JS; dynamic scripts are deliberately not supported. No automatic retries on HTTP 429. Two sources run independently and errors remain scoped to their result section. Each request returns at most 15 results, and the user explicitly chooses sources.

## Tests

Run `node --test ios/tests/catalog_adapters.test.mjs` for offline adapter tests. They execute the same embedded JS text in Node VM, not iOS JavaScriptCore. The existing simulator smoke now includes CatalogSearch.smoke() to verify JSC, native request construction and source failure isolation with a test double. Live public API behavior, actual iOS build and true device behavior require verification. No automatic build trigger was added to this branch.
