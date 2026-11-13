# Sluice website

The official site: plain HTML, CSS and JavaScript with no build step, in Chinese and
English, light and dark. Not deployed yet.

| Page | Purpose |
|---|---|
| `index.html` | Home: what Sluice does, key facts, features, the account extensions, system proxy vs enhanced mode, how traffic flows, protocols, accounts, FAQ |
| `download.html` | The three DMGs, install steps, requirements |
| `signup.html` | Create an account: email → code → account key |
| `signin.html` | Sign in with email and account key |
| `recover.html` | Issue a new key by email when the old one is lost |
| `account.html` | Account details, key rotation, signed-in devices |

`assets/site.css` holds the design tokens (they follow `docs/design-language.md`),
`assets/site.js` the theme and language switches and the account flows, and
`assets/i18n.js` the English strings. The account model and API contract are in
[AUTH.md](AUTH.md).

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
