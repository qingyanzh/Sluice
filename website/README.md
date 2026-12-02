# Sluice website

The official site: plain HTML, CSS and JavaScript with no build step, in Chinese and
English, light and dark. Demo orders use the purchase cards' existing price table and retain the selected yearly/lifetime plan.

| Page | Purpose |
|---|---|
| `index.html` | Home: a live app window, key facts, features, a scroll-driven walkthrough (subscriptions → groups → rules → outbound), the rule-engine, proxy-chain, request-inspector, command-palette and network-switching demos, system proxy vs enhanced mode, the account extensions, a five-step getting-started timeline, protocols, accounts, FAQ. The demos live in `assets/home.js` and `assets/home.css`, which only this page loads. |
| `download.html` | Native Apple Silicon and Intel DMGs, install steps, requirements |
| `signup.html` | Create an account: email → code → account key |
| `signin.html` | Sign in with email and account key |
| `recover.html` | Issue a new key by email when the old one is lost |
| `account.html` | Account details, key rotation, signed-in devices |
| `admin.html` | Admin console for addresses in `ADMIN_EMAILS`. A fixed app frame: the sidebar (pages, pending counts, service version and mail mode) and the top bar (global search, refresh, a bell listing what waits on the admin, the account menu with “back to site” and sign-out) stay in place while only the page scrolls. Each page has its own history entry, so Back and Forward move between pages. Shortcuts: `/` search, `R` refresh, `[` fold the sidebar, `G` then a letter to jump, `?` lists them. |

`assets/site.css` holds the design tokens (they follow `docs/design-language.md`),
`assets/site.js` the theme and language switches and the account flows, and
`assets/i18n.js` the English strings. The account model and API contract are in
[AUTH.md](AUTH.md).

Account code resends refresh Turnstile before delivery and show errors without restarting the countdown. Admin lists discard obsolete filter/refresh responses and serialize pagination; account CSV exports encode formula prefixes as text. “守护主机审核” lists pending host reports with their device counts and approve/reject actions. The console requires the real service; the public account flows continue to support demo mode.

Network-free website regression checks: `node --test website/tests/site.test.js`.
The local-check helper regressions run with `python3 -m unittest discover -s scripts/local-check -p 'test_*.py'` and cover bearer authentication, private token directories and all eight generated configuration variants. Every check row overrides `SLUICE_API_TOKEN_DIR` inside its temporary directory; smoke also creates its own fresh token directory when invoked directly.

## Preview

Serve the folder over HTTP; `crypto.subtle` needs `localhost` or HTTPS, not `file://`:

```bash
python3 -m http.server 8080 --directory website
```

Then open <http://localhost:8080>. With no account service, the account pages run in
demo mode and show the demo code in a banner. To use the real service, run the gateway
from [`../server`](../server/README.md) instead: it serves this folder and the API together.

## Before deploying

- Put the DMGs under `downloads/` (or change the links in `download.html`); they are
  built by `scripts/build-dmg.sh` into `dist/`.
- Serve the site through `server/`'s gateway; the pages find its `/api` on their own.
- Add the Terms of Service and Privacy Policy linked from sign-up.
- Update the version and file sizes in `index.html` and `download.html` for each release.
- Bump the `?v=` query on the `assets/` links in every page when CSS or JS changes, so browsers fetch the new files.

## Homepage demos

`assets/home.js` drives every animation on the home page. Each demo runs only while it is on screen and draws one finished frame instead when the visitor prefers reduced motion. Static text is translated with `data-i18n` like the rest of the site (Chinese in the HTML, English in `assets/i18n.js`); the few strings a demo generates are written as `L(zh, en)` in `home.js`. On narrow screens the walkthrough drops its sticky stage and shows each step's panel inline.
