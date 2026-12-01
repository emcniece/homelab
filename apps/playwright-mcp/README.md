# Playwright MCP (Browser)

A real headless Chromium that Open WebUI's models drive over MCP. Upstream:
https://github.com/microsoft/playwright-mcp (image
`mcr.microsoft.com/playwright/mcp:v0.0.86`).

```sh
kubectl apply -f apps/playwright-mcp/00-namespace.yaml \
  -f apps/playwright-mcp/10-playwright-mcp.yaml \
  -f apps/playwright-mcp/20-networkpolicy.yaml
```

Open WebUI registers it as MCP tool server **Browser** (id `browser`, tool id
`server:mcp:browser`) at
`http://playwright-mcp.playwright-mcp.svc.cluster.local:8931/mcp`. The
**Agent**, **Coder** and **Coder (gpt-oss)** models select it by default.
See `apps/open-webui/README.md`.

## Why a browser and not Web fetch

Web fetch (`mcp-fetch-server`) is plain HTTP. Sites behind a JavaScript
challenge, such as Cloudflare's "Just a moment" page on
`pub-langford.escribemeetings.com/FileStream.ashx`, return 403 to any header or
cookie combination. Chromium runs the challenge.

Verified 2026-11-30 from the Open WebUI pod:
- curl to `FileStream.ashx`: 403, a ~300 KB Cloudflare challenge page.
- The browser page navigating to the same URL got Cloudflare's `__cf_bm`
  cookie and reached the origin. (That document ID returned the origin's IIS
  404.)
- `page.context().request.get(...)` still gets the 403, because it doesn't
  run JavaScript. Downloads have to go through page navigation
  (`page.goto` + `page.waitForEvent('download')` in
  `browser_run_code_unsafe`).

## Isolation

Upstream says Playwright MCP is not a security boundary, and it has no
auth. `browser_run_code_unsafe` runs arbitrary Playwright code. The pod is
the boundary, as with `apps/open-terminal`:

| Control | Where |
|---|---|
| Only the `open-webui` pod can connect (port 8931) | `20-networkpolicy.yaml` |
| Egress: DNS + public internet only; private ranges blocked (no LAN, cluster services or k8s API) | `20-networkpolicy.yaml` |
| No ServiceAccount token, no service-link env vars | `10-playwright-mcp.yaml` |
| Non-root (uid 1000), no privilege escalation, all capabilities dropped | `10-playwright-mcp.yaml` |
| `--allowed-hosts`: only the in-cluster Service names | `10-playwright-mcp.yaml` |

Verified 2026-11-30: navigating to `http://192.168.10.6:8006/` (pve4) fails
with `ERR_CONNECTION_REFUSED`.

## Settings

- `--isolated`: profile in memory; each MCP session gets a fresh context
  and nothing persists.
- `--idle-timeout=600000`: closes the browser after 10 idle minutes.
- `--user-agent`: Chrome 142 on Windows instead of `HeadlessChrome`.
- `--image-responses=omit`: no screenshots in tool results (the local
  models are text-only). Remove it for a vision model.
- `/dev/shm` is a 1Gi memory emptyDir; Chromium crashes with the default
  64Mi.

## Cost

25 tools, ~22k characters of schema (~5-6k tokens) re-sent with every
prompt. That's ~5 s before the first token on the 8060S, so it's only on
the agent and coder models, not in `models.default_metadata`.
