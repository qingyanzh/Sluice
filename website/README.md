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

Console pages are organised around the admin's tasks (what needs action, then the records behind it), not as raw tables of data (user, 2026-11-28: “数据摆出来就叫设计？”). Review rule:

- 每一页从“管理员在这里要做什么决定、凭什么决定、决定错了会怎样”出发，不从数据库里有什么出发；待办只放需要人决定且有足够依据的事，无法据此决定的条目在源头和入口挡掉。
- 定信息架构前先看同类成熟产品的做法（分诊队列、列表与详情、批量操作）；用接近线上规模、带脏数据的样本看效果。
- 整体重做先出可点的完整原型给用户认可，再落到代码里。

`assets/site.css` holds public-site styles, `assets/admin.css` the isolated console styles; the native-app component catalog is not a CSS specification.
`assets/site.js` handles account flows and shared site helpers;
`assets/i18n.js` holds the English strings. The account model and API contract are in
[AUTH.md](AUTH.md).

Account code resends refresh Turnstile before delivery and show errors without restarting the countdown. Admin lists discard obsolete filter/refresh responses and serialize pagination; account CSV exports encode formula prefixes as text. “守护主机审核” lists pending host reports with their device counts and approve/reject actions. The console requires the real service; the shipping account pages also call `/api` directly, and demo mode applies only when their `sluice-api` meta is emptied for a local preview.

Network-free website regression checks: `node --test website/tests/*.test.js`.
Offline core-check fixtures are documented in [the local-check guide](../tests/fixtures/local-check/README.md); they are not website tests.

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
- Review the existing `terms.html` and `privacy.html` for the operator and actual data behavior; their existence is not legal approval.
- Prepare release versions, sizes and feeds through the [release checklist](../docs/release.md#0-发布一个版本的可执行清单); do not hand-maintain a parallel release procedure here.
- Bump the `?v=` query on the `assets/` links in every page when CSS or JS changes, so browsers fetch the new files.

## Homepage demos

`assets/home.js` drives every animation on the home page. Each demo runs only while it is on screen and draws one finished frame instead when the visitor prefers reduced motion. Static text is translated with `data-i18n` like the rest of the site (Chinese in the HTML, English in `assets/i18n.js`); the few strings a demo generates are written as `L(zh, en)` in `home.js`. On narrow screens the walkthrough drops its sticky stage and shows each step's panel inline.
