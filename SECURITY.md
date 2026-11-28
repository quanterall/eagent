# Security

## Reporting a vulnerability

Please report security problems **privately**, through GitHub's private vulnerability reporting: the repository's
**Security** tab → **Report a vulnerability**. Don't open a public issue for them.

Tell us what you found, how to reproduce it, and which version or commit. We'll answer within a week, and agree a
date with you before anything is disclosed.

## What eagent protects, by default

- **It listens on localhost.** The one-command setup publishes only `127.0.0.1:8080`. Exposing eagent beyond your
  machine is a choice you make, preferably behind a reverse proxy with TLS.
- **Every API call needs a token,** compared in constant time. Without `AGENTS_API_TOKEN`, a random token is made
  at the first start and kept in the data directory (mode 600), never in the log. Browsers sign in at `/login` and
  get an HttpOnly, SameSite=Strict cookie.
- **Teams get their own tokens,** scoped to their instances' id prefix, with their own rate limits.
- **Model calls stay local.** In local-only mode (the default), model, embeddings and MCP endpoints may only be
  loopback or private addresses.
- **Code runs in a sandbox:** its own user, process and network namespaces (no network), a read-only root, resource
  limits and a seccomp filter. Where it can't be confined, the sandbox stays off and says why.
- **The public chat** (off unless a profile enables it) uses only read-only tools, learns nothing from what it's
  asked, and limits each visitor. A visitor is the connection's address; `X-Forwarded-For` counts only from proxies
  listed in `EAGENT_TRUSTED_PROXIES`.
- **Secrets stay out of answers and logs:** configured keys and anything matching `EAGENT_SECRET_PATTERNS` are
  replaced by `[redacted]`.

## What is up to you

- **An agent acts with the tools you give it.** Give an instance only the tools it needs. Changes to a device go
  through an owner's approval, unless you configure otherwise.
- **The admin token gives full control,** and a cluster's shared cookie gives each node full control of the others.
  Join only machines you run.
- **`/?token=…` works for signing in,** but a token in a URL can end up in browser history and proxy logs. Prefer
  the sign-in page.
