# Sluice website

The official site: plain HTML, CSS and JavaScript with no build step, in Chinese and
English, light and dark.

| Page | Purpose |
|---|---|
| `index.html` | Home: product tour with live demos, features, getting started, FAQ |
| `download.html` | Native Apple Silicon and Intel DMGs, install steps, requirements |
| `signup.html` | Create an account: email → code → account key |
| `signin.html` | Sign in with email and account key |
| `recover.html` | Issue a new key by email when the old one is lost |
| `account.html` | Account details, key rotation, signed-in devices |
| `admin.html` | Admin console for addresses in `ADMIN_EMAILS`: a fixed sidebar and top bar, one history entry per page, and keyboard shortcuts (`?` lists them) |

The console is organised around the admin's decisions, not around the tables in the database:
each page answers what has to be decided, on what evidence, and what a wrong decision costs. The
to-do list holds only what a person must decide and has the evidence for. Show the user a
clickable prototype before a full redesign.

- `assets/site.css` and `assets/site.js`: public pages, account flows and shared helpers.
- `assets/admin.css` and `assets/admin.js`: the console alone, loaded only by `admin.html`; it reuses
  the helpers in `window.SluiceSite`. Do not add console code or styles to the `site` files.
- `assets/home.css` and `assets/home.js`: the home page's demos.
- `assets/i18n.js`: the English strings; Chinese is in the HTML.

The account model and API contract are in [AUTH.md](AUTH.md).

Network-free website regression checks: `node --test website/tests/*.test.js`.

## Preview

Serve the folder over HTTP; `crypto.subtle` needs `localhost` or HTTPS, not `file://`:

```bash
python3 -m http.server 8765 --bind 127.0.0.1 --directory website
```

Then open <http://localhost:8765>. The account pages call `/api`, which this preview does not
serve; to try them in demo mode, empty their `sluice-api` meta locally (do not commit that). To use the real service, run the gateway
from [`../server`](../server/README.md) instead: it serves this folder and the API together.

## Before deploying

- The gateway serves its configured downloads directory; `downloads/` is not a subdirectory of `website/`. Package preparation and upload follow the release and upgrade guides.
- Serve the site through `server/`'s gateway; the account pages call its `/api`.
- Check `terms.html` and `privacy.html` against the operator and what the service really stores.
- Prepare release versions, sizes and feeds through the [release checklist](../docs/release.md#0-发布一个版本的可执行清单); do not hand-maintain a parallel release procedure here.
- Bump the `?v=` query on the `assets/` links in every page when CSS or JS changes, so browsers fetch the new files.

## Homepage demos

`assets/home.js` drives every animation on the home page. Each demo runs only while it is on screen and draws one finished frame instead when the visitor prefers reduced motion. Static text is translated with `data-i18n` like the rest of the site (Chinese in the HTML, English in `assets/i18n.js`); the few strings a demo generates are written as `L(zh, en)` in `home.js`. On narrow screens the walkthrough drops its sticky stage and shows each step's panel inline.
